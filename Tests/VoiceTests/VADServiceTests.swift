import Foundation
import XCTest
@testable import VibeVoiceOSS

final class VADServiceTests: XCTestCase {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VADServiceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testAvailableBackendDetectsBundledCoreMLAndFallsBackToEnergy() throws {
        let fm = FileManager.default
        let userDir = try makeTempDirectory()
        let bundledDir = try makeTempDirectory()
        defer {
            try? fm.removeItem(at: userDir)
            try? fm.removeItem(at: bundledDir)
        }

        XCTAssertEqual(
            VADService.availableBackend(in: userDir, bundledDirectory: bundledDir),
            .energy
        )

        let bundledPackage = bundledDir.appendingPathComponent("silero_vad.mlpackage", isDirectory: true)
        try fm.createDirectory(at: bundledPackage, withIntermediateDirectories: true)
        XCTAssertEqual(
            VADService.availableBackend(in: userDir, bundledDirectory: bundledDir),
            .sileroCoreML
        )

        try fm.removeItem(at: bundledPackage)
        let bundledCompiled = bundledDir.appendingPathComponent("silero_vad.mlmodelc", isDirectory: true)
        try fm.createDirectory(at: bundledCompiled, withIntermediateDirectories: true)
        XCTAssertEqual(
            VADService.availableBackend(in: userDir, bundledDirectory: bundledDir),
            .sileroCoreML
        )

        try fm.removeItem(at: bundledCompiled)
        let userCompiled = userDir.appendingPathComponent("silero_vad.mlmodelc", isDirectory: true)
        try fm.createDirectory(at: userCompiled, withIntermediateDirectories: true)
        XCTAssertEqual(
            VADService.availableBackend(in: userDir, bundledDirectory: bundledDir),
            .sileroCoreML
        )
    }

    func testBundledSileroVADModelLoadsAndRunsCoreMLInference() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // VoiceTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let resourcesSileroDir = repoRoot
            .appendingPathComponent("Resources/Voice/SileroVAD", isDirectory: true)
        let packageURL = resourcesSileroDir.appendingPathComponent("silero_vad.mlpackage", isDirectory: true)
        guard FileManager.default.fileExists(atPath: packageURL.path) else {
            throw XCTSkip("Bundled silero_vad.mlpackage missing at \(packageURL.path)")
        }

        let emptyUserDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: emptyUserDir) }

        let service = VADService(modelDirectory: emptyUserDir, bundledModelDirectory: resourcesSileroDir)
        try service.load()
        XCTAssertTrue(service.usesCoreML)
        // Reloading an already-loaded CoreML model should reuse it without error.
        try service.load()
        XCTAssertTrue(service.usesCoreML)

        let silence = [Float](repeating: 0, count: 512)
        let result = service.push(silence)
        XCTAssertNotNil(result)
        if let probability = result?.speechProbability {
            XCTAssertGreaterThanOrEqual(probability, 0)
            XCTAssertLessThanOrEqual(probability, 1)
            XCTAssertLessThan(probability, 0.35, "Silence should produce low speech probability")
        }
    }

    func testBundledSileroVADRejectsBroadbandHissWithoutEnergyOverride() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // VoiceTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let resourcesSileroDir = repoRoot
            .appendingPathComponent("Resources/Voice/SileroVAD", isDirectory: true)
        let packageURL = resourcesSileroDir.appendingPathComponent("silero_vad.mlpackage", isDirectory: true)
        guard FileManager.default.fileExists(atPath: packageURL.path) else {
            throw XCTSkip("Bundled silero_vad.mlpackage missing at \(packageURL.path)")
        }

        let emptyUserDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: emptyUserDir) }

        let service = VADService(modelDirectory: emptyUserDir, bundledModelDirectory: resourcesSileroDir)
        try service.load()
        XCTAssertTrue(service.usesCoreML)

        // Deterministic broadband hiss loud enough to trip the old energy * 0.85 override (~0.60+).
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        let hiss: [Float] = (0..<512).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let unit = Float(Int32(truncatingIfNeeded: state >> 33)) / Float(Int32.max)
            return unit * 0.12
        }
        var lastProbability: Float?
        for _ in 0..<4 {
            lastProbability = service.push(hiss)?.speechProbability
        }
        let probability = try XCTUnwrap(lastProbability)
        XCTAssertLessThan(probability, 0.35, "Silero should reject broadband hiss instead of energy * 0.85 override")
    }
}
