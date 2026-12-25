import XCTest
@testable import VibeVoiceOSS

final class DeviceModelAdvisorTests: XCTestCase {
    func testEightGBMacCapsAt500MBAndFlagsLargeV3AndQwen() {
        let advisor = DeviceModelAdvisor(
            profile: DeviceHardwareProfile(chipName: "Apple M1", memoryGB: 8, isAppleSilicon: true, cpuCores: 8)
        )
        XCTAssertEqual(advisor.maxInteractiveModelMB, 500)
        XCTAssertEqual(advisor.recommendedWhisperModel, "small")
        XCTAssertTrue(advisor.allowedWhisperPresets.allSatisfy { $0.estimatedMB <= 500 })
        XCTAssertTrue(advisor.assess(engine: .whisperMLX, whisperModel: "large-v3").isOversized)
        XCTAssertTrue(advisor.assess(engine: .qwen3MLX, whisperModel: "").isOversized)
        XCTAssertFalse(advisor.assess(engine: .senseVoiceOnnx, whisperModel: "").isOversized)
    }

    func testSixteenGBAppleSiliconCapsAt1000MBAndRecommendsTurbo632() {
        let advisor = DeviceModelAdvisor(
            profile: DeviceHardwareProfile(chipName: "Apple M3", memoryGB: 16, isAppleSilicon: true, cpuCores: 10)
        )
        XCTAssertEqual(advisor.maxInteractiveModelMB, 1_000)
        XCTAssertEqual(advisor.recommendedWhisperModel, "large-v3-v20240930_turbo_632MB")
        XCTAssertFalse(advisor.assess(engine: .whisperMLX, whisperModel: "large-v3_turbo_954MB").isOversized)
        XCTAssertTrue(advisor.assess(engine: .whisperMLX, whisperModel: "large-v3").isOversized)
    }

    func testFortyEightGBM4ProCapsNonTurboLargeV3() {
        let advisor = DeviceModelAdvisor(
            profile: DeviceHardwareProfile(chipName: "Apple M4 Pro", memoryGB: 48, isAppleSilicon: true, cpuCores: 12)
        )
        XCTAssertEqual(advisor.maxInteractiveModelMB, 1_600)
        XCTAssertFalse(advisor.assess(engine: .whisperMLX, whisperModel: "large-v3_turbo").isOversized)
        XCTAssertTrue(advisor.assess(engine: .whisperMLX, whisperModel: "large-v3").isOversized)
    }

    func testFilteredWhisperPromptPreventsChineseCrossScriptBias() {
        let raw = "Skills\nCodex, 灵翰语音\nTensorFlow"
        XCTAssertEqual(
            NativeASRClient.filteredWhisperPrompt(raw, language: "zh", modelName: "large-v3-v20240930_turbo_632MB", isLivePartial: false),
            "灵翰语音"
        )
        XCTAssertEqual(
            NativeASRClient.filteredWhisperPrompt(raw, language: "zh", modelName: "large-v3-v20240930_turbo_632MB", isLivePartial: true),
            ""
        )
        XCTAssertEqual(
            NativeASRClient.filteredWhisperPrompt(raw, language: "zh", modelName: "base", isLivePartial: false),
            ""
        )
        XCTAssertEqual(
            NativeASRClient.filteredWhisperPrompt(raw, language: "zh", modelName: "tiny", isLivePartial: false),
            ""
        )
        XCTAssertEqual(
            NativeASRClient.filteredWhisperPrompt(raw, language: "en", modelName: "large-v3_turbo_954MB", isLivePartial: false),
            "Skills, Codex, 灵翰语音, TensorFlow"
        )
    }

    func testHUDBadgeLabels() {
        let sense = TranscriptionConfiguration(
            backend: .integrated,
            integratedEngine: .senseVoiceOnnx,
            integratedModelPath: "",
            qwenModelRepo: "",
            whisperKitModel: "",
            endpoint: "",
            model: "",
            language: "zh",
            prompt: "",
            apiKey: "",
            hfEndpoint: ""
        )
        XCTAssertEqual(DeviceModelAdvisor.hudBadge(for: sense), "SenseVoice 230M")

        let qwen = TranscriptionConfiguration(
            backend: .integrated,
            integratedEngine: .qwen3MLX,
            integratedModelPath: "",
            qwenModelRepo: "mlx-community/Qwen3-ASR-0.6B-6bit",
            whisperKitModel: "",
            endpoint: "",
            model: "",
            language: "zh",
            prompt: "",
            apiKey: "",
            hfEndpoint: ""
        )
        XCTAssertEqual(DeviceModelAdvisor.hudBadge(for: qwen), "Qwen3-ASR 0.6B")

        let turbo = TranscriptionConfiguration(
            backend: .integrated,
            integratedEngine: .whisperMLX,
            integratedModelPath: "",
            qwenModelRepo: "",
            whisperKitModel: "large-v3-v20240930_turbo_632MB",
            endpoint: "",
            model: "",
            language: "zh",
            prompt: "",
            apiKey: "",
            hfEndpoint: ""
        )
        XCTAssertEqual(DeviceModelAdvisor.hudBadge(for: turbo), "Whisper turbo-632M")

        let large = TranscriptionConfiguration(
            backend: .integrated,
            integratedEngine: .whisperMLX,
            integratedModelPath: "",
            qwenModelRepo: "",
            whisperKitModel: "large-v3",
            endpoint: "",
            model: "",
            language: "zh",
            prompt: "",
            apiKey: "",
            hfEndpoint: ""
        )
        XCTAssertEqual(DeviceModelAdvisor.hudBadge(for: large), "Whisper large-v3")

        let api = TranscriptionConfiguration(
            backend: .api,
            integratedEngine: .senseVoiceOnnx,
            integratedModelPath: "",
            qwenModelRepo: "",
            whisperKitModel: "",
            endpoint: "",
            model: "whisper-large-v3-turbo",
            language: "zh",
            prompt: "",
            apiKey: "",
            hfEndpoint: ""
        )
        XCTAssertEqual(DeviceModelAdvisor.hudBadge(for: api), "whisper-large-v3-turbo")
    }

    func testFilteredQwenPromptDropsLivePartialAndCodeNoise() {
        let raw = """
        Skills, testMigratesTheLegacyDefaultsValueAndRemovesTheClearTextCopy, \
        KeychainStoreTests, fallbackPreservesRimeOrderUntilTheUserAcceptsSomethingElse, \
        Core ML, 灵翰语音
        """
        XCTAssertEqual(
            NativeASRClient.filteredQwenPrompt(raw, language: "yue", isLivePartial: true),
            ""
        )
        XCTAssertEqual(
            NativeASRClient.filteredQwenPrompt(raw, language: "yue", isLivePartial: false),
            "Skills, Core ML, 灵翰语音"
        )
    }

    func testScrubPromptEchoStripsLeakedIdentifiersAndPreservesRealSpeech() {
        let leakedPrompt = [
            "testSecretsLeftInTheStandardDefaultsAreMigratedForwardAndScrubbed",
            "testMigratesTheLegacyDefaultsValueAndRemovesTheClearTextCopy",
            "testOriginalCanBeAddedOrRemovedIndependentlyFromTranslations",
            "testAnAlreadyStoredKeyWinsAndStillClearsAStaleClearTextCopy",
            "testLegacyBilingualPreferenceMigratesToOneTranslationTarget",
        ].joined(separator: ", ")

        let echoedOutput = """
        rwardAndScrubbed, testMigratesTheLegacyDefaultsValueAndRemovesTheClearTextCopy, \
        testOriginalCanBeAddedOrRemovedIndependentlyFromTranslations, \
        testAnAlreadyStoredKeyWinsAndStillClearsAStaleClearTextCopy, \
        testLegacyBilingualPreferenceMigrates 當前使用的是。
        """
        XCTAssertEqual(
            NativeASRClient.scrubPromptEcho(echoedOutput, prompt: leakedPrompt),
            "當前使用的是。"
        )

        let shortPrompt = "Core ML, 灵翰语音, 魔法棒"
        XCTAssertEqual(
            NativeASRClient.scrubPromptEcho("Core ML, 灵翰语音", prompt: shortPrompt),
            ""
        )
        XCTAssertEqual(
            NativeASRClient.scrubPromptEcho("我今天测试了Core ML和灵翰语音的效果", prompt: shortPrompt),
            "我今天测试了Core ML和灵翰语音的效果"
        )
    }
}
