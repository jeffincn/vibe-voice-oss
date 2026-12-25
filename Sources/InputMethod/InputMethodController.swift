import AppKit
import Carbon
import NaturalLanguage
import OSLog
@preconcurrency import InputMethodKit
import VibeVoiceShared
import VibeVoicePinyin

/// IMK controller. Key routing follows Squirrel's `SquirrelInputController`:
/// translate macOS events → X11 keysyms + IBus modifiers, feed librime, then
/// refresh UI from the engine context.
///
/// Exception: when the candidate bar is showing a Core ML–reranked page, Space /
/// digits / ←→ / Tab / Shift+Tab address that display order (mapped back via
/// `engineIndex`). All other keys — including Shift ascii toggle, punctuation,
/// Escape, Return, paging — go through librime unchanged.
private enum BridgeNotificationRelay {
    static let localNotification = Notification.Name("VibeVoiceInputMethodBridgeChanged")
    private static let registerOnce: Void = {
        InputMethodBridgeStore.notificationName.withCString { name in
            guard let cfName = CFStringCreateWithCString(
                nil,
                name,
                CFStringBuiltInEncodings.UTF8.rawValue
            ) else { return }
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                nil,
                { _, _, _, _, _ in
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(
                            name: BridgeNotificationRelay.localNotification,
                            object: nil
                        )
                    }
                },
                cfName,
                nil,
                .deliverImmediately
            )
        }
    }()

    static func ensureRegistered() {
        _ = registerOnce
    }
}

final class InputMethodController: IMKInputController {
    private let bridge = InputMethodBridgeStore()
    private let rime = VibeVoiceRimeEngine()
    /// Second librime session shared with the same runtime; used only to look
    /// up words for adjacent-swap–corrected pinyin without touching composition.
    private let rimeLookup = VibeVoiceRimeEngine()
    private let ranker = CandidateRankerFactory.make()
    private lazy var privateRanker = CandidateRankerFactory.make(persistLearning: false)
    private let vocabulary = PersonalVocabulary.shared
    private var previousChoice = ""
    private var previousCommittedWord = ""
    private var previousChoiceAt: Date = .distantPast
    private var lastAssociationTrigger = ""
    private var lastAssociationCandidates: [String] = []
    private var lastAssociationBundleID: String?
    private var lastAssociationScene: AppSceneBucket = .general
    private var lastAssociationSource: AssociationMetrics.Source = .l1L2
    private var lastAssociationMetricsOpen = false
    private var lastVote: (row: RimeCandidate, context: PredictionContext, previous: String)?
    private var forcingCommit = false
    private var bridgeTimer: Timer?
    private let voiceSessionID = UUID()
    private var deliveredRequestID: UUID?
    private var inFlightDeliveryRequestID: UUID?
    private var deliveryGeneration: UInt64 = 0
    private var clientReportsDocumentState = false
    private var lastSessionPublishAt = Date.distantPast
    private static let bridgeLog = Logger(subsystem: "app.vibevoice.oss.inputmethod.pinyin", category: "bridge")
    private var composing = ""
    private var displayed: [RimeCandidate] = []
    private var showingAssociations = false
    /// True once the user explicitly moved the association highlight with Tab/arrows.
    private var associationNavigated = false
    /// True once we placed an inline marked-text preview so Chromium/Electron locks
    /// the host text caret while cycling candidates with arrow keys.
    private var associationHasMarkedPreview = false
    private var associationGeneration: UInt64 = 0
    /// Absolute index into `displayed`. -1 means passive (no row highlighted).
    private var highlight = 0
    /// First visible index; one screen shows at most `pageSize` rows (digits 1–9).
    private var pageStart = 0
    private let pageSize = 9
    private var lastPageNumber = 0
    private var documentContext = ""
    private var writingContext: WritingContext?
    private lazy var embedding = NLEmbedding.wordEmbedding(for: .simplifiedChinese)
    private lazy var associationTopicTracker = AssociationTopicTracker(embedding: embedding)
    private lazy var asyncSemanticProvider: AsyncSemanticAssociationProvider = {
        let tracker = associationTopicTracker
        return CachingAsyncSemanticProvider(
            backend: CompositeSemanticAssociationBackend([
                Semantic2BAssociationBackend(),
                TinyAssociationLMBackend(),
                ContextualSemanticAssociationBackend(embedding: embedding),
            ]),
            onTopicVector: { vector, scene in
                tracker.ingestTopicVector(vector, scene: scene)
            }
        )
    }()
    private var sessionContext = ""
    /// True when librime reports no further engine pages after the current one.
    private var rimeIsLastPage = true
    private var rimePageNumber = 0
    /// Squirrel tracks the previous modifier mask so flagsChanged can emit
    /// press / release key events for ascii_composer and key_binder.
    private var lastModifiers: NSEvent.ModifierFlags = []
    /// Last known ascii_mode; flipped transitions play the 中 ↔ 英 HUD.
    private var lastAsciiMode = false
    private var asciiModeInitialized = false

    override init!(server: IMKServer!, delegate: Any!, client inputClient: Any!) {
        super.init(server: server, delegate: delegate, client: inputClient)
        PinyinLexicon.shared.ensureLoaded()
        ExternalLexicon.shared.ensureLoaded()
        AssociationPredictor.shared.ensureLoaded()
        MmapNgramStore.shared.ensureLoaded()
    }

    deinit {
        bridgeTimer?.invalidate()
        NotificationCenter.default.removeObserver(
            self,
            name: BridgeNotificationRelay.localNotification,
            object: nil
        )
    }

    /// IMK only delivers keyDown by default; Shift / Caps Lock arrive as flagsChanged.
    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask([.keyDown, .flagsChanged]).rawValue)
    }

    private static func documentSnapshot(of target: IMKTextInput) -> IMKDocumentSnapshot {
        let selection = target.selectedRange()
        return IMKDocumentSnapshot(
            selectedLocation: selection.location,
            selectedLength: selection.length,
            documentLength: target.length()
        )
    }

    @objc private func pollBridge() {
        guard let state = bridge.load(), state.canDeliver(to: voiceSessionID),
              state.requestID != deliveredRequestID,
              state.requestID != inFlightDeliveryRequestID,
              !IsSecureEventInputEnabled(),
              let target = client() else { return }

        let bundleID = target.bundleIdentifier()
        let bundleLabel = bundleID ?? "<nil>"
        dismissAssociations()
        let before = Self.documentSnapshot(of: target)
        let isOpaqueBundle = bundleID.map { InputMethodDeliveryVerification.opaqueSnapshotBundleIDs.contains($0) } ?? false
        if !isOpaqueBundle && before.hasPositiveMetric {
            clientReportsDocumentState = true
        }
        let strategy = InputMethodDeliveryVerification.strategy(
            before: before,
            bundleID: bundleID,
            clientReportsDocumentState: clientReportsDocumentState
        )
        let generation = deliveryGeneration
        let text = state.text

        // Mark as delivered immediately so a deactivate/reactivate cycle can never replay the same requestID.
        inFlightDeliveryRequestID = state.requestID
        deliveredRequestID = state.requestID

        // IMK callbacks run on the main thread, but IMKInputController / IMKTextInput
        // lack @MainActor annotations in Swift 6.2. Box the weak controller and target
        // so delayed main-queue steps compile cleanly without retain cycles or races.
        final class WeakController: @unchecked Sendable {
            weak var value: InputMethodController?
            init(_ value: InputMethodController) { self.value = value }
        }
        struct MainThreadTarget: @unchecked Sendable {
            let value: IMKTextInput
        }
        let weakController = WeakController(self)
        let mainTarget = MainThreadTarget(value: target)

        switch strategy {
        case .singleShotComposed:
            let marker = InputMethodDeliveryVerification.compositionPreviewMarker(for: text)
            target.setMarkedText(
                marker,
                selectionRange: NSRange(location: (marker as NSString).length, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) {
                guard let self = weakController.value else { return }
                let target = mainTarget.value
                guard self.deliveryGeneration == generation else {
                    target.setMarkedText(
                        "",
                        selectionRange: NSRange(location: 0, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: 0)
                    )
                    if self.inFlightDeliveryRequestID == state.requestID {
                        self.inFlightDeliveryRequestID = nil
                    }
                    _ = self.bridge.update(.failed, from: state, text: "", message: "imk_deactivated")
                    return
                }
                self.insertCommitted(text, client: target)
                self.inFlightDeliveryRequestID = nil
                self.bridge.markConsumed(state)

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
                    guard let self = weakController.value, self.deliveryGeneration == generation else { return }
                    let after = Self.documentSnapshot(of: mainTarget.value)
                    Self.bridgeLog.notice(
                        "IMK deliver stage=composed-single bundle=\(bundleLabel, privacy: .public) before=(\(before.selectedLocation),\(before.documentLength)) after=(\(after.selectedLocation),\(after.documentLength)) chars=\(text.count) multiline=\(text.contains("\n"))"
                    )
                    if !isOpaqueBundle && after.hasPositiveMetric {
                        self.clientReportsDocumentState = true
                    }
                }
            }

        case .verifiedDirectThenComposed:
            // Stage 1: direct insertText (fast path — works natively in Antigravity/AppKit).
            insertCommitted(text, client: target)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
                guard let self = weakController.value, self.deliveryGeneration == generation else { return }
                let target = mainTarget.value
                let after1 = Self.documentSnapshot(of: target)
                Self.bridgeLog.notice(
                    "IMK deliver stage=direct bundle=\(bundleLabel, privacy: .public) before=(\(before.selectedLocation),\(before.documentLength)) after=(\(after1.selectedLocation),\(after1.documentLength)) chars=\(text.count) multiline=\(text.contains("\n"))"
                )
                if InputMethodDeliveryVerification.didClientMutate(
                    before: before,
                    after: after1,
                    clientReportsDocumentState: true
                ) {
                    self.inFlightDeliveryRequestID = nil
                    self.bridge.markConsumed(state)
                    return
                }

                // Stage 2: proven no-op; wrap insertText inside an active composition session
                // (setMarkedText -> insertText), matching how Pinyin commits in Chromium/Codex.
                let marker = InputMethodDeliveryVerification.compositionPreviewMarker(for: text)
                target.setMarkedText(
                    marker,
                    selectionRange: NSRange(location: (marker as NSString).length, length: 0),
                    replacementRange: NSRange(location: NSNotFound, length: 0)
                )
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) {
                    guard let self = weakController.value else { return }
                    let target = mainTarget.value
                    guard self.deliveryGeneration == generation else {
                        target.setMarkedText(
                            "",
                            selectionRange: NSRange(location: 0, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0)
                        )
                        if self.inFlightDeliveryRequestID == state.requestID {
                            self.inFlightDeliveryRequestID = nil
                        }
                        return
                    }
                    self.insertCommitted(text, client: target)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
                        guard let self = weakController.value, self.deliveryGeneration == generation else { return }
                        let after2 = Self.documentSnapshot(of: mainTarget.value)
                        Self.bridgeLog.notice(
                            "IMK deliver stage=composed bundle=\(bundleLabel, privacy: .public) before=(\(before.selectedLocation),\(before.documentLength)) after=(\(after2.selectedLocation),\(after2.documentLength)) chars=\(text.count) multiline=\(text.contains("\n"))"
                        )
                        self.inFlightDeliveryRequestID = nil
                        if InputMethodDeliveryVerification.didClientMutate(
                            before: before,
                            after: after2,
                            clientReportsDocumentState: true
                        ) {
                            self.bridge.markConsumed(state)
                        } else {
                            _ = self.bridge.update(.failed, from: state, text: "", message: "imk_rejected")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Key handling (Squirrel-style)

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event else { return false }
        if Date().timeIntervalSince(lastSessionPublishAt) >= 5 {
            bridge.publishActiveSession(
                sessionID: voiceSessionID,
                clientBundleID: (sender as? IMKTextInput)?.bundleIdentifier()
            )
            lastSessionPublishAt = Date()
        }
        if IsSecureEventInputEnabled() {
            dismissAssociations(client: sender)
            writingContext = nil
            sessionContext = ""
            previousChoice = ""
            lastVote = nil
            if !composing.isEmpty { rime?.clear(); clearUI(client: sender) }
            return false
        }
        if event.type == .keyDown {
            if Int(event.keyCode) == kVK_Delete, let vote = lastVote, vocabulary.enabled {
                ranker.undo(vote.row, context: vote.context)
                vocabulary.reject(vote.row.text, previous: vote.previous)
                sessionContext = ""
                previousChoice = ""
            }
            lastVote = nil
            if event.modifierFlags.contains(.command) || event.keyCode == kVK_Escape {
                previousChoice = ""
            }
        }
        let modifiers = event.modifierFlags
        let changes = lastModifiers.symmetricDifference(modifiers)
        var handled = false

        switch event.type {
        case .flagsChanged:
            handled = handleFlagsChanged(
                event, modifiers: modifiers, changes: changes, client: sender
            )

        case .keyDown:
            // Let client apps handle Command shortcuts (Squirrel).
            if modifiers.contains(.command) {
                dismissAssociations(client: sender)
                break
            }
            handled = handleKeyDown(event, modifiers: modifiers, client: sender)

        default:
            break
        }
        return handled
    }

    /// Port of Squirrel's `.flagsChanged` branch: Caps Lock, Shift, Control,
    /// Option, Command press/release → librime (ascii_composer switch keys).
    private func handleFlagsChanged(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags,
        changes: NSEvent.ModifierFlags,
        client sender: Any!
    ) -> Bool {
        if lastModifiers == modifiers {
            return true
        }
        guard let rime else {
            lastModifiers = modifiers
            return false
        }

        var rimeModifiers = RimeKeycode.osxModifiersToRime(modifiers: modifiers)
        var keyCode = event.keyCode
        if !RimeKeycode.modifierKeycodes.contains(keyCode) {
            guard let inferred = RimeKeycode.inferModifierKeycode(from: changes) else {
                lastModifiers = modifiers
                rimeUpdateAfterFlagsChanged(rime: rime, client: sender)
                return true
            }
            keyCode = inferred
        }
        let rimeKeycode = RimeKeycode.osxKeycodeToRime(
            keycode: keyCode, keychar: nil, shift: false, caps: false
        )

        if changes.contains(.capsLock) {
            // Rime expects XK_Caps_Lock before the lock mask changes;
            // NSFlagsChanged has already applied it.
            rimeModifiers ^= RimeKeycode.lockMask
            _ = processKey(
                rimeKeycode, modifiers: rimeModifiers, engine: rime, client: sender
            )
        }

        // Process releases first — some modifier releases arrive with the next keydown.
        var buffer: [(keycode: UInt32, modifier: UInt32)] = []
        for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command]
        where changes.contains(flag) {
            if modifiers.contains(flag) {
                buffer.append((keycode: rimeKeycode, modifier: rimeModifiers))
            } else {
                buffer.insert(
                    (keycode: rimeKeycode, modifier: rimeModifiers | RimeKeycode.releaseMask),
                    at: 0
                )
            }
        }
        for entry in buffer {
            _ = processKey(
                entry.keycode, modifiers: entry.modifier, engine: rime, client: sender
            )
        }

        lastModifiers = modifiers
        rimeUpdateAfterFlagsChanged(rime: rime, client: sender)
        // Modifier-only events are not typed into the client (Squirrel returns false).
        return false
    }

    private func rimeUpdateAfterFlagsChanged(rime: VibeVoiceRimeEngine, client sender: Any!) {
        if showingAssociations {
            if rime.isAsciiMode {
                dismissAssociations(client: sender)
            } else if !rime.snapshot().preedit.isEmpty {
                refresh(client: sender)
            }
            presentModeSwitchIfNeeded(client: sender)
            return
        }
        rimeUpdate(client: sender)
    }

    private func handleKeyDown(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags,
        client sender: Any!
    ) -> Bool {
        guard let rime else { return false }

        // Post-commit association mode: item #1 is highlighted by default when
        // Space-commit is enabled so pressing Space commits and chains into the
        // next association seamlessly. Arrow keys and Tab keep focus trapped in
        // the candidate bar (with lazy inline marked-text preview so Chromium /
        // Electron lock the host text caret). Esc dismisses; Shift+Space inserts
        // a literal space; Return still sends/newlines before navigating.
        if showingAssociations, !displayed.isEmpty {
            let keyCode = Int(event.keyCode)
            let chars = event.charactersIgnoringModifiers ?? event.characters ?? ""
            let hasModifier = !modifiers.intersection([.shift, .control, .option, .command]).isEmpty
            switch keyCode {
            case kVK_Escape:
                dismissAssociations(client: sender)
                return true
            case kVK_Tab:
                associationNavigated = true
                let ok = cycleHighlightWithTab(event: event, modifiers: modifiers)
                syncAssociationMarkedPreview(client: sender)
                return ok
            case kVK_Space:
                if !hasModifier && highlight >= 0 && AssociationPreferences.isSpaceCommitEnabled() {
                    return commitAssociation(at: highlight, client: sender)
                }
                previousChoice = ""
                dismissAssociations(client: sender)
            case kVK_Return, kVK_ANSI_KeypadEnter:
                if associationNavigated && highlight >= 0 {
                    return commitAssociation(at: highlight, client: sender)
                }
                previousChoice = ""
                dismissAssociations(client: sender)
                return false
            case kVK_LeftArrow:
                associationNavigated = true
                _ = moveHighlight(by: -1, wrap: true)
                syncAssociationMarkedPreview(client: sender)
                return true
            case kVK_RightArrow:
                associationNavigated = true
                _ = moveHighlight(by: 1, wrap: true)
                syncAssociationMarkedPreview(client: sender)
                return true
            case kVK_UpArrow:
                associationNavigated = true
                if pageStart > 0 {
                    _ = changeCandidatePage(by: -1, client: sender)
                } else {
                    _ = moveHighlight(by: -1, wrap: true)
                }
                syncAssociationMarkedPreview(client: sender)
                return true
            case kVK_DownArrow:
                associationNavigated = true
                if pageStart + pageSize < displayed.count {
                    _ = changeCandidatePage(by: 1, client: sender)
                } else {
                    _ = moveHighlight(by: 1, wrap: true)
                }
                syncAssociationMarkedPreview(client: sender)
                return true
            default:
                if chars == "\t" {
                    associationNavigated = true
                    let ok = cycleHighlightWithTab(event: event, modifiers: modifiers)
                    syncAssociationMarkedPreview(client: sender)
                    return ok
                }
                if !hasModifier,
                   let digit = digitSelectionIndex(from: chars)
                    ?? digitSelectionIndex(keyCode: keyCode) {
                    let absolute = pageStart + digit
                    if displayed.indices.contains(absolute) {
                        return commitAssociation(at: absolute, client: sender)
                    }
                }
                // Only record a skip when the user continues typing pinyin letters,
                // not on Backspace or punctuation.
                let isPinyinLetter = !hasModifier && chars.count == 1
                    && chars.unicodeScalars.first.map {
                        (65...90).contains($0.value) || (97...122).contains($0.value)
                    } == true
                dismissAssociations(recordSkip: isPinyinLetter, client: sender)
            }
        }

        // Reset clause chaining on navigation/edit keys while idle.
        if !showingAssociations && displayed.isEmpty && composing.isEmpty {
            switch Int(event.keyCode) {
            case kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter,
                 kVK_Delete, kVK_ForwardDelete, kVK_Tab,
                 kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
                 kVK_Escape:
                previousChoice = ""
            default:
                break
            }
        }

        // Candidate-bar overrides: Core ML reranking changes display order, so
        // Space / digits / ←→ / Tab / Shift+Tab / ↑↓ must address `displayed`,
        // not librime's page.
        if !displayed.isEmpty {
            let keyCode = Int(event.keyCode)
            switch keyCode {
            case kVK_Space:
                return commitHighlighted(client: sender)
            case kVK_LeftArrow:
                return moveHighlight(by: -1)
            case kVK_RightArrow:
                return moveHighlight(by: 1)
            case kVK_Tab:
                return cycleHighlightWithTab(event: event, modifiers: modifiers)
            case kVK_UpArrow:
                return changeCandidatePage(by: -1, client: sender)
            case kVK_DownArrow:
                return changeCandidatePage(by: 1, client: sender)
            default:
                break
            }
            let chars = event.charactersIgnoringModifiers ?? event.characters ?? ""
            // Some clients deliver Tab as a character without a stable keyCode path.
            if chars == "\t" {
                return cycleHighlightWithTab(event: event, modifiers: modifiers)
            }
            if let digit = digitSelectionIndex(from: chars)
                ?? digitSelectionIndex(keyCode: keyCode) {
                let absolute = pageStart + digit
                if displayed.indices.contains(absolute) {
                    return commitCandidate(at: absolute, client: sender)
                }
            }
        }

        // Squirrel character selection for non-ASCII / shifted punctuation.
        // Special keys (Escape, arrows, F-keys, …) resolve from keycode alone.
        var keyChars = event.charactersIgnoringModifiers
        let capitalModifiers = modifiers.isSubset(of: [.shift, .capsLock])
        if let code = keyChars?.first,
           (capitalModifiers && !code.isLetter) || (!capitalModifiers && !code.isASCII) {
            keyChars = event.characters
        }
        let char = keyChars?.first

        let rimeKeycode = RimeKeycode.osxKeycodeToRime(
            keycode: event.keyCode,
            keychar: char,
            shift: modifiers.contains(.shift),
            caps: modifiers.contains(.capsLock)
        )
        guard rimeKeycode != 0, rimeKeycode != 0xffffff else { return false }

        let rimeModifiers = RimeKeycode.osxModifiersToRime(modifiers: modifiers)
        let priorDocContext = documentContext
        let result = processKeyResult(
            rimeKeycode, modifiers: rimeModifiers, engine: rime, client: sender
        )
        rimeUpdate(client: sender)
        if composing.isEmpty, let commit = result.commit {
            presentAssociations(afterCommitted: commit, priorDocumentContext: priorDocContext, client: sender)
        }
        return result.handled
    }

    private func processKey(
        _ keycode: UInt32,
        modifiers: UInt32,
        engine: VibeVoiceRimeEngine,
        client sender: Any!
    ) -> Bool {
        processKeyResult(keycode, modifiers: modifiers, engine: engine, client: sender).handled
    }

    private func processKeyResult(
        _ keycode: UInt32,
        modifiers: UInt32,
        engine: VibeVoiceRimeEngine,
        client sender: Any!
    ) -> (handled: Bool, commit: String?) {
        let result = engine.process(keycode: keycode, modifiers: modifiers)
        if let commit = result.commit {
            recordPreviousChoice(commit)
            insertCommitted(commit, client: sender)
        }
        return result
    }

    private func activePreviousChoice(matching contextTail: String) -> String {
        guard !previousChoice.isEmpty,
              Date().timeIntervalSince(previousChoiceAt) <= 12,
              contextTail.hasSuffix(previousChoice) else { return "" }
        return previousChoice
    }

    private func recordPreviousChoice(_ text: String) {
        let isCleanHan = (1...4).contains(text.count) && text.allSatisfy { character in
            guard character.unicodeScalars.count == 1,
                  let value = character.unicodeScalars.first?.value else { return false }
            return (0x3400...0x9fff).contains(value)
        }
        if isCleanHan {
            previousCommittedWord = (previousChoice == text) ? previousCommittedWord : previousChoice
            previousChoice = text
            previousChoiceAt = Date()
        } else {
            previousCommittedWord = ""
            previousChoice = ""
        }
    }

    /// Consume commit text (already handled in processKey) and refresh preedit /
    /// candidate bar from librime context — Squirrel's `rimeUpdate`.
    private func rimeUpdate(client sender: Any!) {
        refresh(client: sender)
        presentModeSwitchIfNeeded(client: sender)
    }

    /// Show the caret-anchored 中 ↔ 英 tag animation whenever ascii_mode flips.
    private func presentModeSwitchIfNeeded(client sender: Any!) {
        guard let rime else { return }
        let now = rime.isAsciiMode
        if !asciiModeInitialized {
            lastAsciiMode = now
            asciiModeInitialized = true
            return
        }
        guard now != lastAsciiMode else { return }
        lastAsciiMode = now
        let anchor = Self.insertionRect(from: sender)
        MainActor.assumeIsolated {
            ModeSwitchHUD.shared.play(toEnglish: now, anchor: anchor)
        }
    }

    private func digitSelectionIndex(from chars: String) -> Int? {
        guard chars.count == 1, let digit = Int(chars), (1...9).contains(digit) else { return nil }
        return digit - 1
    }

    private func digitSelectionIndex(keyCode: Int) -> Int? {
        switch keyCode {
        case kVK_ANSI_1, kVK_ANSI_Keypad1: return 0
        case kVK_ANSI_2, kVK_ANSI_Keypad2: return 1
        case kVK_ANSI_3, kVK_ANSI_Keypad3: return 2
        case kVK_ANSI_4, kVK_ANSI_Keypad4: return 3
        case kVK_ANSI_5, kVK_ANSI_Keypad5: return 4
        case kVK_ANSI_6, kVK_ANSI_Keypad6: return 5
        case kVK_ANSI_7, kVK_ANSI_Keypad7: return 6
        case kVK_ANSI_8, kVK_ANSI_Keypad8: return 7
        case kVK_ANSI_9, kVK_ANSI_Keypad9: return 8
        default: return nil
        }
    }

    /// Tab / Shift+Tab candidate cycling. Wraps across the visible page and onto
    /// the next/previous page when needed so the key always produces feedback.
    private func cycleHighlightWithTab(event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        let backward = modifiers.contains(.shift)
            && !modifiers.contains(.control)
            && !modifiers.contains(.option)
            && !modifiers.contains(.command)
        return moveHighlight(by: backward ? -1 : 1, wrap: true)
    }

    /// AppKit clients (and some Electron paths) deliver Tab / arrow navigation
    /// as editing selectors instead of keyDown NSEvents. Trap them while the
    /// candidate bar is active so the host text caret never moves.
    override func didCommand(by aSelector: Selector!, client sender: Any!) -> Bool {
        guard !displayed.isEmpty, let aSelector else { return false }
        if aSelector == #selector(NSResponder.insertTab(_:)) {
            if showingAssociations { associationNavigated = true }
            let ok = moveHighlight(by: 1, wrap: true)
            if showingAssociations { syncAssociationMarkedPreview(client: sender) }
            return ok
        }
        if aSelector == #selector(NSResponder.insertBacktab(_:)) {
            if showingAssociations { associationNavigated = true }
            let ok = moveHighlight(by: -1, wrap: true)
            if showingAssociations { syncAssociationMarkedPreview(client: sender) }
            return ok
        }
        guard showingAssociations else { return false }
        switch aSelector {
        case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveBackward(_:)):
            associationNavigated = true
            _ = moveHighlight(by: -1, wrap: true)
            syncAssociationMarkedPreview(client: sender)
            return true
        case #selector(NSResponder.moveRight(_:)), #selector(NSResponder.moveForward(_:)):
            associationNavigated = true
            _ = moveHighlight(by: 1, wrap: true)
            syncAssociationMarkedPreview(client: sender)
            return true
        case #selector(NSResponder.moveUp(_:)):
            associationNavigated = true
            if pageStart > 0 {
                _ = changeCandidatePage(by: -1, client: sender)
            } else {
                _ = moveHighlight(by: -1, wrap: true)
            }
            syncAssociationMarkedPreview(client: sender)
            return true
        case #selector(NSResponder.moveDown(_:)):
            associationNavigated = true
            if pageStart + pageSize < displayed.count {
                _ = changeCandidatePage(by: 1, client: sender)
            } else {
                _ = moveHighlight(by: 1, wrap: true)
            }
            syncAssociationMarkedPreview(client: sender)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            dismissAssociations(client: sender)
            return true
        default:
            return false
        }
    }

    private func moveHighlight(by delta: Int, wrap: Bool = false) -> Bool {
        guard !displayed.isEmpty else { return true }
        if highlight < 0 {
            highlight = delta >= 0 ? pageStart : min(pageStart + pageSize, displayed.count) - 1
            showCandidates(client: client())
            return true
        }
        let pageEnd = min(pageStart + pageSize, displayed.count) - 1
        let next = highlight + delta
        if next < pageStart {
            // Cross to previous page if any.
            if pageStart > 0 {
                pageStart = max(0, pageStart - pageSize)
                highlight = min(pageStart + pageSize - 1, displayed.count - 1)
            } else if wrap {
                // Wrap to the last candidate on the last page.
                let last = displayed.count - 1
                pageStart = (last / pageSize) * pageSize
                highlight = last
            } else {
                highlight = pageStart
            }
        } else if next > pageEnd {
            if pageEnd + 1 < displayed.count {
                pageStart = pageEnd + 1
                highlight = pageStart
            } else if wrap {
                pageStart = 0
                highlight = 0
            } else {
                highlight = pageEnd
            }
        } else {
            highlight = next
        }
        showCandidates(client: client())
        return true
    }

    /// ↑ / ↓ flip the on-screen page (≤9). At the ends, ask librime for another page.
    private func changeCandidatePage(by delta: Int, client sender: Any!) -> Bool {
        guard !displayed.isEmpty else { return true }
        if delta > 0 {
            let nextStart = pageStart + pageSize
            if nextStart < displayed.count {
                pageStart = nextStart
                highlight = highlight < 0 ? -1 : pageStart
                showCandidates(client: sender)
                return true
            }
            if !showingAssociations, !rimeIsLastPage, let rime {
                let key = RimeKeycode.osxKeycodeToRime(
                    keycode: UInt16(kVK_PageDown), keychar: nil, shift: false, caps: false
                )
                _ = processKey(key, modifiers: 0, engine: rime, client: sender)
                rimeUpdate(client: sender)
                return true
            }
            return true
        } else {
            if pageStart > 0 {
                pageStart = max(0, pageStart - pageSize)
                highlight = highlight < 0 ? -1 : pageStart
                showCandidates(client: sender)
                return true
            }
            if !showingAssociations, rimePageNumber > 0, let rime {
                let key = RimeKeycode.osxKeycodeToRime(
                    keycode: UInt16(kVK_PageUp), keychar: nil, shift: false, caps: false
                )
                _ = processKey(key, modifiers: 0, engine: rime, client: sender)
                rimeUpdate(client: sender)
                return true
            }
            return true
        }
    }

    private var visibleSlice: ArraySlice<RimeCandidate> {
        guard !displayed.isEmpty else { return [] }
        let end = min(pageStart + pageSize, displayed.count)
        guard pageStart < end else { return [] }
        return displayed[pageStart..<end]
    }

    // MARK: - Composition state

    private func refresh(client sender: Any!) {
        guard let rime else { return }
        showingAssociations = false
        let snapshot = rime.snapshot()
        let wasComposing = !composing.isEmpty
        let pageChanged = snapshot.pageNumber != lastPageNumber
        lastPageNumber = snapshot.pageNumber
        rimePageNumber = snapshot.pageNumber
        rimeIsLastPage = snapshot.isLastPage
        composing = snapshot.preedit

        if composing.isEmpty {
            displayed = []
            highlight = 0
            pageStart = 0
            documentContext = ""
            writingContext = nil
            (sender as? IMKTextInput)?.setMarkedText(
                "",
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            hideCandidates()
            return
        }
        if !wasComposing || pageChanged {
            if !wasComposing {
                let (before, after) = Self.surroundingText(from: sender)
                // Document content wins after caret movement. Never splice an
                // unrelated old session tail onto a new paragraph.
                let left = before ?? sessionContext
                documentContext = PredictionContext.boundContext(left)
                writingContext = WritingContext(before: left, after: after, embedding: embedding)
            }
            highlight = 0
            pageStart = 0
        }
        let committedPrefix = PredictionContext.committedPrefix(fromPreedit: composing)
        let afterTypo = Self.mergeTypoFixCandidates(
            engineCandidates: snapshot.candidates,
            rawInput: rime.rawInput,
            asciiMode: rime.isAsciiMode,
            lookup: { [rimeLookup] code in
                rimeLookup?.lookupCandidates(forPinyin: code) ?? []
            }
        )
        let merged = Self.mergeReasoningCandidates(
            engineCandidates: afterTypo,
            rawInput: rime.rawInput,
            documentContext: documentContext,
            asciiMode: rime.isAsciiMode
        )
        let adaptive = !IsSecureEventInputEnabled() && vocabulary.enabled
        let ranked = (adaptive ? ranker : privateRanker).rank(PredictionContext(
            preedit: composing,
            committedPrefix: committedPrefix,
            documentContext: documentContext,
            candidates: merged
        ))
        // Pin synthesised reasoning / typo-fix rows at the front so the
        // Core ML scorer cannot bury the one-shot mixed line under Rime crumbs.
        displayed = Self.pinSyntheticCandidates(ranked)
        if adaptive, !rime.isAsciiMode, snapshot.pageNumber == 0 {
            // After a partial Rime selection rawInput still includes the
            // confirmed prefix. Only suggest against the open syllables.
            let pending = committedPrefix.isEmpty ? rime.rawInput
                : String(composing.dropFirst(committedPrefix.count)).replacingOccurrences(of: " ", with: "")
            displayed = vocabulary.suggest(displayed, raw: pending, context: documentContext + committedPrefix)
        }
        if snapshot.pageNumber == 0, !rime.isAsciiMode, committedPrefix.isEmpty, let writingContext {
            displayed = writingContext.resolve(displayed, raw: rime.rawInput)
        }
        if highlight >= displayed.count {
            highlight = max(displayed.count - 1, 0)
        }
        // Keep the highlighted row on-screen (≤9 per page).
        if highlight < pageStart || highlight >= pageStart + pageSize {
            pageStart = (highlight / pageSize) * pageSize
        }
        if pageStart >= displayed.count, !displayed.isEmpty {
            pageStart = (displayed.count - 1) / pageSize * pageSize
        }
        (sender as? IMKTextInput)?.setMarkedText(
            composing,
            selectionRange: NSRange(location: composing.utf16.count, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        showCandidates(client: sender)
    }

    private func showCandidates(client sender: Any!) {
        let slice = Array(visibleSlice)
        let selected = highlight >= 0 ? (highlight - pageStart) : -1
        let hasPrev = pageStart > 0 || (!showingAssociations && rimePageNumber > 0)
        let hasNext = pageStart + pageSize < displayed.count || (!showingAssociations && !rimeIsLastPage)
        let barMode: CandidateBarMode = showingAssociations ? .association : .composing
        let anchor = Self.insertionRect(from: sender)
        // IMK callbacks and NSButton actions both run on the main thread,
        // but IMKInputController's ObjC overrides lack @MainActor annotations.
        nonisolated(unsafe) let controller = self
        MainActor.assumeIsolated {
            guard !slice.isEmpty else {
                CandidateBarWindow.shared.hide()
                return
            }
            CandidateBarWindow.shared.show(
                candidates: slice,
                highlight: selected,
                anchor: anchor,
                hasPreviousPage: hasPrev,
                hasNextPage: hasNext,
                mode: barMode,
                onSelect: { [weak controller] index in
                    guard let self = controller else { return }
                    _ = self.commitCandidate(at: self.pageStart + index, client: self.client())
                },
                onPage: { [weak controller] delta in
                    guard let self = controller else { return }
                    _ = self.changeCandidatePage(by: delta, client: self.client())
                }
            )
        }
    }

    private func hideCandidates() {
        MainActor.assumeIsolated { CandidateBarWindow.shared.hide() }
    }

    private func clearUI(client sender: Any!) {
        showingAssociations = false
        composing = ""
        displayed = []
        highlight = 0
        pageStart = 0
        documentContext = ""
        writingContext = nil
        (sender as? IMKTextInput)?.setMarkedText(
            "",
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        hideCandidates()
    }

    private func syncAssociationMarkedPreview(client sender: Any!) {
        guard showingAssociations,
              associationNavigated,
              displayed.indices.contains(highlight),
              let target = (sender as? IMKTextInput) ?? client() else { return }
        let preview = displayed[highlight].text
        target.setMarkedText(
            preview,
            selectionRange: NSRange(location: preview.utf16.count, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        associationHasMarkedPreview = true
    }

    private func clearAssociationMarkedPreview(client sender: Any?) {
        guard associationHasMarkedPreview else { return }
        associationHasMarkedPreview = false
        let target = (sender as? IMKTextInput) ?? (client() as? IMKTextInput)
        target?.setMarkedText(
            "",
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    private func dismissAssociations(recordSkip: Bool = false, client sender: Any? = nil) {
        guard showingAssociations else {
            clearAssociationMarkedPreview(client: sender)
            return
        }
        clearAssociationMarkedPreview(client: sender)
        if lastAssociationMetricsOpen, !forcingCommit, !IsSecureEventInputEnabled() {
            lastAssociationMetricsOpen = false
            if recordSkip {
                AssociationMetrics.shared.recordSkipAndContinue(
                    scene: lastAssociationScene,
                    source: lastAssociationSource
                )
            } else {
                AssociationMetrics.shared.recordDismiss(
                    scene: lastAssociationScene,
                    source: lastAssociationSource
                )
            }
        }
        if recordSkip,
           !forcingCommit,
           !IsSecureEventInputEnabled(),
           vocabulary.enabled,
           !lastAssociationTrigger.isEmpty,
           !lastAssociationCandidates.isEmpty {
            vocabulary.recordAssociationImpressions(
                after: lastAssociationTrigger,
                shown: lastAssociationCandidates,
                chosen: nil,
                bundleIdentifier: lastAssociationBundleID
            )
        }
        showingAssociations = false
        associationNavigated = false
        associationGeneration &+= 1
        lastAssociationTrigger = ""
        lastAssociationCandidates = []
        lastAssociationBundleID = nil
        displayed = []
        highlight = 0
        pageStart = 0
        hideCandidates()
    }

    private func presentAssociations(
        afterCommitted committed: String,
        priorDocumentContext: String,
        client sender: Any!
    ) {
        guard !forcingCommit,
              !IsSecureEventInputEnabled(),
              !(rime?.isAsciiMode ?? false),
              !committed.isEmpty else { return }
        let fullContext = PredictionContext.mergeContext(
            preceding: priorDocumentContext,
            session: sessionContext
        )
        let bundleID = (sender as? IMKTextInput)?.bundleIdentifier()
        let prevWord = (previousCommittedWord == committed) ? "" : previousCommittedWord
        associationTopicTracker.switchHostApp(bundleID)
        associationTopicTracker.ingestContext(fullContext)
        let scene = AppSceneBucket.classify(bundleIdentifier: bundleID)
        let asyncReq = AsyncSemanticRequest(
            trigger: committed,
            previousWord: prevWord,
            contextTail: fullContext,
            scene: scene,
            allowBilingual: scene == .ideTerminal && AssociationPreferences.isBilingualIDEEnabled()
        )
        let asyncEnabled = AssociationPreferences.isAsyncSemanticEnabled()
        let asyncHits = (asyncEnabled && asyncSemanticProvider.isAvailable)
            ? asyncSemanticProvider.cachedCandidates(for: asyncReq)
            : []
        let suggestions = AssociationPredictor.shared.predict(
            after: committed,
            context: fullContext,
            previousWord: prevWord,
            bundleIdentifier: bundleID,
            lexicon: .shared,
            vocabulary: vocabulary,
            ngramStore: .shared,
            topicTracker: associationTopicTracker,
            ranker: AssociationRankerFactory.shared,
            asyncCandidates: asyncHits
        )
        guard !suggestions.isEmpty else {
            dismissAssociations(client: sender)
            return
        }
        showingAssociations = true
        associationNavigated = false
        associationGeneration &+= 1
        let generation = associationGeneration
        lastAssociationTrigger = committed
        lastAssociationCandidates = suggestions.map(\.text)
        lastAssociationBundleID = bundleID
        lastAssociationScene = scene
        let initialSource: AssociationMetrics.Source = asyncHits.isEmpty ? .l1L2 : .l32A
        lastAssociationSource = initialSource
        lastAssociationMetricsOpen = !forcingCommit && !IsSecureEventInputEnabled()
        if lastAssociationMetricsOpen {
            AssociationMetrics.shared.recordImpression(scene: scene, source: initialSource)
        }
        displayed = suggestions
        highlight = AssociationPreferences.isAutoFocusBarEnabled() ? 0 : -1
        pageStart = 0
        rimePageNumber = 0
        rimeIsLastPage = true
        showCandidates(client: sender)

        // Stage 3 async semantic slow path: prefetch off the IMK keystroke
        // thread and gently merge only if the user has not navigated yet.
        if asyncEnabled, asyncSemanticProvider.isAvailable, asyncHits.isEmpty {
            final class WeakBox: @unchecked Sendable {
                weak var value: InputMethodController?
                init(_ value: InputMethodController?) { self.value = value }
            }
            let controllerBox = WeakBox(self)
            asyncSemanticProvider.prefetch(request: asyncReq) { freshHits in
                guard !freshHits.isEmpty else { return }
                DispatchQueue.main.async {
                    guard let self = controllerBox.value,
                          self.showingAssociations,
                          self.associationGeneration == generation,
                          !self.associationNavigated,
                          !IsSecureEventInputEnabled(),
                          AssociationPreferences.isAsyncSemanticEnabled() else { return }
                    let merged = AssociationPredictor.shared.predict(
                        after: committed,
                        context: fullContext,
                        previousWord: prevWord,
                        bundleIdentifier: bundleID,
                        lexicon: .shared,
                        vocabulary: self.vocabulary,
                        ngramStore: .shared,
                        topicTracker: self.associationTopicTracker,
                        ranker: AssociationRankerFactory.shared,
                        asyncCandidates: freshHits
                    )
                    guard !merged.isEmpty,
                          merged.map(\.text) != self.lastAssociationCandidates else { return }
                    if self.lastAssociationMetricsOpen, self.lastAssociationSource == .l1L2 {
                        self.lastAssociationSource = .l32A
                        AssociationMetrics.shared.promoteImpressionSource(
                            scene: self.lastAssociationScene,
                            from: .l1L2,
                            to: .l32A
                        )
                    }
                    self.lastAssociationCandidates = merged.map(\.text)
                    self.displayed = merged
                    self.highlight = AssociationPreferences.isAutoFocusBarEnabled() ? 0 : -1
                    self.pageStart = 0
                    self.showCandidates(client: self.client())
                }
            }
        }

        // Chromium/Electron/web editors sometimes reflow the caret rect one
        // frame after `insertText`. Re-anchor the visible bar smoothly.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            guard let self,
                  self.showingAssociations,
                  self.associationGeneration == generation else { return }
            let freshAnchor = Self.insertionRect(from: self.client())
            MainActor.assumeIsolated {
                CandidateBarWindow.shared.reposition(anchor: freshAnchor)
            }
        }
    }

    private func commitAssociation(at index: Int, client sender: Any!) -> Bool {
        guard showingAssociations, displayed.indices.contains(index) else { return false }
        let candidate = displayed[index]
        let priorDocContext = documentContext
        let previous = activePreviousChoice(matching: sessionContext)
        let bundleID = (sender as? IMKTextInput)?.bundleIdentifier()
        let shownSnapshot = lastAssociationCandidates
        let triggerSnapshot = lastAssociationTrigger
        let bundleSnapshot = lastAssociationBundleID
        let sceneSnapshot = lastAssociationScene
        let sourceSnapshot = lastAssociationSource
        let metricsWereOpen = lastAssociationMetricsOpen
        lastAssociationMetricsOpen = false
        dismissAssociations(client: sender)
        if metricsWereOpen, !forcingCommit, !IsSecureEventInputEnabled() {
            AssociationMetrics.shared.recordSelection(scene: sceneSnapshot, source: sourceSnapshot)
        }
        insertCommitted(candidate.text, client: sender)
        if !forcingCommit, !IsSecureEventInputEnabled(), vocabulary.enabled, sender is IMKTextInput {
            if !triggerSnapshot.isEmpty, !shownSnapshot.isEmpty {
                vocabulary.recordAssociationImpressions(
                    after: triggerSnapshot,
                    shown: shownSnapshot,
                    chosen: candidate.text,
                    bundleIdentifier: bundleSnapshot
                )
            }
            vocabulary.acceptAssociation(candidate.text, after: previous, bundleIdentifier: bundleID)
            vocabulary.recordSessionToken(candidate.text, bundleIdentifier: bundleID)
            associationTopicTracker.observe(word: candidate.text)
            lastVote = (candidate, PredictionContext(preedit: "", candidates: []), previous)
            recordPreviousChoice(candidate.text)
        }
        presentAssociations(
            afterCommitted: candidate.text,
            priorDocumentContext: priorDocContext,
            client: sender
        )
        return true
    }

    override func activateServer(_ sender: Any!) {
        // Prefer a stable US-QWERTY physical layout so keycodes match Squirrel /
        // librime expectations regardless of the system input source order.
        (sender as? IMKTextInput)?.overrideKeyboard(withKeyboardNamed: "com.apple.keylayout.ABC")
        super.activateServer(sender)
        BridgeNotificationRelay.ensureRegistered()
        bridge.publishActiveSession(
            sessionID: voiceSessionID,
            clientBundleID: (sender as? IMKTextInput)?.bundleIdentifier()
        )
        lastSessionPublishAt = Date()
        NotificationCenter.default.removeObserver(
            self,
            name: BridgeNotificationRelay.localNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(pollBridge),
            name: BridgeNotificationRelay.localNotification,
            object: nil
        )
        // A scheduled timer retains its target. Keep only the active input
        // client polling; an old controller must never consume a new result.
        bridgeTimer?.invalidate()
        bridgeTimer = Timer.scheduledTimer(
            timeInterval: 0.05, target: self, selector: #selector(pollBridge),
            userInfo: nil, repeats: true
        )
        pollBridge()
    }

    override func deactivateServer(_ sender: Any!) {
        bridgeTimer?.invalidate()
        bridgeTimer = nil
        deliveryGeneration &+= 1
        clientReportsDocumentState = false
        inFlightDeliveryRequestID = nil
        NotificationCenter.default.removeObserver(
            self,
            name: BridgeNotificationRelay.localNotification,
            object: nil
        )
        bridge.clearActiveSession(sessionID: voiceSessionID)
        MainActor.assumeIsolated { ModeSwitchHUD.shared.hide() }
        dismissAssociations(client: sender)
        hideCandidates()
        commitComposition(sender)
        lastVote = nil
        previousChoice = ""
        sessionContext = ""
        super.deactivateServer(sender)
    }

    /// Squirrel commits the raw input buffer on force-commit (focus loss, etc.).
    override func commitComposition(_ sender: Any!) {
        if showingAssociations {
            dismissAssociations(client: sender)
            return
        }
        forcingCommit = true
        defer { forcingCommit = false }
        guard let rime else {
            clearUI(client: sender)
            return
        }
        if !displayed.isEmpty {
            _ = commitHighlighted(client: sender)
            if composing.isEmpty { return }
        }
        let raw = rime.rawInput
        if !raw.isEmpty {
            insertCommitted(raw, client: sender)
        } else if !composing.isEmpty {
            insertCommitted(composing, client: sender)
        }
        rime.clear()
        clearUI(client: sender)
    }

    private func commitHighlighted(client sender: Any!) -> Bool {
        guard !composing.isEmpty else { return false }
        guard !displayed.isEmpty else {
            if let flushed = rime?.commitComposition() {
                insertCommitted(flushed, client: sender)
            } else {
                insertCommitted(composing, client: sender)
                rime?.clear()
            }
            refresh(client: sender)
            return true
        }
        return commitCandidate(at: highlight, client: sender)
    }

    private func commitCandidate(at index: Int, client sender: Any!) -> Bool {
        if showingAssociations {
            return commitAssociation(at: index, client: sender)
        }
        guard displayed.indices.contains(index) else { return false }
        let candidate = displayed[index]
        let priorDocContext = documentContext
        let committedPrefix = PredictionContext.committedPrefix(fromPreedit: composing)
        let rawBefore = rime?.rawInput ?? ""
        let pending = String(composing.dropFirst(committedPrefix.count))
        let vote = PredictionContext(preedit: pending, candidates: [])
        let previous = activePreviousChoice(matching: documentContext + committedPrefix)
        func accepted() {
            guard !forcingCommit, !IsSecureEventInputEnabled(), vocabulary.enabled,
                  sender is IMKTextInput else { return }
            let bundleID = (sender as? IMKTextInput)?.bundleIdentifier()
            ranker.record(candidate, context: vote)
            vocabulary.accept(candidate.text, code: pending, previous: previous, bundleIdentifier: bundleID)
            vocabulary.recordSessionToken(candidate.text, bundleIdentifier: bundleID)
            associationTopicTracker.observe(word: candidate.text)
            lastVote = (candidate, vote, previous)
            recordPreviousChoice(candidate.text)
        }

        // A personal completion replaces all *pending* keys. Do not segment
        // a typo as extra syllables or lose an inline prefix already chosen.
        if candidate.source == PersonalVocabulary.candidateSource || candidate.source == WritingContext.source {
            accepted()
            let committed = committedPrefix + candidate.text
            insertCommitted(committed, client: sender)
            rime?.clear()
            clearUI(client: sender)
            presentAssociations(
                afterCommitted: committed,
                priorDocumentContext: priorDocContext,
                client: sender
            )
            return true
        }

        // Prefer a same-text Rime peer so librime can keep unused syllables
        // after a prefix confirm (合成行没有 engineIndex，直接 clear 会吞掉后半段).
        let rimePeer = displayed.first {
            $0.text == candidate.text && $0.engineIndex >= 0
                && $0.source != PinyinTypoCorrector.typoFixSource
                && $0.source != ReasoningCandidate.source
        }
        let selectable = rimePeer ?? candidate

        let isSynthetic = selectable.source == PinyinTypoCorrector.typoFixSource
            || selectable.source == ReasoningCandidate.source
            || selectable.engineIndex < 0

        if isSynthetic {
            accepted()
            let ok = commitTextKeepingRemainder(
                selectable.text,
                rawBefore: rawBefore,
                client: sender
            )
            if ok, composing.isEmpty {
                presentAssociations(
                    afterCommitted: selectable.text,
                    priorDocumentContext: priorDocContext,
                    client: sender
                )
            }
            return ok
        }

        guard let rime else {
            let ok = commitTextKeepingRemainder(
                selectable.text,
                rawBefore: rawBefore,
                client: sender
            )
            if ok, composing.isEmpty {
                presentAssociations(
                    afterCommitted: selectable.text,
                    priorDocumentContext: priorDocContext,
                    client: sender
                )
            }
            return ok
        }
        guard let outcome = rime.selectCandidate(selectable.engineIndex) else { return false }
        accepted()
        let flushedText: String?
        if case .flushed(let text) = outcome {
            insertCommitted(text, client: sender)
            flushedText = text
        } else {
            flushedText = nil
        }
        highlight = 0
        pageStart = 0
        refresh(client: sender)

        // Safety net: if librime emptied the composition despite a shorter
        // selection, re-feed the unused syllables so selection can continue.
        if composing.isEmpty {
            let consumed = flushedText ?? selectable.text
            if let remaining = PartialPinyinCommit.remainingCode(
                afterCommitting: consumed,
                rawInput: rawBefore
            ), !remaining.isEmpty {
                feedLatinCode(remaining, client: sender)
            }
        }
        if composing.isEmpty {
            presentAssociations(
                afterCommitted: flushedText ?? selectable.text,
                priorDocumentContext: priorDocContext,
                client: sender
            )
        }
        return true
    }

    /// Insert confirmed text, then restore any unused pinyin into a fresh
    /// composition instead of wiping the whole session.
    private func commitTextKeepingRemainder(
        _ text: String,
        rawBefore: String,
        client sender: Any!
    ) -> Bool {
        insertCommitted(text, client: sender)
        rime?.clear()
        if let remaining = PartialPinyinCommit.remainingCode(
            afterCommitting: text,
            rawInput: rawBefore
        ), !remaining.isEmpty {
            feedLatinCode(remaining, client: sender)
        } else {
            clearUI(client: sender)
        }
        return true
    }

    private func feedLatinCode(_ latin: String, client sender: Any!) {
        guard let rime else {
            clearUI(client: sender)
            return
        }
        for character in latin.lowercased() where character.isASCII && character.isLetter {
            guard let value = character.unicodeScalars.first?.value else { continue }
            _ = rime.process(keycode: value, modifiers: 0)
        }
        highlight = 0
        pageStart = 0
        refresh(client: sender)
        if composing.isEmpty {
            clearUI(client: sender)
        }
    }

    /// When raw Latin input fails full syllable segmentation, try adjacent
    /// letter swap and Cantonese-friendly fuzzy recoveries, then look up words.
    /// Preedit stays as typed.
    static func mergeTypoFixCandidates(
        engineCandidates: [RimeCandidate],
        rawInput: String,
        asciiMode: Bool,
        lookup: (String) -> [RimeCandidate]
    ) -> [RimeCandidate] {
        guard !asciiMode else { return engineCandidates }
        let latin = PinyinTypoCorrector.latinCode(from: rawInput)
        var codes: [String] = []
        if let corrected = PinyinTypoCorrector.correctAdjacentSwap(latin) {
            codes.append(corrected)
        }
        if PinyinFuzzyCorrector.isEnabled() {
            for recovered in PinyinFuzzyCorrector.recoverUnsegmentable(latin) where !codes.contains(recovered) {
                codes.append(recovered)
            }
        }
        guard !codes.isEmpty else { return engineCandidates }

        var recovered: [RimeCandidate] = []
        var seenText = Set<String>()
        for code in codes.prefix(3) {
            for candidate in lookup(code) {
                guard seenText.insert(candidate.text).inserted else { continue }
                recovered.append(RimeCandidate(
                    text: candidate.text,
                    comment: "↔\(code)",
                    engineIndex: -1,
                    rawWeight: candidate.rawWeight,
                    source: PinyinTypoCorrector.typoFixSource
                ))
            }
        }
        guard !recovered.isEmpty else { return engineCandidates }
        if engineCandidates.isEmpty { return recovered }
        // Prefer Rime rows when text collides so partial select keeps remainder.
        return PartialPinyinCommit.preferRimeRows(recovered + engineCandidates)
    }

    /// Keep synthesised rows first after Core ML rerank.
    static func pinSyntheticCandidates(_ candidates: [RimeCandidate]) -> [RimeCandidate] {
        let syntheticSources: Set<String> = [
            ReasoningCandidate.source,
            PinyinTypoCorrector.typoFixSource,
        ]
        let pinned = candidates.filter { syntheticSources.contains($0.source ?? "") }
        let rest = candidates.filter { !syntheticSources.contains($0.source ?? "") }
        return pinned + rest
    }

    /// Inject a full-line composition from the mixed reasoning engine.
    /// Only high-confidence (or medium + mixed/fuzzy) rows go first — low-confidence
    /// guesses stay out so they don't fight Rime and force extra attention.
    static func mergeReasoningCandidates(
        engineCandidates: [RimeCandidate],
        rawInput: String,
        documentContext: String,
        asciiMode: Bool,
        style: MixedOutputStyle = MixedOutputStyle.load()
    ) -> [RimeCandidate] {
        guard !asciiMode else { return engineCandidates }
        // Never spin-wait for the background dictionary parse on a key event.
        // Rime is usable while the optional composer is warming up.
        guard PinyinLexicon.shared.isReady else { return engineCandidates }
        ExternalLexicon.shared.ensureLoaded()
        guard let composition = MixedTokenAnalyzer.compose(
            rawInput: rawInput,
            documentContext: documentContext,
            style: style
        ) else {
            return engineCandidates
        }

        // Align with Rime when the page already has a better full phrase
        // (魔法帮 composer vs 魔法棒 on the Rime page).
        let reconciled = ReasoningRimeReconciler.reconcile(
            composed: composition.text,
            rimeCandidates: engineCandidates
        )
        let finalText = reconciled.text
        if engineCandidates.first?.text == finalText {
            return engineCandidates
        }

        let isMixed = composition.hasProperNoun || composition.hasEnglish
        let worthShowing: Bool
        switch composition.confidence {
        case .high:
            worthShowing = true
        case .medium:
            // Medium only when it clearly adds value (English mix, fuzzy, or Rime peer).
            worthShowing = isMixed || composition.fuzzyEdits > 0
                || reconciled.usedRimePeer || finalText.count >= 4
        case .low:
            worthShowing = isMixed || reconciled.usedRimePeer
        }
        guard worthShowing else { return engineCandidates }

        // If we only "won" by copying a Rime peer, just pin that Rime row —
        // don't invent a duplicate synthetic with a wand badge unless mixed/fuzzy.
        if reconciled.usedRimePeer,
           !isMixed,
           composition.fuzzyEdits == 0,
           let peerIndex = engineCandidates.firstIndex(where: { $0.text == finalText }) {
            var merged = engineCandidates
            let peer = merged.remove(at: peerIndex)
            merged.insert(peer, at: 0)
            var seen = Set<String>()
            return merged.filter { seen.insert($0.text).inserted }
        }

        let synthetic = RimeCandidate(
            text: finalText,
            comment: isMixed ? "mixed" : (composition.fuzzyEdits > 0 ? "fuzzy" : "reason"),
            engineIndex: -1,
            rawWeight: composition.score,
            source: ReasoningCandidate.source
        )
        if engineCandidates.isEmpty {
            return [synthetic]
        }
        var merged = engineCandidates
        switch composition.confidence {
        case .high:
            merged.insert(synthetic, at: 0)
        case .medium:
            if isMixed || composition.fuzzyEdits > 0 || reconciled.usedRimePeer {
                merged.insert(synthetic, at: 0)
            } else {
                merged.insert(synthetic, at: min(1, merged.count))
            }
        case .low:
            merged.insert(synthetic, at: min(1, merged.count))
        }
        // Deduplicate by text; keep Rime's engineIndex when it matches a synthetic.
        return PartialPinyinCommit.preferRimeRows(merged)
    }

    private func insertCommitted(_ text: String, client sender: Any!) {
        guard !text.isEmpty else { return }
        (sender as? IMKTextInput)?.insertText(
            text, replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        appendSessionContext(text)
    }

    private func appendSessionContext(_ text: String) {
        guard !IsSecureEventInputEnabled(), !text.isEmpty else { return }
        sessionContext += text
        let limit = PredictionContext.contextCharacterLimit * 2
        if sessionContext.count > limit {
            sessionContext = String(sessionContext.suffix(limit))
        }
    }

    private static func insertionRect(from sender: Any!) -> NSRect {
        guard let client = sender as? IMKTextInput else {
            return NSRect(x: 80, y: 80, width: 1, height: 16)
        }
        var rect = NSRect.zero
        _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect)
        if rect.width < 1 || rect.height < 1 {
            return NSRect(x: 80, y: 80, width: 1, height: 16)
        }
        return rect
    }

    /// Query once before marking text. IMK returns UTF-16 ranges and may
    /// decline document access or return NSNotFound for the document length.
    private static func surroundingText(from sender: Any!) -> (String?, String) {
        guard !IsSecureEventInputEnabled(), let client = sender as? IMKTextInput else { return (nil, "") }
        let selection = client.selectedRange()
        let cursor = selection.location
        guard cursor >= 0, cursor != NSNotFound else { return (nil, "") }
        let total = client.length()
        let knownLength = total >= 0 && total != NSNotFound
        guard !knownLength || cursor <= total else { return (nil, "") }
        let n = min(cursor, WritingContext.leftLimit)
        let before = n == 0 ? "" : client.attributedSubstring(from: NSRange(location: cursor - n, length: n))?.string
        guard knownLength, selection.length >= 0, selection.length <= total - cursor else { return (before, "") }
        let start = cursor + selection.length
        let m = min(total - start, WritingContext.rightLimit)
        guard m > 0 else { return (before, "") }
        return (before, client.attributedSubstring(from: NSRange(location: start, length: m))?.string ?? "")
    }

    @objc func toggleVoice(_ sender: Any?) {
        if let state = bridge.load(), !state.isExpired() {
            switch state.status {
            case .requested, .recording:
                _ = bridge.update(.stopRequested, from: state)
                return
            case .stopRequested, .processing:
                return
            default:
                break
            }
        }
        _ = bridge.request(sessionID: voiceSessionID)
        if NSRunningApplication.runningApplications(withBundleIdentifier: "app.vibevoice.oss.macos").isEmpty {
            openMainApp(nil)
        }
    }

    @objc func showHelp(_ sender: Any?) {
        MainActor.assumeIsolated { InputMethodHelpPanel.shared.show() }
    }

    @objc func openMainApp(_ sender: Any?) {
        let bundleID = "app.vibevoice.oss.macos"
        let config = NSWorkspace.OpenConfiguration()
        config.activates = sender != nil
        let installedLinghan = URL(fileURLWithPath: "/Applications/Linghan.app")
        let installedLegacy = URL(fileURLWithPath: "/Applications/Vibe Voice OSS.app")
        if Bundle(url: installedLinghan)?.bundleIdentifier == bundleID {
            NSWorkspace.shared.openApplication(at: installedLinghan, configuration: config)
        } else if Bundle(url: installedLegacy)?.bundleIdentifier == bundleID {
            NSWorkspace.shared.openApplication(at: installedLegacy, configuration: config)
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
    }

    @objc func openLogsFolder(_ sender: Any?) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VibeVoiceOSS/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc func openUserLexicon(_ sender: Any?) {
        let url = ExternalLexicon.projectLexiconURL().deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    @objc func openDocumentation(_ sender: Any?) {
        guard let url = URL(string: "https://github.com/jeffincn/vibe-voice-oss") else { return }
        NSWorkspace.shared.open(url)
    }

    @MainActor @objc func showAbout(_ sender: Any?) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let alert = NSAlert()
        alert.icon = NSApplication.shared.applicationIconImage
        alert.messageText = chinese ? "灵翰" : "Linghan"
        let engine: String
        if rime == nil {
            engine = chinese ? "拼音引擎不可用" : "Pinyin unavailable"
        } else if case .ready = ranker.status {
            engine = chinese ? "拼音 · Core ML 候选排序" : "Pinyin · Core ML ranking"
        } else {
            engine = chinese ? "拼音 · 本地词频排序" : "Pinyin · Local ranking"
        }
        alert.informativeText = chinese
            ? "版本 \(version)（\(build)）\n\(engine)\n支持中英混输、智能组句与语音输入。"
            : "Version \(version) (\(build))\n\(engine)\nMixed Chinese/English, smart phrases, and voice input."
        alert.alertStyle = .informational
        alert.addButton(withTitle: chinese ? "好" : "OK")
        alert.runModal()
    }

    override func menu() -> NSMenu! {
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let menu = NSMenu(title: chinese ? "灵翰" : "Linghan")
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }

        menu.addItem(item(chinese ? "语音输入" : "Voice Input", #selector(toggleVoice(_:))))
        menu.addItem(.separator())
        menu.addItem(item(chinese ? "快捷键说明…" : "Keyboard Shortcuts…", #selector(showHelp(_:))))
        menu.addItem(item(
            chinese ? "打开灵翰…" : "Open Linghan…",
            #selector(openMainApp(_:))
        ))
        menu.addItem(item(chinese ? "日志…" : "Logs…", #selector(openLogsFolder(_:))))
        menu.addItem(item(chinese ? "用户词典…" : "User Lexicon…", #selector(openUserLexicon(_:))))
        menu.addItem(.separator())
        menu.addItem(item(
            chinese ? "使用说明（GitHub）…" : "Documentation (GitHub)…",
            #selector(openDocumentation(_:))
        ))
        menu.addItem(item(chinese ? "关于灵翰" : "About Linghan", #selector(showAbout(_:))))
        return menu
    }
}

typealias VibeVoiceInputController = InputMethodController
