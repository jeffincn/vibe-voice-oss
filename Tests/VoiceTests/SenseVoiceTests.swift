import XCTest
@testable import VibeVoiceOSS

final class SenseVoiceTests: XCTestCase {
    func testWAVEncoderDecodePCM16MonoRoundTrip() {
        let original: [Float] = (0..<1_600).map { i in
            sin(Float(i) * 0.1) * 0.5
        }
        let wav = WAVEncoder.encode(samples: original, inputSampleRate: 16_000)
        guard let decoded = WAVEncoder.decodePCM16Mono(wav: wav, targetSampleRate: 16_000) else {
            return XCTFail("Expected WAV decode to succeed")
        }
        XCTAssertEqual(decoded.sampleRate, 16_000)
        XCTAssertEqual(decoded.samples.count, original.count)
        for index in stride(from: 0, to: original.count, by: 64) {
            XCTAssertEqual(decoded.samples[index], original[index], accuracy: 0.001)
        }
    }

    func testManifestPrefersChinaMirrorsAndKeepsPinnedSHA256() {
        let specs = SenseVoiceModelManifest.fileSpecs()
        XCTAssertEqual(specs.map(\.filename), ["tokens.txt", "model.int8.onnx"])

        let modelSpec = specs[1]
        XCTAssertEqual(modelSpec.expectedSize, 239_233_841)
        XCTAssertEqual(modelSpec.expectedSHA256, "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51")
        XCTAssertEqual(modelSpec.sources.map(\.name), ["ModelScope", "HF-Mirror", "Hugging Face"])

        let customSpecs = SenseVoiceModelManifest.fileSpecs(hfEndpoint: "https://mirror.corp.example/")
        XCTAssertEqual(customSpecs[1].sources.first?.name, "自定义镜像")
        XCTAssertEqual(customSpecs[1].sources.map(\.name), ["自定义镜像", "ModelScope", "HF-Mirror", "Hugging Face"])

        let archive = SenseVoiceModelManifest.archiveFallbackSpec()
        XCTAssertEqual(archive.sources.first?.name, "GitHub Release")
        XCTAssertEqual(archive.expectedSize, 163_002_883)
    }

    func testSenseVoiceLanguageNormalization() {
        XCTAssertEqual(SenseVoiceModelManifest.normalizedLanguage("auto"), "auto")
        XCTAssertEqual(SenseVoiceModelManifest.normalizedLanguage("zh-Hans"), "zh")
        XCTAssertEqual(SenseVoiceModelManifest.normalizedLanguage("中文"), "zh")
        XCTAssertEqual(SenseVoiceModelManifest.normalizedLanguage("English"), "en")
        XCTAssertEqual(SenseVoiceModelManifest.normalizedLanguage("日本語"), "ja")
        XCTAssertEqual(SenseVoiceModelManifest.normalizedLanguage("yue"), "yue")
        XCTAssertEqual(SenseVoiceModelManifest.normalizedLanguage("ko"), "ko")
    }

    func testUnloadInactiveModelsRunsCleanly() async {
        await NativeASRClient.shared.unloadInactiveModels(keeping: .senseVoiceOnnx)
        await NativeASRClient.shared.unloadInactiveModels(keeping: .qwen3MLX)
        await NativeASRClient.shared.unloadInactiveModels(keeping: .whisperMLX)
        await NativeASRClient.shared.unloadInactiveModels(keeping: nil)
    }
}
