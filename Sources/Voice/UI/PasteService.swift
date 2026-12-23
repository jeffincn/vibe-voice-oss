import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OSLog

enum TextInsertionMethod: Sendable {
    case accessibility
    case pasteboard
    case appleScript
}

struct PasteAccess: Equatable {
    let accessibility: Bool
    let postEvents: Bool

    var canInsert: Bool { accessibility || postEvents }

    func preferredMethod(bundleID: String?, name: String?, bundleURL: URL? = nil) -> TextInsertionMethod? {
        guard canInsert else { return nil }
        if accessibility && !PasteService.prefersPasteboardInsertion(
            bundleID: bundleID, name: name, bundleURL: bundleURL
        ) {
            return .accessibility
        }
        return postEvents ? .pasteboard : .appleScript
    }
}

enum PasteService {
    private static let log = Logger(subsystem: "app.vibevoice.oss.macos", category: "paste")
    @MainActor private static var prompted = false

    @MainActor
    static func access() -> PasteAccess {
        let access = PasteAccess(accessibility: AXIsProcessTrusted(), postEvents: CGPreflightPostEventAccess())
        log.notice("Paste access: AX=\(access.accessibility, privacy: .public) postEvents=\(access.postEvents, privacy: .public)")
        return access
    }

    @MainActor
    static func promptIfNeeded() {
        guard !prompted, !AXIsProcessTrusted() else { return }
        prompted = true
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    @MainActor
    static func openAccessibilitySettings() {
        // The system prompt may not reappear after a previous denial.
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    static func insert(_ text: String, into processIdentifier: pid_t?) async throws -> TextInsertionMethod {
        let permission = access()
        guard permission.canInsert else {
            promptIfNeeded()
            throw PasteError.accessibilityDenied
        }
        guard let processIdentifier, let application = NSRunningApplication(processIdentifier: processIdentifier),
              let method = permission.preferredMethod(
                  bundleID: application.bundleIdentifier,
                  name: application.localizedName,
                  bundleURL: application.bundleURL
              )
        else { throw PasteError.targetUnavailable }

        try Task.checkCancellation()
        if !application.isActive {
            application.activate()
            var waited = 0
            while !application.isActive && waited < 450 {
                try await Task.sleep(for: .milliseconds(30))
                waited += 30
            }
        }
        try await Task.sleep(for: .milliseconds(60))
        // A global Cmd+V must never be sent to a different app if activation failed.
        guard application.isActive else { throw PasteError.targetUnavailable }
        if method == .accessibility, insertUsingAccessibility(text, processIdentifier: processIdentifier) {
            log.info("Insertion via AXSelectedText")
            return .accessibility
        }
        let dispatched = try await insertIntoPasteboardTarget(text, target: application)
        log.info("Paste dispatched via \(String(describing: dispatched), privacy: .public)")
        return dispatched
    }

    /// Try AX Edit->Paste menu first, then CGEvent Cmd+V, then AppleScript System Events keystroke.
    @MainActor
    private static func insertIntoPasteboardTarget(_ text: String, target: NSRunningApplication) async throws -> TextInsertionMethod {
        let pasteboard = NSPasteboard.general
        let snapshot = PasteboardSnapshot(pasteboard: pasteboard)
        pasteboard.clearContents()
        // Clipboard managers watch the general pasteboard. The transient marker asks
        // them not to archive a transcript the user never chose to copy.
        pasteboard.setData(Data(), forType: .transientMarker)
        pasteboard.setString(text, forType: .string)

        // CGEvent.post returns nothing and is silently dropped when the process
        // lacks post-event access, so this path used to report success on a paste
        // that never happened. Ask first, and prefer direct AX menu dispatch when trusted.
        try Task.checkCancellation()
        guard target.isActive else { throw PasteError.targetUnavailable }

        if CGPreflightPostEventAccess(), let method = try? await postCmdV() {
            try? await Task.sleep(for: .milliseconds(800))
            restoreIfUnchanged(snapshot: snapshot, expected: text)
            return method
        }

        if AXIsProcessTrusted(), pasteUsingAccessibilityMenu(processIdentifier: target.processIdentifier) {
            try? await Task.sleep(for: .milliseconds(800))
            restoreIfUnchanged(snapshot: snapshot, expected: text)
            return .pasteboard
        }

        if AXIsProcessTrusted(), let method = try? appleScriptCmdV() {
            try? await Task.sleep(for: .milliseconds(800))
            restoreIfUnchanged(snapshot: snapshot, expected: text)
            return method
        }

        throw AXIsProcessTrusted() ? PasteError.cannotCreateEvent : PasteError.accessibilityDenied
    }

    /// Simulate Cmd+V via CGEvent.
    @MainActor
    private static func postCmdV() async throws -> TextInsertionMethod {
        let key = virtualKey(for: "v") ?? Self.usKeyCodeV
        guard let source = CGEventSource(stateID: .privateState) ?? CGEventSource(stateID: .hidSystemState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            throw PasteError.cannotCreateEvent
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cgSessionEventTap)
        try? await Task.sleep(for: .milliseconds(15))
        keyUp.post(tap: .cgSessionEventTap)
        return .pasteboard
    }

    /// 'V' on the standard US layout, used only when the active layout cannot be read.
    private static let usKeyCodeV: CGKeyCode = 9

    /// The virtual key that produces `character` on the layout currently in use.
    ///
    /// Hard-coding the US position sends whatever letter sits there on Dvorak,
    /// AZERTY or Colemak, so the paste shortcut fires some unrelated command.
    /// The scan is 128 table lookups, cheap enough to redo per paste rather than
    /// cache and risk going stale when the user switches layout.
    @MainActor
    private static func virtualKey(for character: Character) -> CGKeyCode? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layoutData = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let keyboardType = UInt32(LMGetKbdType())

        return layoutData.withUnsafeBytes { buffer -> CGKeyCode? in
            guard let layout = buffer.baseAddress?
                .assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return nil
            }
            var characters = [UniChar](repeating: 0, count: 4)
            for code in 0..<CGKeyCode(128) {
                var deadKeyState: UInt32 = 0
                var length = 0
                let status = UCKeyTranslate(
                    layout,
                    UInt16(code),
                    UInt16(kUCKeyActionDown),
                    0,
                    keyboardType,
                    OptionBits(kUCKeyTranslateNoDeadKeysBit),
                    &deadKeyState,
                    characters.count,
                    &length,
                    &characters
                )
                guard status == noErr, length == 1,
                      let scalar = UnicodeScalar(characters[0]) else { continue }
                if Character(scalar) == character {
                    return code
                }
            }
            return nil
        }
    }

    /// Simulate Cmd+V via AppleScript System Events — survives stricter
    /// macOS 26 CGEvent restrictions that block direct event posting.
    @MainActor
    private static func appleScriptCmdV() throws -> TextInsertionMethod {
        guard let script = NSAppleScript(source: """
            tell application "System Events"
                keystroke "v" using command down
            end tell
        """) else { throw PasteError.cannotCreateEvent }
        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)
        if errorInfo != nil {
            throw PasteError.cannotCreateEvent
        }
        return .appleScript
    }

    /// Terminals need their paste handler to deliver input to the running program.
    /// Web editors can acknowledge AXSelectedText without updating their document.
    private static let pasteboardOnlyBundleIDs: Set<String> = [
        "com.anthropic.claudefordesktop", // Claude including the Code tab
        "com.google.antigravity",
        "com.mitchellh.ghostty",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.openai.chat",
        "com.openai.codex",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "company.thebrowser.Browser", // Arc
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "com.tencent.xinWeChat", // WeChat 4.x uses Qt custom views where AXSelectedText fails or cannot be verified reliably
    ]

    private static let pasteboardOnlyNameWords: Set<String> = [
        "cursor", "codex", "chatgpt", "electron", "code", "chrome", "chromium",
        "arc", "slack", "discord", "claude", "ghostty", "iterm2",
    ]

    fileprivate static func prefersPasteboardInsertion(bundleID: String?, name: String?, bundleURL: URL?) -> Bool {
        if let bundleID, pasteboardOnlyBundleIDs.contains(bundleID) {
            return true
        }
        // Names are matched whole-word. Substring matching treated "Search" as Arc
        // and "Xcode" as Codex, forcing a slow clipboard paste on unrelated apps.
        let words = (name ?? "")
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        if words.contains(where: pasteboardOnlyNameWords.contains) { return true }
        // Electron apps often omit "Electron" from both their name and bundle ID.
        guard let bundleURL else { return false }
        let framework = bundleURL.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        return FileManager.default.fileExists(atPath: framework.path)
    }

    static func isPlainPasteMenuShortcut(cmdChar: String?, modifiers: Int?, enabled: Bool?) -> Bool {
        guard let cmdChar, cmdChar.lowercased() == "v" else { return false }
        // In AXMenuItemCmdModifiers: 0 = Command only; Shift=1, Option=2, Control=4, NoCmd=8.
        guard (modifiers ?? 0) == 0 else { return false }
        return enabled ?? true
    }

    @MainActor
    private static func pasteUsingAccessibilityMenu(processIdentifier: pid_t) -> Bool {
        let application = AXUIElementCreateApplication(processIdentifier)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBarRef,
              CFGetTypeID(menuBarRef) == AXUIElementGetTypeID() else {
            return false
        }
        let menuBar = unsafeDowncast(menuBarRef, to: AXUIElement.self)
        var topMenusRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &topMenusRef) == .success,
              let topMenus = topMenusRef as? [AXUIElement] else {
            return false
        }

        for menuBarItem in topMenus {
            var submenusRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(menuBarItem, kAXChildrenAttribute as CFString, &submenusRef) == .success,
                  let submenus = submenusRef as? [AXUIElement],
                  let submenu = submenus.first else {
                continue
            }
            var itemsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(submenu, kAXChildrenAttribute as CFString, &itemsRef) == .success,
                  let items = itemsRef as? [AXUIElement] else {
                continue
            }
            for item in items {
                var cmdCharRef: CFTypeRef?
                var modifiersRef: CFTypeRef?
                var enabledRef: CFTypeRef?
                AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &cmdCharRef)
                AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute as CFString, &modifiersRef)
                AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabledRef)

                let cmdChar = cmdCharRef as? String
                let modifiers = (modifiersRef as? NSNumber)?.intValue
                let enabled = (enabledRef as? NSNumber)?.boolValue
                guard isPlainPasteMenuShortcut(cmdChar: cmdChar, modifiers: modifiers, enabled: enabled) else {
                    continue
                }
                if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                    log.info("Paste dispatched via AX Edit->Paste menu")
                    return true
                }
            }
        }
        return false
    }

    struct FocusedTextState: Equatable {
        let characterCount: Int?
        let value: String?
        let selectedLocation: Int?
        let selectedLength: Int?
    }

    static func didAccessibilityInsertMutate(
        text: String,
        before: FocusedTextState?,
        after: FocusedTextState?
    ) -> Bool {
        guard !text.isEmpty else { return true }
        guard let before, let after else { return false }
        return before != after
    }

    private static func readFocusedTextState(_ element: AXUIElement) -> FocusedTextState? {
        var countRef: CFTypeRef?
        let countStatus = AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef)
        let characterCount = countStatus == .success ? (countRef as? NSNumber)?.intValue : nil

        var valueRef: CFTypeRef?
        let valueStatus = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef)
        let value = valueStatus == .success ? (valueRef as? String) : nil

        var rangeRef: CFTypeRef?
        var selectedLocation: Int?
        var selectedLength: Int?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeRef,
           CFGetTypeID(rangeRef) == AXValueGetTypeID() {
            let axValue = unsafeDowncast(rangeRef, to: AXValue.self)
            var range = CFRange()
            if AXValueGetValue(axValue, .cfRange, &range) {
                selectedLocation = range.location
                selectedLength = range.length
            }
        }

        guard characterCount != nil || value != nil || selectedLocation != nil else {
            return nil
        }
        return FocusedTextState(
            characterCount: characterCount,
            value: value,
            selectedLocation: selectedLocation,
            selectedLength: selectedLength
        )
    }

    @MainActor
    private static func insertUsingAccessibility(_ text: String, processIdentifier: pid_t) -> Bool {
        let application = AXUIElementCreateApplication(processIdentifier)
        var focusedValue: CFTypeRef?
        let focusStatus = AXUIElementCopyAttributeValue(
            application,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        )
        // Some apps answer the focus query with a string or a dictionary. Casting
        // that to AXUIElement unchecked is undefined behaviour, and the crash lands
        // on whatever the user happened to be typing into.
        guard focusStatus == .success, let focusedValue,
              CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else {
            return false
        }

        let focusedElement = unsafeDowncast(focusedValue, to: AXUIElement.self)

        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElement, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           role == "AXWebArea" {
            return false
        }
        var domRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElement, "AXDOMIdentifier" as CFString, &domRef) == .success,
           let domID = domRef as? String,
           !domID.isEmpty {
            return false
        }

        let before = readFocusedTextState(focusedElement)
        let insertStatus = AXUIElementSetAttributeValue(
            focusedElement,
            kAXSelectedTextAttribute as CFString,
            text as CFTypeRef
        )
        guard insertStatus == .success else { return false }

        let after = readFocusedTextState(focusedElement)
        guard didAccessibilityInsertMutate(text: text, before: before, after: after) else {
            log.info("AXSelectedText could not verify focused element change; falling back to pasteboard")
            return false
        }
        return true
    }

    private static func restoreIfUnchanged(snapshot: PasteboardSnapshot, expected: String) {
        let pasteboard = NSPasteboard.general
        if pasteboard.string(forType: .string) == expected {
            snapshot.restore(to: pasteboard)
        }
    }
}

private extension NSPasteboard.PasteboardType {
    /// Convention honoured by clipboard managers (Maccy, Alfred, Paste, Raycast).
    static let transientMarker = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
}

private struct PasteboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]

    init(pasteboard: NSPasteboard) {
        items = (pasteboard.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            })
        }
    }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let restoredItems = items.map { values in
            let item = NSPasteboardItem()
            for (type, data) in values {
                item.setData(data, forType: type)
            }
            return item
        }
        if !restoredItems.isEmpty {
            pasteboard.writeObjects(restoredItems)
        }
    }
}

enum PasteError: LocalizedError {
    case accessibilityDenied
    case cannotCreateEvent
    case targetUnavailable

    var errorDescription: String? {
        switch self {
        case .accessibilityDenied: L10n.t(.errAccessibilityDenied)
        case .cannotCreateEvent: L10n.t(.errCannotCreateEvent)
        case .targetUnavailable: L10n.t(.errPasteTargetUnavailable)
        }
    }
}
