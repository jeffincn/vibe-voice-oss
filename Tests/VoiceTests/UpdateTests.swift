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
}
