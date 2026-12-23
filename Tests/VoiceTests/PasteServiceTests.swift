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

    func testAntigravityPrefersPasteboardInsertion() {
        let fullAccess = PasteAccess(accessibility: true, postEvents: true)
        XCTAssertEqual(fullAccess.preferredMethod(bundleID: "com.google.antigravity", name: nil), .pasteboard)
        let axOnly = PasteAccess(accessibility: true, postEvents: false)
        XCTAssertEqual(axOnly.preferredMethod(bundleID: "com.google.antigravity", name: nil), .appleScript)
    }

    func testWeChatPrefersPasteboardInsertion() {
        let fullAccess = PasteAccess(accessibility: true, postEvents: true)
        XCTAssertEqual(fullAccess.preferredMethod(bundleID: "com.tencent.xinWeChat", name: nil), .pasteboard)
        let axOnly = PasteAccess(accessibility: true, postEvents: false)
        XCTAssertEqual(axOnly.preferredMethod(bundleID: "com.tencent.xinWeChat", name: nil), .appleScript)
    }

    func testPlainPasteMenuShortcutMatching() {
        XCTAssertTrue(PasteService.isPlainPasteMenuShortcut(cmdChar: "V", modifiers: 0, enabled: true))
        XCTAssertTrue(PasteService.isPlainPasteMenuShortcut(cmdChar: "v", modifiers: 0, enabled: nil))
        XCTAssertFalse(PasteService.isPlainPasteMenuShortcut(cmdChar: "V", modifiers: 3, enabled: true))
        XCTAssertFalse(PasteService.isPlainPasteMenuShortcut(cmdChar: "V", modifiers: 1, enabled: true))
        XCTAssertFalse(PasteService.isPlainPasteMenuShortcut(cmdChar: "V", modifiers: 8, enabled: true))
        XCTAssertFalse(PasteService.isPlainPasteMenuShortcut(cmdChar: "V", modifiers: 0, enabled: false))
        XCTAssertFalse(PasteService.isPlainPasteMenuShortcut(cmdChar: "C", modifiers: 0, enabled: true))
    }

    func testAudioCaptureStopReturnsPromptlyWithoutDeadlock() {
        let capture = AudioCaptureService()
        capture.stop()
        capture.stop()
    }

    @MainActor
    func testCancelActiveSessionWhenIdleResetsSafely() {
        let state = AppState(autoBootstrap: false)
        state.cancelActiveSession()
        XCTAssertEqual(state.phase, .idle)
        XCTAssertFalse(state.isVoicePipelineActive)
    }

    func testAccessibilityMutationVerificationFallsBackWhenOpaqueOrUnchanged() {
        let emptyState = PasteService.FocusedTextState(
            characterCount: 0,
            value: "",
            selectedLocation: 0,
            selectedLength: 0
        )
        let updatedCount = PasteService.FocusedTextState(
            characterCount: 5,
            value: "",
            selectedLocation: 0,
            selectedLength: 0
        )
        let updatedValue = PasteService.FocusedTextState(
            characterCount: 0,
            value: "hello",
            selectedLocation: 0,
            selectedLength: 0
        )
        let updatedSelection = PasteService.FocusedTextState(
            characterCount: 0,
            value: "",
            selectedLocation: 5,
            selectedLength: 0
        )

        XCTAssertFalse(PasteService.didAccessibilityInsertMutate(text: "hello", before: nil, after: updatedValue))
        XCTAssertFalse(PasteService.didAccessibilityInsertMutate(text: "hello", before: emptyState, after: nil))
        XCTAssertFalse(PasteService.didAccessibilityInsertMutate(text: "hello", before: nil, after: nil))
        XCTAssertFalse(PasteService.didAccessibilityInsertMutate(text: "hello", before: emptyState, after: emptyState))
        XCTAssertTrue(PasteService.didAccessibilityInsertMutate(text: "hello", before: emptyState, after: updatedCount))
        XCTAssertTrue(PasteService.didAccessibilityInsertMutate(text: "hello", before: emptyState, after: updatedValue))
        XCTAssertTrue(PasteService.didAccessibilityInsertMutate(text: "hello", before: emptyState, after: updatedSelection))
        XCTAssertTrue(PasteService.didAccessibilityInsertMutate(text: "", before: nil, after: nil))
    }
}
