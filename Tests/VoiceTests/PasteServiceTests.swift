import XCTest
@testable import VibeVoiceOSS

final class PasteServiceTests: XCTestCase {
    func testClaudeCodeAndTerminalsUseTheApplicationsPasteHandler() {
        let access = PasteAccess(accessibility: true, postEvents: true)
        for id in ["com.anthropic.claudefordesktop", "com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2"] {
            XCTAssertEqual(access.preferredMethod(bundleID: id, name: nil), .pasteboard, id)
        }
        XCTAssertEqual(access.preferredMethod(bundleID: nil, name: "Claude"), .pasteboard)
        XCTAssertEqual(access.preferredMethod(bundleID: nil, name: "Ghostty"), .pasteboard)
        let axOnly = PasteAccess(accessibility: true, postEvents: false)
        XCTAssertEqual(axOnly.preferredMethod(bundleID: "com.mitchellh.ghostty", name: nil), .appleScript)
    }

    func testUnlistedElectronEditorUsesPasteWithoutChangingNativeEditorBehavior() throws {
        let access = PasteAccess(accessibility: true, postEvents: true)
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).app")
        let frameworks = app.appendingPathComponent("Contents/Frameworks")
        try FileManager.default.createDirectory(at: frameworks, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app) }
        XCTAssertEqual(access.preferredMethod(bundleID: "test.editor", name: "Editor", bundleURL: app), .accessibility)
        try FileManager.default.createDirectory(
            at: frameworks.appendingPathComponent("Electron Framework.framework"), withIntermediateDirectories: false
        )
        XCTAssertEqual(access.preferredMethod(bundleID: "test.editor", name: "Editor", bundleURL: app), .pasteboard)
    }

    func testCodexUsesPasteEvenWhenDisplayNameIsLocalized() {
        let access = PasteAccess(accessibility: true, postEvents: true)
        XCTAssertEqual(access.preferredMethod(bundleID: "com.openai.codex", name: nil), .pasteboard)
        XCTAssertEqual(access.preferredMethod(bundleID: "com.apple.dt.Xcode", name: "Xcode"), .accessibility)
    }

    func testEventPermissionAloneCanPasteButCannotWriteDirectly() {
        let access = PasteAccess(accessibility: false, postEvents: true)
        XCTAssertEqual(access.preferredMethod(bundleID: "com.openai.codex", name: nil), .pasteboard)
        XCTAssertEqual(access.preferredMethod(bundleID: "com.apple.TextEdit", name: nil), .pasteboard)
    }

    func testNoPermissionDoesNotAttemptAnyInsertion() {
        let denied = PasteAccess(accessibility: false, postEvents: false)
        XCTAssertNil(denied.preferredMethod(bundleID: "com.openai.codex", name: nil))
        XCTAssertNil(denied.preferredMethod(bundleID: "com.apple.TextEdit", name: nil))
    }
}
