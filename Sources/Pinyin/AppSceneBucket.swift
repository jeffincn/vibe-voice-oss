import Foundation

/// Host-application scene bucket used for local association routing and
/// bilingual IDE/terminal triggering. Derived purely in memory from
/// `IMKTextInput.bundleIdentifier()` and never sent over the network.
public enum AppSceneBucket: String, Codable, Sendable, CaseIterable {
    case general
    case ideTerminal
    case messaging
    case document

    /// Raw 2-bit domain tag stored inside `LHAN` v1 `NgramPosting.flags`.
    public var domainTag: UInt8 {
        switch self {
        case .general: return 0
        case .ideTerminal: return 1
        case .messaging: return 2
        case .document: return 3
        }
    }

    public init(domainTag: UInt8) {
        switch domainTag & 0x03 {
        case 1: self = .ideTerminal
        case 2: self = .messaging
        case 3: self = .document
        default: self = .general
        }
    }

    private static let ideExactIDs: Set<String> = [
        "com.apple.dt.xcode",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "dev.warp.warp-stable",
        "com.mitchellh.ghostty",
        "dev.zed.zed",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "com.exafunction.windsurf",
        "com.sublimetext.4",
    ]

    private static let messagingExactIDs: Set<String> = [
        "com.tencent.xinwechat",
        "com.electron.lark",
        "com.bytedance.feishu",
        "com.tinyspeck.slackmacgap",
        "com.hnc.discord",
        "com.apple.mobilesms",
        "ru.keepcoder.telegram",
        "com.alibaba.dingtalkmac",
        "com.tencent.qq",
    ]

    private static let documentExactIDs: Set<String> = [
        "notion.id",
        "md.obsidian",
        "com.apple.notes",
        "com.apple.iwork.pages",
        "com.microsoft.word",
        "com.lukilabs.lukiapp", // Craft
        "abnerworks.typora",
        "net.shinyfrog.bear",
        "com.linear",
    ]

    public static func classify(bundleIdentifier: String?) -> AppSceneBucket {
        guard let raw = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return .general
        }
        let id = raw.lowercased()
        if ideExactIDs.contains(id)
            || id.hasPrefix("com.jetbrains.")
            || id.contains("cursor")
            || id.contains("vscode")
            || id.contains("xcode")
            || id.contains("antigravity")
            || id.contains("windsurf")
            || id.contains("iterm")
            || id.contains("ghostty")
            || id.contains("warp-stable") {
            return .ideTerminal
        }
        if messagingExactIDs.contains(id)
            || id.contains("wechat")
            || id.contains("feishu")
            || id.contains("lark")
            || id.contains("slack")
            || id.contains("discord")
            || id.contains("telegram")
            || id.contains("dingtalk") {
            return .messaging
        }
        if documentExactIDs.contains(id)
            || id.contains("notion")
            || id.contains("obsidian")
            || id.contains("typora") {
            return .document
        }
        return .general
    }
}

/// Shared preferences controlling post-commit association behavior across
/// `Linghan.app` (Settings UI) and `VibeVoiceInputMethod.app` (IMK server).
public enum AssociationPreferences {
    public static let bilingualIDEDisabledKey = "association.bilingualIDE.disabled"
    public static let spaceCommitDisabledKey = "association.spaceCommit.disabled"
    public static let autoFocusBarDisabledKey = "association.autoFocusBar.disabled"
    public static let asyncSemanticDisabledKey = "association.asyncSemantic.disabled"

    /// Default `true`: IDE/Terminal apps suggest English technical terms after
    /// Chinese verbs (e.g. `优化 → latency`, `跑 → benchmark`).
    public static func isBilingualIDEEnabled(defaults: UserDefaults? = nil) -> Bool {
        let store = defaults ?? UserDefaults(suiteName: CandidateRankerFactory.defaultsSuiteName)
        return store?.bool(forKey: bilingualIDEDisabledKey) != true
    }

    public static func setBilingualIDEEnabled(_ enabled: Bool, defaults: UserDefaults? = nil) {
        let store = defaults ?? UserDefaults(suiteName: CandidateRankerFactory.defaultsSuiteName)
        store?.set(!enabled, forKey: bilingualIDEDisabledKey)
    }

    /// Default `true`: automatically focus/highlight item #1 in the
    /// association candidate bar when associations appear. Turn off manually
    /// to show associations without pre-selecting any candidate.
    public static func isAutoFocusBarEnabled(defaults: UserDefaults? = nil) -> Bool {
        let store = defaults ?? UserDefaults(suiteName: CandidateRankerFactory.defaultsSuiteName)
        return store?.bool(forKey: autoFocusBarDisabledKey) != true
    }

    public static func setAutoFocusBarEnabled(_ enabled: Bool, defaults: UserDefaults? = nil) {
        let store = defaults ?? UserDefaults(suiteName: CandidateRankerFactory.defaultsSuiteName)
        store?.set(!enabled, forKey: autoFocusBarDisabledKey)
    }

    /// Default `true`: pressing Space commits the focused association item and
    /// chains into the next association. Shift+Space inserts a literal space;
    /// Return still sends/newlines until Tab or arrows are used.
    public static func isSpaceCommitEnabled(defaults: UserDefaults? = nil) -> Bool {
        let store = defaults ?? UserDefaults(suiteName: CandidateRankerFactory.defaultsSuiteName)
        return store?.bool(forKey: spaceCommitDisabledKey) != true
    }

    public static func setSpaceCommitEnabled(_ enabled: Bool, defaults: UserDefaults? = nil) {
        let store = defaults ?? UserDefaults(suiteName: CandidateRankerFactory.defaultsSuiteName)
        store?.set(!enabled, forKey: spaceCommitDisabledKey)
    }

    /// Default `true`: run the non-blocking Stage 3 semantic slow path off the
    /// IMK keystroke thread and merge cached candidates into L1+L2 ranking.
    public static func isAsyncSemanticEnabled(defaults: UserDefaults? = nil) -> Bool {
        let store = defaults ?? UserDefaults(suiteName: CandidateRankerFactory.defaultsSuiteName)
        return store?.bool(forKey: asyncSemanticDisabledKey) != true
    }

    public static func setAsyncSemanticEnabled(_ enabled: Bool, defaults: UserDefaults? = nil) {
        let store = defaults ?? UserDefaults(suiteName: CandidateRankerFactory.defaultsSuiteName)
        store?.set(!enabled, forKey: asyncSemanticDisabledKey)
    }
}
