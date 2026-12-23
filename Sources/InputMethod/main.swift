import AppKit
import Carbon
import InputMethodKit
import VibeVoicePinyin

private enum InputSourceCommand: String {
    case register = "--register-input-source"
    case enable = "--enable-input-source"
    case select = "--select-input-source"
    case rimeSmoke = "--rime-smoke"
}

private func inputSourceID(_ source: TISInputSource) -> String? {
    guard let property = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
        return nil
    }
    return Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
}

private func inputSourceBoolean(_ source: TISInputSource, _ key: CFString) -> Bool {
    guard let property = TISGetInputSourceProperty(source, key) else {
        return false
    }
    return CFBooleanGetValue(
        Unmanaged<CFBoolean>.fromOpaque(property).takeUnretainedValue()
    )
}

private func installedInputSources() -> [TISInputSource] {
    (TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource]) ?? []
}

/// Text Input Sources rebuilds its cache asynchronously after registration, so
/// a mode looked up immediately by the installer is often not there yet.
private func awaitInputSource(_ modeID: String) -> TISInputSource? {
    for attempt in 0..<10 {
        if let source = installedInputSources().first(where: { inputSourceID($0) == modeID }) {
            return source
        }
        if attempt < 9 { Thread.sleep(forTimeInterval: 0.3) }
    }
    return nil
}

private func runInputSourceCommand(_ command: InputSourceCommand) -> Int32 {
    guard let bundleID = Bundle.main.bundleIdentifier else {
        fputs("error: missing input method bundle identifier\n", stderr)
        return 1
    }
    let modeID = "\(bundleID).Hans"

    switch command {
    case .register:
        let status = TISRegisterInputSource(Bundle.main.bundleURL as CFURL)
        if status != noErr {
            fputs("error: TISRegisterInputSource failed with status \(status)\n", stderr)
            return 1
        }
    case .enable:
        // Enabling the parent can recreate its modes. Fetch the live mode
        // afterwards. Disabling an already selected parent first can leave
        // a history-only record in Text Input Sources.
        for id in [bundleID, modeID] {
            guard let source = awaitInputSource(id) else { return 1 }
            let status = TISEnableInputSource(source)
            if status != noErr && !inputSourceBoolean(source, kTISPropertyInputSourceIsEnabled) {
                fputs("error: TISEnableInputSource(\(id)) returned \(status)\n", stderr)
                return 1
            }
        }
        for _ in 0..<10 {
            let enabled = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] ?? []
            if let live = enabled.first(where: { inputSourceID($0) == modeID }),
               inputSourceBoolean(live, kTISPropertyInputSourceIsSelectCapable),
               let property = TISGetInputSourceProperty(live, kTISPropertyLocalizedName) {
                let name = Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
                print("enabled input source: \(name) (\(modeID))")
                if name != "灵翰" && name != "Linghan" {
                    fputs("warning: outdated input name; reopen Keyboard settings or log out\n", stderr)
                }
                return 0
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        fputs("error: input source missing from enabled list: \(modeID)\n", stderr)
        return 1
    case .select:
        guard let source = awaitInputSource(modeID) else {
            fputs("error: input source not found: \(modeID)\n", stderr)
            return 1
        }
        guard inputSourceBoolean(source, kTISPropertyInputSourceIsSelectCapable) else {
            fputs("warning: \(modeID) is not selectable yet; logout will refresh it\n", stderr)
            return 0
        }
        // Re-select even when TIS claims this source is already selected. That
        // flag can survive an upgrade while the live IMK connection is gone.
        if inputSourceBoolean(source, kTISPropertyInputSourceIsSelected) {
            if let abc = awaitInputSource("com.apple.keylayout.ABC") {
                _ = TISSelectInputSource(abc)
            }
        }
        // -50 here means the caller is outside the logged-in user's GUI
        // session, which is what the installer's `launchctl asuser` avoids.
        let status = TISSelectInputSource(source)
        if status != noErr {
            fputs("warning: TISSelectInputSource returned \(status); logout will refresh it\n", stderr)
            return 0
        }
        print("selected input source: \(modeID)")
    case .rimeSmoke:
        // A release must work on a fresh Mac without borrowing the developer's
        // compiled dictionaries, model override or learned selections.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        guard let engine = VibeVoiceRimeEngine(dataDirectory: scratch) else {
            fputs("error: packaged Rime engine failed to initialize\n", stderr)
            return 1
        }
        for scalar in "nihao".unicodeScalars {
            let result = engine.process(keycode: scalar.value, modifiers: 0)
            guard result.handled else {
                fputs("error: Rime did not handle smoke-test key: \(scalar)\n", stderr)
                return 1
            }
        }
        let snapshot = engine.snapshot()
        let ranker = CoreMLCandidateRanker(
            fallback: PassthroughCandidateRanker(persistLearning: false),
            modelURL: CandidateRankerFactory.bundledModelURL()
        )
        let ranked = ranker.rank(PredictionContext(preedit: snapshot.preedit, candidates: snapshot.candidates))
        guard ranker.lastInferenceUsed, let greeting = ranked.first(where: { $0.text == "你好" }),
              engine.selectCandidate(greeting.engineIndex) == .flushed("你好") else {
            fputs("error: Rime/Core ML could not select 你好 (\(ranker.status))\n", stderr)
            return 1
        }
        print("Rime + Core ML passed: \(snapshot.preedit) → 你好 (committed)")
        for (code, expected) in [("linghan", "灵翰"), ("kaixin", "😀")] {
            guard engine.lookupCandidates(forPinyin: code).contains(where: { $0.text == expected }) else {
                fputs("error: missing bundled dictionary entry for \(code)\n", stderr)
                return 1
            }
        }
        AssociationPredictor.shared.prepareForUse()
        let assoc = AssociationPredictor.shared.predict(after: "攀登")
        guard assoc.contains(where: { $0.text == "高峰" }) else {
            fputs("error: missing bundled association entry for 攀登 → 高峰\n", stderr)
            return 1
        }
        print("Associations passed: 攀登 → \(assoc.prefix(5).map(\.text).joined(separator: ", "))")
    }
    return 0
}

if CommandLine.arguments.count == 2,
   let command = InputSourceCommand(rawValue: CommandLine.arguments[1]) {
    exit(runInputSourceCommand(command))
}

final class InputMethodMain: NSObject, NSApplicationDelegate {
    private var server: IMKServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Candidate UI is a custom non-activating panel (`CandidateBarWindow`).
        // `IMKCandidates` is intentionally not created: it becomes key and
        // swallows digit / arrow events while visible.
        server = IMKServer(
            name: "VibeVoiceInputMethod_Connection",
            bundleIdentifier: "app.vibevoice.oss.inputmethod.pinyin"
        )
    }
}

let app = NSApplication.shared
let delegate = InputMethodMain()
app.delegate = delegate
app.run()
