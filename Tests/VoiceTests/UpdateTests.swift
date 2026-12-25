import Foundation
import XCTest
@testable import VibeVoiceOSS

final class UpdateTests: XCTestCase {
    private func release(tag: String, preview: Bool = false) -> LinghanRelease {
        LinghanRelease(tag_name: tag, draft: false, prerelease: preview, assets: [
            .init(name: "Linghan-\(tag).zip", digest: "sha256:" + String(repeating: "a", count: 64), size: 7),
        ])
    }

    func testOnlyOffersNewStableVersionsAndAnchorsAssetURL() throws {
        let latest = release(tag: "v0.10.0")
        let update = try XCTUnwrap(latest.update(from: "0.9.5"))
        XCTAssertEqual(update.url.absoluteString,
                       "https://github.com/jeffincn/vibe-voice-oss/releases/download/v0.10.0/Linghan-v0.10.0.zip")
        XCTAssertNil(try latest.update(from: "0.10.0"))
        XCTAssertNil(try latest.update(from: "1.0.0"))
        XCTAssertNil(try release(tag: "v1.0.0", preview: true).update(from: "0.9.0"))
        XCTAssertThrowsError(try release(tag: "v1.0.1/other").update(from: "0.9.0"))
        XCTAssertThrowsError(try LinghanRelease(tag_name: "v1.0.0", draft: false, prerelease: false,
                                                assets: []).update(from: "0.9.0"))
    }

    func testRejectsCorruptDownloadEvenWithExpectedSize() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("damaged".utf8).write(to: file)
        let update = try XCTUnwrap(release(tag: "v1.0.0").update(from: "0.9.0"))
        XCTAssertThrowsError(try update.verify(file)) { error in
            XCTAssertEqual(error as? UpdateFailure, .checksum)
        }
        try Data("short".utf8).write(to: file)
        XCTAssertThrowsError(try update.verify(file)) { error in
            XCTAssertEqual(error as? UpdateFailure, .incomplete)
        }
    }

    @MainActor
    func testFailedLaunchRestoresAppAndInputSource() async throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: directory) }
        let pairs = try ["voice", "pinyin"].map { name in
            let swap = BundleSwap(installed: directory.appendingPathComponent(name),
                                  staged: directory.appendingPathComponent("\(name)-new"))
            try fm.createDirectory(at: swap.installed, withIntermediateDirectories: true)
            try fm.createDirectory(at: swap.staged, withIntermediateDirectories: true)
            try Data().write(to: swap.staged.appendingPathComponent("new"))
            return swap
        }
        func replaced(_ swap: BundleSwap) -> Bool {
            fm.fileExists(atPath: swap.installed.appendingPathComponent("new").path)
        }
        do {
            try await BundleSwap.install(pairs) {
                XCTAssertTrue(pairs.allSatisfy(replaced))
                throw UpdateFailure.location
            }
            XCTFail("Should propagate a failed launch")
        } catch UpdateFailure.location {}
        XCTAssertFalse(pairs.contains(where: replaced))
        try fm.removeItem(at: pairs[1].staged)
        do {
            try await BundleSwap.install(pairs) { XCTFail("Partial installation cannot launch") }
            XCTFail("Should propagate a failed swap")
        } catch UpdateFailure.location {}
        XCTAssertFalse(pairs.contains(where: replaced))
    }

    @MainActor
    func testPermissionDeniedFallsBackToElevationAndSupportsCancel() async throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lockedParent = directory.appendingPathComponent("Input Methods/VibeVoiceInputMethod.app")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedParent.path)
            try? fm.removeItem(at: directory)
        }

        let appSwap = BundleSwap(installed: directory.appendingPathComponent("Linghan.app"),
                                 staged: directory.appendingPathComponent("Linghan-new.app"))
        let imkSwap = BundleSwap(installed: lockedParent.appendingPathComponent("Contents"),
                                 staged: directory.appendingPathComponent("Input.app/Contents"))
        for dir in [appSwap.installed, appSwap.staged, imkSwap.installed, imkSwap.staged] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("old-app".utf8).write(to: appSwap.installed.appendingPathComponent("marker"))
        try Data("new-app".utf8).write(to: appSwap.staged.appendingPathComponent("marker"))
        try Data("old-imk".utf8).write(to: imkSwap.installed.appendingPathComponent("marker"))
        try Data("new-imk".utf8).write(to: imkSwap.staged.appendingPathComponent("marker"))

        // Simulate a root-owned 0755 VibeVoiceInputMethod.app whose Contents cannot be swapped unprivileged.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedParent.path)

        final class Recorder: @unchecked Sendable {
            var calls: [Bool] = []
        }
        let recorder = Recorder()
        do {
            try await BundleSwap.install([appSwap, imkSwap], elevate: { swaps, rollback in
                recorder.calls.append(rollback)
                // Pair 0 must have been rolled back before elevation runs.
                let appMarker = try String(contentsOf: swaps[0].installed.appendingPathComponent("marker"), encoding: .utf8)
                XCTAssertEqual(appMarker, "old-app")
                throw UpdateFailure.cancelled
            }) {
                XCTFail("Cancelled elevation must not launch")
            }
            XCTFail("Expected cancellation")
        } catch UpdateFailure.cancelled {}
        XCTAssertEqual(recorder.calls, [false])
        XCTAssertEqual(try String(contentsOf: appSwap.installed.appendingPathComponent("marker"), encoding: .utf8), "old-app")

        // Now verify successful elevated swap + rollback on failed launch using the real generated zsh script.
        let runGeneratedScript: BundleSwap.PrivilegedExecutor = { swaps, rollback in
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedParent.path)
            let script = try BundleSwap.buildPrivilegedSwapScript(
                swaps, rollback: rollback, userOwner: "\(getuid()):\(getgid())"
            )
            let scriptURL = directory.appendingPathComponent("swap-\(rollback).zsh")
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
            proc.arguments = [scriptURL.path]
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0)
        }

        do {
            try await BundleSwap.install([appSwap, imkSwap], elevate: runGeneratedScript) {
                XCTAssertEqual(try String(contentsOf: appSwap.installed.appendingPathComponent("marker"), encoding: .utf8), "new-app")
                XCTAssertEqual(try String(contentsOf: imkSwap.installed.appendingPathComponent("marker"), encoding: .utf8), "new-imk")
                throw UpdateFailure.location
            }
            XCTFail("Expected launch error")
        } catch UpdateFailure.location {}

        // After launch failure, both bundles must be restored to their previous contents.
        XCTAssertEqual(try String(contentsOf: appSwap.installed.appendingPathComponent("marker"), encoding: .utf8), "old-app")
        XCTAssertEqual(try String(contentsOf: imkSwap.installed.appendingPathComponent("marker"), encoding: .utf8), "old-imk")

        // Also verify mid-script partial failure rolls back pair 0 automatically.
        try fm.removeItem(at: imkSwap.staged)
        let partialScript = try BundleSwap.buildPrivilegedSwapScript(
            [appSwap, imkSwap], rollback: false, userOwner: "\(getuid()):\(getgid())"
        )
        let partialScriptURL = directory.appendingPathComponent("swap-partial.zsh")
        try partialScript.write(to: partialScriptURL, atomically: true, encoding: .utf8)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = [partialScriptURL.path]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 1)
        XCTAssertEqual(try String(contentsOf: appSwap.installed.appendingPathComponent("marker"), encoding: .utf8), "old-app")
    }
}
