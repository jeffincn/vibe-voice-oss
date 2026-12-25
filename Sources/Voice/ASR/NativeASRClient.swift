import Foundation
import ArgmaxOSS
import Carbon
import VibeVoicePinyin
import VibeVoiceShared
import MLXASR
import WhisperKit

struct NativeASRPreparationResult: Sendable {
    let message: String
    let modelPath: String?
}

struct NativeASRDownloadGuidance: Sendable {
    let title: String
    let detail: String
    let manualCommand: String
}

struct NativeASRSampleResult: Sendable {
    let text: String
    let language: String?
    let audioDuration: Double
}

actor NativeASRClient {
    static let shared = NativeASRClient()

    private var senseVoiceRecognizer: SenseVoiceRecognizer?
    private var senseVoiceCacheKey = ""
    private var qwenModel: Qwen3ASRSTT?
    private var qwenModelPath = ""
    private var whisperKit: WhisperKit?
    private var whisperModel = ""
    /// Separate WhisperKit instance for streaming to avoid reloading the primary model.
    private var streamingWhisperKit: WhisperKit?
    private var streamingWhisperModel = ""
    /// Single-flight preparation state: repeated clicks join the in-flight download of the
    /// same model instead of spawning a second writer into the same cache folder.
    private var preparationTask: Task<NativeASRPreparationResult, Error>?
    private var preparationKey = ""
    private var preparationID = UUID()
    /// FIFO inference turnstile preventing actor reentrancy from overlapping MLX/CoreML decodes.
    private var isTranscribing = false
    private var transcribeWaiters: [CheckedContinuation<Void, Never>] = []

    private func withExclusiveInference<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        if isTranscribing {
            await withCheckedContinuation { continuation in
                transcribeWaiters.append(continuation)
            }
        } else {
            isTranscribing = true
        }
        defer {
            if let next = transcribeWaiters.first {
                transcribeWaiters.removeFirst()
                // Keep isTranscribing = true across handoff so no third caller barges in.
                next.resume()
            } else {
                isTranscribing = false
            }
        }
        try Task.checkCancellation()
        return try await operation()
    }

    func unloadInactiveModels(keeping activeEngine: IntegratedASREngine?) {
        if activeEngine != .senseVoiceOnnx {
            senseVoiceRecognizer = nil
            senseVoiceCacheKey = ""
        }
        if activeEngine != .qwen3MLX {
            qwenModel = nil
            qwenModelPath = ""
        }
        if activeEngine != .whisperMLX {
            whisperKit = nil
            whisperModel = ""
            streamingWhisperKit = nil
            streamingWhisperModel = ""
        }
    }

    func hasLocalWhisperKitModel(_ modelName: String) -> Bool {
        let normalized = AppSettings.normalizeWhisperKitModel(modelName)
        guard !normalized.isEmpty else { return false }
        return hasRequiredWhisperKitFiles(in: localWhisperKitFolder(modelName: normalized))
    }

    // Keep personal terms out of TranscriptionConfiguration: it is also
    // serialized by API clients and can be reused for connection tests.
    private func recognitionPrompt(_ configuration: TranscriptionConfiguration) -> String {
        let base = configuration.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard configuration.backend == .integrated, !IsSecureEventInputEnabled() else { return base }
        return SharedCorrectionLexicon.mergingASRPrompt(
            base, terms: PersonalVocabulary.shared.recognitionHints()
        )
    }

    func transcribe(wav: Data, configuration: TranscriptionConfiguration) async throws -> String {
        try await withExclusiveInference {
            let audioURL = try writeJobWAV(wav)
            defer { try? FileManager.default.removeItem(at: audioURL.deletingLastPathComponent()) }

            switch configuration.integratedEngine {
            case .senseVoiceOnnx:
                guard let decoded = WAVEncoder.decodePCM16Mono(wav: wav, targetSampleRate: 16_000) else {
                    throw TranscriptionError.localRuntime("无法解码录音 WAV 数据。")
                }
                let recognizer = try await loadSenseVoice(configuration: configuration, waitForPreparation: true)
                return try recognizer.transcribe(samples: decoded.samples, sampleRate: decoded.sampleRate)
            case .qwen3MLX:
                return try await transcribeWithQwen(audioURL: audioURL, configuration: configuration)
            case .whisperMLX:
                return try await transcribeWithWhisperKit(audioURL: audioURL, configuration: configuration)
            }
        }
    }

    /// Transcribe in-memory 16 kHz mono Float samples with SenseVoiceSmall, Qwen3-ASR, or WhisperKit (no temp WAV).
    /// `priorContext` is previous transcript in the same session (helps continuity across VAD cuts).
    func transcribe(
        samples: [Float],
        configuration: TranscriptionConfiguration,
        priorContext: String? = nil,
        isLivePartial: Bool = false
    ) async throws -> NativeASRSampleResult {
        try await withExclusiveInference {
            if configuration.integratedEngine == .senseVoiceOnnx {
                let recognizer = try await loadSenseVoice(configuration: configuration, waitForPreparation: true)
                let text = try recognizer.transcribe(samples: samples, sampleRate: 16_000)
                return NativeASRSampleResult(
                    text: text,
                    language: SenseVoiceModelManifest.normalizedLanguage(configuration.language),
                    audioDuration: Double(samples.count) / 16_000.0
                )
            }
            if configuration.integratedEngine == .whisperMLX {
                let text = try await transcribeWithWhisperKit(
                    audioArray: samples,
                    configuration: configuration,
                    isLivePartial: isLivePartial
                )
                return NativeASRSampleResult(
                    text: text,
                    language: Self.whisperLanguage(configuration.language),
                    audioDuration: Double(samples.count) / 16_000.0
                )
            }
            guard configuration.integratedEngine == .qwen3MLX else {
                throw TranscriptionError.localRuntime("样本转写仅支持 SenseVoiceSmall、Qwen3-ASR 或 WhisperKit。")
            }
            let stt = try await loadQwen(configuration: configuration)
            let prompt = Self.filteredQwenPrompt(
                recognitionPrompt(configuration),
                language: configuration.language,
                isLivePartial: isLivePartial
            )
            let prior = isLivePartial
                ? ""
                : (priorContext?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            let context: String?
            if prompt.isEmpty, prior.isEmpty {
                context = nil
            } else if prior.isEmpty {
                context = prompt
            } else if prompt.isEmpty {
                // Keep recent spoken dialogue concise so the 0.6B decoder stays grounded.
                context = String(prior.suffix(200))
            } else {
                context = prompt + "\n" + String(prior.suffix(200))
            }
            let result = try await stt.transcribe(
                audio: samples,
                language: qwenLanguage(configuration.language),
                context: context
            )
            let text = Self.scrubPromptEcho(result.text, prompt: prompt)
            guard !text.isEmpty else { throw TranscriptionError.emptyText }
            return NativeASRSampleResult(
                text: text,
                language: result.language,
                audioDuration: result.audioDuration
            )
        }
    }

    @discardableResult
    func checkRuntime(configuration: TranscriptionConfiguration) async throws -> String? {
        switch configuration.integratedEngine {
        case .senseVoiceOnnx:
            let directory = resolveSenseVoiceModelDirectory(configuration)
            guard SenseVoiceModelManifest.hasExpectedFileSizes(in: directory) else {
                throw TranscriptionError.localRuntime("尚未下载 SenseVoiceSmall int8 模型（约 230 MB），将自动通过国内镜像下载。")
            }
            _ = try await loadSenseVoice(configuration: configuration, waitForPreparation: true)
            return directory.path
        case .qwen3MLX:
            let directory = try resolveQwenModelDirectory(configuration)
            let resolvedConfig = configuration.withIntegratedModelPath(directory.path)
            _ = try await loadQwen(configuration: resolvedConfig, waitForPreparation: true)
            return directory.path
        case .whisperMLX:
            let modelName = effectiveModel(configuration)
            guard !modelName.isEmpty else {
                throw TranscriptionError.localRuntime("请填写 WhisperKit 模型名，例如 tiny 或 large-v3-v20240930_626MB。")
            }
            let folder = localWhisperKitFolder(modelName: modelName)
            guard hasRequiredWhisperKitFiles(in: folder) else {
                throw TranscriptionError.localRuntime("WhisperKit 模型尚未下载完整：\(modelName)。请点击「准备模型」下载或修复缓存。")
            }
            _ = try await loadWhisperKit(configuration: configuration, waitForPreparation: true)
            return folder.path
        }
    }

    nonisolated static func effectiveQwenRepoID(_ configuration: TranscriptionConfiguration) -> String {
        configuration.qwenModelRepo.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? AppSettings.defaultQwenModelRepo
    }

    /// Returns deduplicated candidate directories for a Qwen3-ASR MLX model in priority order:
    /// 1. Explicitly configured path (if non-empty)
    /// 2. Managed Hugging Face snapshot folder (`~/Documents/huggingface/models/<repoID>`)
    /// 3. Legacy/manual folder (`~/Documents/VibeVoiceOSS/Models/<repoLastComponent>`)
    nonisolated static func candidateQwenModelDirectories(
        repoID: String,
        configuredPath: String,
        documentsDirectory: URL? = nil
    ) -> [URL] {
        let documents = documentsDirectory
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
        let effectiveRepo = repoID.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? AppSettings.defaultQwenModelRepo
        let modelName = effectiveRepo.components(separatedBy: "/").last ?? "Qwen3-ASR"

        var rawCandidates: [URL] = []
        let trimmedPath = configuredPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPath.isEmpty {
            let expanded = (trimmedPath as NSString).expandingTildeInPath
            rawCandidates.append(URL(fileURLWithPath: expanded, isDirectory: true))
        }
        rawCandidates.append(
            documents.appendingPathComponent("huggingface/models/\(effectiveRepo)", isDirectory: true)
        )
        rawCandidates.append(
            documents.appendingPathComponent("VibeVoiceOSS/Models/\(modelName)", isDirectory: true)
        )

        var seen = Set<String>()
        var result: [URL] = []
        for candidate in rawCandidates {
            let standardized = candidate.standardizedFileURL.path
            if seen.insert(standardized).inserted {
                result.append(candidate.standardizedFileURL)
            }
        }
        return result
    }

    nonisolated static func downloadGuidance(configuration: TranscriptionConfiguration) -> NativeASRDownloadGuidance {
        switch configuration.integratedEngine {
        case .senseVoiceOnnx:
            let dir = SenseVoiceModelManifest.defaultModelDirectory()
            return NativeASRDownloadGuidance(
                title: "SenseVoiceSmall int8 模型准备",
                detail: "内置下载器优先走 ModelScope / HF-Mirror 国内源，失败时自动回退 Hugging Face / GitHub Release，支持断点续传与 SHA-256 校验。",
                manualCommand: "mkdir -p \"\(dir.path)\" && curl -L -C - \"https://www.modelscope.cn/models/\(SenseVoiceModelManifest.modelScopeRepo)/resolve/master/\(SenseVoiceModelManifest.modelFilename)\" -o \"\(dir.path)/\(SenseVoiceModelManifest.modelFilename)\""
            )
        case .qwen3MLX:
            let repoID = effectiveQwenRepoID(configuration)
            let modelName = repoID.components(separatedBy: "/").last ?? "Qwen3-ASR"
            let target = "~/Documents/VibeVoiceOSS/Models/\(modelName)"
            return NativeASRDownloadGuidance(
                title: "Qwen3-ASR 模型准备",
                detail: "会自动从 Hugging Face 下载 \(repoID) 并生成分词器配置。公开模型通常无需登录；如果遇到 401/403 或 gated repo，请先在终端执行 `hf auth login`。",
                manualCommand: "hf download \(repoID) --local-dir \(target)"
            )
        case .whisperMLX:
            let modelName = AppSettings.normalizeWhisperKitModel(configuration.whisperKitModel).nilIfEmpty
                ?? configuration.integratedEngine.defaultModel
            let variant = whisperKitVariant(modelName)
            return NativeASRDownloadGuidance(
                title: "WhisperKit 模型准备",
                detail: "会自动从 Hugging Face 下载 argmaxinc/whisperkit-coreml 的 \(variant) 文件。公开模型通常无需登录；如果遇到授权错误，请先执行 `hf auth login`。",
                manualCommand: "hf download argmaxinc/whisperkit-coreml --include \"\(variant)/*\" --local-dir ~/Documents/huggingface/models/argmaxinc/whisperkit-coreml"
            )
        }
    }

    func prepareRuntime(
        configuration: TranscriptionConfiguration,
        onProgress: (@Sendable (String) -> Void)? = nil,
        onProgressFraction: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws -> NativeASRPreparationResult {
        let key = Self.preparationTaskKey(configuration)
        if let existing = preparationTask {
            if preparationKey == key {
                // Same model already downloading — join instead of racing it.
                return try await existing.value
            }
            // Different model requested — stop the stale download before starting.
            existing.cancel()
            _ = try? await existing.value
            try Task.checkCancellation()
        }

        let report: (@Sendable (String, Double?) -> Void) = { message, fraction in
            onProgress?(message)
            onProgressFraction?(message, fraction)
        }

        let id = UUID()
        let task = Task {
            try await self.performPreparation(configuration: configuration, onProgress: report)
        }
        preparationTask = task
        preparationKey = key
        preparationID = id

        do {
            let result = try await task.value
            clearPreparation(id: id)
            return result
        } catch {
            clearPreparation(id: id)
            throw error
        }
    }

    /// Cancels the in-flight model preparation, if any.
    func cancelPreparation() {
        preparationTask?.cancel()
    }

    var isPreparing: Bool {
        preparationTask != nil
    }

    private func clearPreparation(id: UUID) {
        guard preparationID == id else { return }
        preparationTask = nil
        preparationKey = ""
    }

    nonisolated private static func preparationTaskKey(_ configuration: TranscriptionConfiguration) -> String {
        switch configuration.integratedEngine {
        case .senseVoiceOnnx:
            "sensevoice|\(configuration.normalizedHFEndpoint ?? "")"
        case .qwen3MLX:
            "qwen|\(configuration.qwenModelRepo)|\(configuration.normalizedHFEndpoint ?? "")"
        case .whisperMLX:
            "whisper|\(configuration.whisperKitModel)|\(configuration.normalizedHFEndpoint ?? "")"
        }
    }

    /// Retries transient download failures. Anything a retry cannot fix — credentials, a
    /// missing repository, a full disk — is surfaced immediately with what to do about it.
    private func withDownloadRetries<T: Sendable>(
        attempts: Int = 3,
        onProgress: (@Sendable (String) -> Void)?,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        var lastError: Error?
        for attempt in 1...attempts {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                let failure = ModelDownloadFailure.classify(error)
                switch failure {
                case .cancelled:
                    throw CancellationError()
                case .permanent:
                    let advice = failure.advice.map { " \($0)" } ?? ""
                    throw TranscriptionError.localRuntime("\(error.localizedDescription)\(advice)")
                case .transient:
                    lastError = error
                    if attempt < attempts {
                        onProgress?("下载中断（第 \(attempt) 次）：\(error.localizedDescription)。正在自动重试…")
                        try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
                    }
                }
            }
        }
        throw lastError ?? TranscriptionError.localRuntime("模型下载失败，请检查网络后重试。")
    }

    private func performPreparation(
        configuration: TranscriptionConfiguration,
        onProgress: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws -> NativeASRPreparationResult {
        let textProgress: (@Sendable (String) -> Void)?
        if let onProgress {
            textProgress = { message in onProgress(message, nil) }
        } else {
            textProgress = nil
        }
        switch configuration.integratedEngine {
        case .senseVoiceOnnx:
            let directory = resolveSenseVoiceModelDirectory(configuration)
            onProgress?("正在检查本地 SenseVoiceSmall int8 模型…", nil)
            if SenseVoiceModelManifest.hasValidModelFiles(in: directory) {
                onProgress?("已找到本机 SenseVoiceSmall int8 模型，正在加载…", 1.0)
            } else {
                let downloader = ResumableModelDownloader()
                let fileSpecs = SenseVoiceModelManifest.fileSpecs(hfEndpoint: configuration.normalizedHFEndpoint)
                let totalAllBytes = fileSpecs.reduce(Int64(0)) { $0 + $1.expectedSize }
                do {
                    var completedBytes: Int64 = 0
                    for spec in fileSpecs {
                        try Task.checkCancellation()
                        let baseBytes = completedBytes
                        _ = try await downloader.downloadFile(
                            spec,
                            to: directory,
                            onStatus: { message in
                                onProgress?(message, nil)
                            },
                            onProgress: { snapshot in
                                let overall = totalAllBytes > 0
                                    ? Double(baseBytes + snapshot.bytesDownloaded) / Double(totalAllBytes)
                                    : snapshot.fractionCompleted
                                onProgress?(snapshot.formattedSummary, max(0, min(1, overall)))
                            }
                        )
                        completedBytes += spec.expectedSize
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    onProgress?("直连镜像失败，正在回退到 GitHub Release 压缩包下载…", nil)
                    try await downloader.downloadAndExtractTarBz2(
                        archiveSpec: SenseVoiceModelManifest.archiveFallbackSpec(),
                        requiredFiles: fileSpecs,
                        to: directory,
                        onStatus: { message in
                            onProgress?(message, nil)
                        },
                        onProgress: { snapshot in
                            onProgress?(snapshot.formattedSummary, snapshot.fractionCompleted)
                        }
                    )
                }
                onProgress?("正在加载 SenseVoiceSmall int8（CPU 轻量推理）…", 1.0)
            }
            let resolvedConfig = configuration.withIntegratedModelPath(directory.path)
            _ = try await loadSenseVoice(configuration: resolvedConfig, waitForPreparation: false)
            return NativeASRPreparationResult(
                message: "本地 ASR 已就绪：\(SenseVoiceModelManifest.displayName)",
                modelPath: directory.path
            )
        case .qwen3MLX:
            textProgress?("正在检查本地 Qwen3-ASR 模型…")
            let directory: URL
            let loadConfiguration: TranscriptionConfiguration
            if let existingDirectory = try? resolveQwenModelDirectory(configuration, onProgress: textProgress) {
                directory = existingDirectory
                loadConfiguration = configuration.withIntegratedModelPath(directory.path)
                textProgress?("已找到本机模型 \(directory.lastPathComponent)，正在加载并预热…")
            } else {
                let repoID = Self.effectiveQwenRepoID(configuration)
                removeTruncatedQwenWeightsIfNeeded(repoID: repoID)
                directory = try await downloadQwenModel(configuration: configuration, onProgress: textProgress)
                if !Qwen3TokenizerSynthesizer.isValidTokenizerJSON(
                    at: directory.appendingPathComponent("tokenizer.json")
                ) {
                    textProgress?("正在生成 Qwen3-ASR 分词器配置…")
                    try Qwen3TokenizerSynthesizer.ensureTokenizerJSON(in: directory)
                }
                try validateQwenModelDirectory(directory)
                loadConfiguration = configuration.withIntegratedModelPath(directory.path)
                textProgress?("正在加载并预热 \(directory.lastPathComponent)…")
            }
            _ = try await loadQwen(configuration: loadConfiguration, waitForPreparation: false)
            return NativeASRPreparationResult(
                message: "本地 ASR 已就绪：\(directory.lastPathComponent)",
                modelPath: directory.path
            )
        case .whisperMLX:
            let modelName = effectiveModel(configuration)
            removeCorruptWhisperKitCacheIfNeeded(modelName: modelName)
            let localFolder = localWhisperKitFolder(modelName: modelName)
            let folder: URL
            let hfEndpoint = configuration.normalizedHFEndpoint ?? Constants.defaultRemoteEndpoint
            if hasRequiredWhisperKitFiles(in: localFolder) {
                folder = localFolder
                textProgress?("已找到本机 WhisperKit \(modelName)，正在加载…")
            } else {
                let variant = Self.whisperKitVariant(modelName)
                folder = try await withDownloadRetries(onProgress: textProgress) {
                    try await WhisperKit.download(variant: variant, endpoint: hfEndpoint) { progress in
                        onProgress?(
                            Self.formatProgress(progress, prefix: "正在下载 WhisperKit \(modelName)"),
                            progress.totalUnitCount > 0 ? progress.fractionCompleted : nil
                        )
                    }
                }
                // A cancelled download can still return a folder with partial files.
                try Task.checkCancellation()
                guard hasRequiredWhisperKitFiles(in: folder) else {
                    throw TranscriptionError.localRuntime(
                        "WhisperKit \(modelName) 下载不完整，请重新点「准备模型」。"
                    )
                }
                textProgress?("WhisperKit \(modelName) 下载完成，正在加载…")
            }
            unloadInactiveModels(keeping: .whisperMLX)
            let kit = try await WhisperKit(WhisperKitConfig(modelFolder: folder.path, load: true, download: false))
            try Task.checkCancellation()
            whisperKit = kit
            whisperModel = modelName

            // Also pre-download the streaming model (base) for live captions.
            let streamingModel = StreamingTranscriptionSession.streamingModel
            if streamingModel != modelName {
                let streamFolder = localWhisperKitFolder(modelName: streamingModel)
                if !hasRequiredWhisperKitFiles(in: streamFolder) {
                    textProgress?("正在下载流式字幕模型 \(streamingModel)…")
                    let variant = Self.whisperKitVariant(streamingModel)
                    _ = try await withDownloadRetries(onProgress: textProgress) {
                        try await WhisperKit.download(variant: variant, endpoint: hfEndpoint) { progress in
                            onProgress?(
                                Self.formatProgress(progress, prefix: "下载流式模型 \(streamingModel)"),
                                progress.totalUnitCount > 0 ? progress.fractionCompleted : nil
                            )
                        }
                    }
                    try Task.checkCancellation()
                    textProgress?("流式字幕模型 \(streamingModel) 已准备。")
                }
            }

            return NativeASRPreparationResult(
                message: "WhisperKit 模型已准备：\(modelName)（流式字幕用 \(streamingModel)）",
                modelPath: folder.path
            )
        }
    }

    private func transcribeWithQwen(
        audioURL: URL,
        configuration: TranscriptionConfiguration
    ) async throws -> String {
        let stt = try await loadQwen(configuration: configuration)
        let prompt = Self.filteredQwenPrompt(
            recognitionPrompt(configuration),
            language: configuration.language,
            isLivePartial: false
        )
        let result = try await stt.transcribe(
            file: audioURL,
            language: qwenLanguage(configuration.language),
            context: prompt.nilIfEmpty
        )
        let text = Self.scrubPromptEcho(result.text, prompt: prompt)
        guard !text.isEmpty else { throw TranscriptionError.emptyText }
        return text
    }

    private func transcribeWithWhisperKit(
        audioArray: [Float],
        configuration: TranscriptionConfiguration,
        isLivePartial: Bool
    ) async throws -> String {
        let modelName = effectiveModel(configuration)
        let isStreamingModel = isStreamingModelRequest(configuration)
        let kit = isStreamingModel
            ? try await loadStreamingWhisperKit(configuration: configuration)
            : try await loadWhisperKit(configuration: configuration)
        var options = whisperDecodingOptions(configuration, isLivePartial: isLivePartial)
        let promptText = Self.filteredWhisperPrompt(
            recognitionPrompt(configuration),
            language: configuration.language,
            modelName: modelName,
            isLivePartial: isLivePartial
        )
        let hasPrompt = !promptText.isEmpty
        if hasPrompt, let tokenizer = kit.tokenizer {
            options.promptTokens = tokenizer.encode(text: promptText)
        }

        let results = try await kit.transcribe(
            audioArray: audioArray,
            decodeOptions: options
        )
        var text = results
            .map(\.text)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if text.isEmpty && hasPrompt {
            var fallback = options
            fallback.promptTokens = nil
            let retryResults = try await kit.transcribe(
                audioArray: audioArray,
                decodeOptions: fallback
            )
            text = retryResults
                .map(\.text)
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard !text.isEmpty else { throw TranscriptionError.emptyText }
        return text
    }

    private func transcribeWithWhisperKit(
        audioURL: URL,
        configuration: TranscriptionConfiguration
    ) async throws -> String {
        let modelName = effectiveModel(configuration)
        let isStreamingModel = isStreamingModelRequest(configuration)
        let kit = isStreamingModel
            ? try await loadStreamingWhisperKit(configuration: configuration)
            : try await loadWhisperKit(configuration: configuration)
        var options = whisperDecodingOptions(configuration, isLivePartial: false)

        // Encode filtered recognition hints into prompt tokens without cross-script bias.
        let promptText = Self.filteredWhisperPrompt(
            recognitionPrompt(configuration),
            language: configuration.language,
            modelName: modelName,
            isLivePartial: false
        )
        let hasPrompt = !promptText.isEmpty
        if hasPrompt, let tokenizer = kit.tokenizer {
            options.promptTokens = tokenizer.encode(text: promptText)
        }

        let results = try await kit.transcribe(
            audioPath: audioURL.path,
            decodeOptions: options
        )
        var text = results
            .map(\.text)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if text.isEmpty && hasPrompt {
            var fallback = options
            fallback.promptTokens = nil
            let retryResults = try await kit.transcribe(
                audioPath: audioURL.path,
                decodeOptions: fallback
            )
            text = retryResults
                .map(\.text)
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard !text.isEmpty else { throw TranscriptionError.emptyText }
        return text
    }

    private func isStreamingModelRequest(_ configuration: TranscriptionConfiguration) -> Bool {
        let streamModel = StreamingTranscriptionSession.streamingModel.lowercased()
        return configuration.whisperKitModel.lowercased().contains(streamModel)
            && !whisperModel.lowercased().contains(streamModel)
    }

    private func loadStreamingWhisperKit(configuration: TranscriptionConfiguration) async throws -> WhisperKit {
        let modelName = effectiveModel(configuration)
        if let streamingWhisperKit, streamingWhisperModel == modelName {
            return streamingWhisperKit
        }
        removeCorruptWhisperKitCacheIfNeeded(modelName: modelName)
        let localFolder = localWhisperKitFolder(modelName: modelName)
        let config: WhisperKitConfig
        if hasRequiredWhisperKitFiles(in: localFolder) {
            config = WhisperKitConfig(modelFolder: localFolder.path, load: true, download: false)
        } else {
            config = WhisperKitConfig(
                model: Self.whisperKitVariant(modelName),
                modelEndpoint: configuration.normalizedHFEndpoint,
                load: true,
                download: true
            )
        }
        unloadInactiveModels(keeping: .whisperMLX)
        let kit = try await WhisperKit(config)
        try Task.checkCancellation()
        streamingWhisperKit = kit
        streamingWhisperModel = modelName
        return kit
    }

    private func resolveSenseVoiceModelDirectory(_ configuration: TranscriptionConfiguration) -> URL {
        let trimmed = configuration.integratedModelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let candidate = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
            if SenseVoiceModelManifest.hasExpectedFileSizes(in: candidate) {
                return candidate
            }
        }
        return SenseVoiceModelManifest.defaultModelDirectory()
    }

    private func loadSenseVoice(
        configuration: TranscriptionConfiguration,
        waitForPreparation: Bool = true
    ) async throws -> SenseVoiceRecognizer {
        if waitForPreparation,
           let existing = preparationTask,
           preparationKey == Self.preparationTaskKey(configuration) {
            _ = try await existing.value
            if let senseVoiceRecognizer {
                return senseVoiceRecognizer
            }
        }
        let directory = resolveSenseVoiceModelDirectory(configuration)
        let language = SenseVoiceModelManifest.normalizedLanguage(configuration.language)
        let cacheKey = "\(directory.path)|\(language)"
        if let senseVoiceRecognizer, senseVoiceCacheKey == cacheKey {
            return senseVoiceRecognizer
        }
        guard SenseVoiceModelManifest.hasExpectedFileSizes(in: directory) else {
            throw TranscriptionError.localRuntime(
                "尚未下载 SenseVoiceSmall int8 模型：\(directory.path)。请点击「准备模型」自动下载。"
            )
        }
        unloadInactiveModels(keeping: .senseVoiceOnnx)
        let recognizer = try SenseVoiceRecognizer(modelDirectory: directory, language: language)
        try Task.checkCancellation()
        senseVoiceRecognizer = recognizer
        senseVoiceCacheKey = cacheKey
        return recognizer
    }

    private func loadQwen(
        configuration: TranscriptionConfiguration,
        waitForPreparation: Bool = true
    ) async throws -> Qwen3ASRSTT {
        if waitForPreparation,
           let existing = preparationTask,
           preparationKey == Self.preparationTaskKey(configuration) {
            _ = try await existing.value
            if let qwenModel {
                return qwenModel
            }
        }
        let directory = try resolveQwenModelDirectory(configuration)
        let path = directory.path
        if let qwenModel, qwenModelPath == path {
            return qwenModel
        }
        unloadInactiveModels(keeping: .qwen3MLX)
        do {
            let model = try await Qwen3ASRSTT.loadWithWarmup(from: directory)
            try Task.checkCancellation()
            qwenModel = model
            qwenModelPath = path
            return model
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TranscriptionError.localRuntime(
                "Qwen3-ASR 模型加载失败：\(error.localizedDescription)。当前目录：\(path)。请确认目录来自 \(configuration.qwenModelRepo)，或点击「准备模型」重新下载。"
            )
        }
    }

    private func loadWhisperKit(
        configuration: TranscriptionConfiguration,
        waitForPreparation: Bool = true
    ) async throws -> WhisperKit {
        if waitForPreparation,
           let existing = preparationTask,
           preparationKey == Self.preparationTaskKey(configuration) {
            _ = try await existing.value
            let modelName = effectiveModel(configuration)
            if let whisperKit, whisperModel == modelName {
                return whisperKit
            }
        }
        let modelName = effectiveModel(configuration)
        if let whisperKit, whisperModel == modelName {
            return whisperKit
        }
        removeCorruptWhisperKitCacheIfNeeded(modelName: modelName)
        let localFolder = localWhisperKitFolder(modelName: modelName)
        let config: WhisperKitConfig
        if hasRequiredWhisperKitFiles(in: localFolder) {
            config = WhisperKitConfig(modelFolder: localFolder.path, load: true, download: false)
        } else {
            config = WhisperKitConfig(
                model: Self.whisperKitVariant(modelName),
                modelEndpoint: configuration.normalizedHFEndpoint,
                load: true,
                download: true
            )
        }
        unloadInactiveModels(keeping: .whisperMLX)
        do {
            let kit = try await WhisperKit(config)
            try Task.checkCancellation()
            whisperKit = kit
            whisperModel = modelName
            return kit
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let path = localFolder.path
            throw TranscriptionError.localRuntime(
                "WhisperKit 模型加载失败：\(error.localizedDescription)。当前模型：\(Self.whisperKitVariant(modelName))；目录：\(path)。请点击「准备模型」重新下载，或换成 tiny/base 等受支持模型。"
            )
        }
    }

    private static let minimumQwenWeightsBytes: Int64 = 400_000_000

    private func resolveQwenModelDirectory(
        _ configuration: TranscriptionConfiguration,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws -> URL {
        let repoID = Self.effectiveQwenRepoID(configuration)
        let candidates = Self.candidateQwenModelDirectories(
            repoID: repoID,
            configuredPath: configuration.integratedModelPath
        )
        let fm = FileManager.default
        var lastError: Error?

        for candidate in candidates {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                continue
            }
            let configPath = candidate.appendingPathComponent("config.json").path
            let weightsURL = candidate.appendingPathComponent("model.safetensors")
            guard fm.fileExists(atPath: configPath),
                  fm.fileExists(atPath: weightsURL.path) else {
                continue
            }
            if let attrs = try? fm.attributesOfItem(atPath: weightsURL.path),
               let size = attrs[.size] as? NSNumber,
               size.int64Value < Self.minimumQwenWeightsBytes {
                lastError = TranscriptionError.localRuntime(
                    "Qwen3-ASR 权重文件过小（\(ByteCountFormatter.string(fromByteCount: size.int64Value, countStyle: .file))），疑似下载中断。请重试自动下载：\(weightsURL.path)"
                )
                continue
            }
            let tokenizerURL = candidate.appendingPathComponent("tokenizer.json")
            if !Qwen3TokenizerSynthesizer.isValidTokenizerJSON(at: tokenizerURL) {
                onProgress?("正在生成 Qwen3-ASR 分词器配置…")
                try Qwen3TokenizerSynthesizer.ensureTokenizerJSON(in: candidate)
            }
            try validateQwenModelDirectory(candidate)
            return candidate
        }

        if let lastError {
            throw lastError
        }
        throw TranscriptionError.localRuntime(
            "尚未找到本机 Qwen3-ASR 模型（\(repoID)），将自动下载并安装。"
        )
    }

    private func validateQwenModelDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        let required = ["config.json", "model.safetensors", "tokenizer.json"]
        let missing = required.filter {
            !fm.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
        if !missing.isEmpty {
            throw TranscriptionError.localRuntime(
                "Qwen3-ASR 模型目录不完整，缺少 \(missing.joined(separator: "、"))：\(directory.path)。"
            )
        }
        let weights = directory.appendingPathComponent("model.safetensors")
        if let attrs = try? fm.attributesOfItem(atPath: weights.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value < Self.minimumQwenWeightsBytes {
            throw TranscriptionError.localRuntime(
                "Qwen3-ASR 权重文件过小（\(ByteCountFormatter.string(fromByteCount: size.int64Value, countStyle: .file))），疑似下载中断：\(weights.path)"
            )
        }
        let tokenizer = directory.appendingPathComponent("tokenizer.json")
        if !Qwen3TokenizerSynthesizer.isValidTokenizerJSON(at: tokenizer) {
            let size = (try? fm.attributesOfItem(atPath: tokenizer.path)[.size] as? NSNumber)?.int64Value ?? 0
            throw TranscriptionError.localRuntime(
                "tokenizer.json 过小（\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))），格式不正确。"
            )
        }
    }

    private func removeTruncatedQwenWeightsIfNeeded(repoID: String) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
        let managedDir = documents.appendingPathComponent("huggingface/models/\(repoID)", isDirectory: true)
        let weights = managedDir.appendingPathComponent("model.safetensors")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: weights.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value < Self.minimumQwenWeightsBytes {
            try? FileManager.default.removeItem(at: weights)
        }
    }

    private func downloadQwenModel(
        configuration: TranscriptionConfiguration,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> URL {
        let repoID = Self.effectiveQwenRepoID(configuration)
        let hub: HubApiWrapper
        if let endpoint = configuration.normalizedHFEndpoint {
            hub = HubApiWrapper(endpoint: endpoint)
        } else {
            hub = HubApiWrapper.shared
        }
        let repo = HubApiWrapper.Repo(id: repoID, type: .models)
        let snapshot = try await withDownloadRetries(onProgress: onProgress) {
            try await hub.snapshot(from: repo) { progress in
                onProgress?(Self.formatProgress(progress, prefix: "正在下载 \(repoID)"))
            }
        }
        // snapshot() returns the directory even when cancelled mid-way — never
        // accept a partial snapshot as a complete model.
        try Task.checkCancellation()
        let directory = snapshot.appendingPathComponent(repoID.components(separatedBy: "/").last ?? "Qwen3-ASR", isDirectory: true)
        if FileManager.default.fileExists(atPath: directory.path) {
            return directory
        }
        return snapshot
    }

    private func removeCorruptWhisperKitCacheIfNeeded(modelName: String) {
        let folder = localWhisperKitFolder(modelName: modelName)
        guard FileManager.default.fileExists(atPath: folder.path),
              !hasRequiredWhisperKitFiles(in: folder) else {
            return
        }
        try? FileManager.default.removeItem(at: folder)
    }

    private func hasRequiredWhisperKitFiles(in folder: URL) -> Bool {
        ["MelSpectrogram", "AudioEncoder", "TextDecoder"].allSatisfy { name in
            let compiled = folder.appendingPathComponent("\(name).mlmodelc", isDirectory: true)
            let package = folder.appendingPathComponent("\(name).mlpackage", isDirectory: true)
            return FileManager.default.fileExists(atPath: compiled.path)
                || FileManager.default.fileExists(atPath: package.path)
        }
    }

    private func localWhisperKitFolder(modelName: String) -> URL {
        defaultHuggingFaceRoot()
            .appendingPathComponent("models/argmaxinc/whisperkit-coreml", isDirectory: true)
            .appendingPathComponent(Self.whisperKitVariant(modelName), isDirectory: true)
    }

    private func defaultHuggingFaceRoot() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
        return documents.appendingPathComponent("huggingface", isDirectory: true)
    }

    nonisolated private static func formatProgress(_ progress: Progress, prefix: String) -> String {
        if progress.totalUnitCount > 0 {
            let percent = Int((Double(progress.completedUnitCount) / Double(progress.totalUnitCount)) * 100)
            return "\(prefix)…\(max(0, min(100, percent)))%"
        }
        return "\(prefix)…"
    }

    private func effectiveModel(_ configuration: TranscriptionConfiguration) -> String {
        let trimmed = AppSettings.normalizeWhisperKitModel(configuration.whisperKitModel)
        return trimmed.isEmpty ? configuration.integratedEngine.defaultModel : trimmed
    }

    nonisolated private static func whisperKitVariant(_ modelName: String) -> String {
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "openai_whisper-"
        if trimmed.hasPrefix(prefix) {
            return trimmed
        }
        return "\(prefix)\(trimmed)"
    }

    private func qwenLanguage(_ raw: String) -> String? {
        switch Self.normalizedLanguage(raw)?.lowercased() {
        case nil, "", "auto":
            return nil
        case "zh", "zh-cn", "zh-hans", "zh-hant", "zh-tw", "cn", "chinese", "中文", "粤语", "廣東話", "cantonese", "yue":
            return "Chinese"
        case "en", "english":
            return "English"
        case let value?:
            return value
        }
    }

    /// Filter Qwen3-ASR hotword prompts so live partials never carry a system prompt
    /// and code-identifier noise cannot poison a 0.6B decoder.
    nonisolated static func filteredQwenPrompt(
        _ rawPrompt: String,
        language: String,
        isLivePartial: Bool
    ) -> String {
        if isLivePartial { return "" }
        let separators = CharacterSet(charactersIn: "\n,，;；")
        var seen = Set<String>()
        var kept: [String] = []
        var totalChars = 0
        for raw in rawPrompt.components(separatedBy: separators) {
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            guard SharedCorrectionLexicon.isASRHotspotCandidate(term) else { continue }
            guard seen.insert(term.lowercased()).inserted else { continue }
            let nextLength = kept.isEmpty ? term.count : totalChars + 2 + term.count
            if nextLength > 120 || kept.count >= 12 { break }
            kept.append(term)
            totalChars = nextLength
        }
        return kept.joined(separator: ", ")
    }

    /// Strip partial or full hotword-prompt echoes that small autoregressive ASR models
    /// (such as Qwen3-ASR 0.6B) occasionally copy from `<|im_start|>system` into output.
    nonisolated static func scrubPromptEcho(_ rawText: String, prompt: String) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let promptTerms = prompt
            .components(separatedBy: CharacterSet(charactersIn: "\n,，;；"))
            .map { compactAlphanumeric($0) }
            .filter { !$0.isEmpty }
        let compactPrompt = Array(compactAlphanumeric(prompt))
        guard compactPrompt.count >= 8 else { return trimmed }

        var compactChars: [Character] = []
        var originalRanges: [Range<String.Index>] = []
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let next = trimmed.index(after: idx)
            let ch = trimmed[idx]
            if ch.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) {
                for lc in ch.lowercased() {
                    compactChars.append(lc)
                    originalRanges.append(idx..<next)
                }
            }
            idx = next
        }
        guard compactChars.count >= 8 else { return trimmed }

        // Index 4-character grams in compactPrompt for fast contiguous-substring lookup.
        var gramIndex: [String: [Int]] = [:]
        if compactPrompt.count >= 4 {
            for pos in 0...(compactPrompt.count - 4) {
                let gram = String(compactPrompt[pos..<(pos + 4)])
                gramIndex[gram, default: []].append(pos)
            }
        }

        // Adjacent prompt-term signatures (including partial suffix of term k + full term k+1).
        var adjacentSignatures: [String] = []
        if promptTerms.count >= 2 {
            for k in 0..<(promptTerms.count - 1) {
                let prev = promptTerms[k]
                let next = promptTerms[k + 1]
                let prefixLen = min(prev.count, 3)
                adjacentSignatures.append(String(prev.suffix(prefixLen)) + next)
            }
        }

        var echoRanges: [Range<Int>] = []
        var i = 0
        while i + 8 <= compactChars.count {
            let gram = String(compactChars[i..<(i + 4)])
            var bestLen = 0
            if let positions = gramIndex[gram] {
                for pos in positions {
                    var len = 4
                    while i + len < compactChars.count,
                          pos + len < compactPrompt.count,
                          compactChars[i + len] == compactPrompt[pos + len] {
                        len += 1
                    }
                    if len > bestLen { bestLen = len }
                }
            }
            if bestLen >= 8 {
                let isLongEcho = bestLen >= 20
                let spansAdjacentTerms: Bool
                if !isLongEcho, !adjacentSignatures.isEmpty {
                    let slice = String(compactChars[i..<(i + bestLen)])
                    spansAdjacentTerms = adjacentSignatures.contains { slice.contains($0) }
                } else {
                    spansAdjacentTerms = false
                }
                if isLongEcho || spansAdjacentTerms {
                    echoRanges.append(i..<(i + bestLen))
                    i += bestLen
                    continue
                }
            }
            i += 1
        }

        guard !echoRanges.isEmpty else { return trimmed }

        // Build scrubbed string by skipping echo spans and their immediately trailing separators.
        let trailingSepSet = CharacterSet(charactersIn: " \t\r\n,，;；")
        var result = ""
        var cursor = trimmed.startIndex
        for range in echoRanges {
            let start = originalRanges[range.lowerBound].lowerBound
            var end = originalRanges[range.upperBound - 1].upperBound
            while end < trimmed.endIndex,
                  trimmed[end].unicodeScalars.allSatisfy({ trailingSepSet.contains($0) }) {
                end = trimmed.index(after: end)
            }
            if start > cursor {
                result.append(contentsOf: trimmed[cursor..<start])
            }
            if end > cursor {
                cursor = end
            }
        }
        if cursor < trimmed.endIndex {
            result.append(contentsOf: trimmed[cursor..<trimmed.endIndex])
        }

        let cleaned = result.trimmingCharacters(in: trailingSepSet)
        let hasRemainingContent = cleaned.unicodeScalars.contains {
            CharacterSet.alphanumerics.contains($0)
        }
        return hasRemainingContent ? cleaned : ""
    }

    nonisolated private static func compactAlphanumeric(_ raw: String) -> String {
        raw.lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    /// Filter Whisper prompt tokens to avoid cross-script bias (e.g. English terms like "Skills"
    /// poisoning Chinese decoding) and hallucinations on tiny/base models or live partials.
    nonisolated static func filteredWhisperPrompt(
        _ rawPrompt: String,
        language: String,
        modelName: String,
        isLivePartial: Bool
    ) -> String {
        if isLivePartial { return "" }
        let lowerModel = modelName.lowercased()
        if lowerModel.contains("tiny") || lowerModel.contains("base") {
            return ""
        }
        let targetLang = whisperLanguage(language)
        let isCJKTarget = targetLang == "zh" || targetLang == "yue"
        let separators = CharacterSet(charactersIn: "\n,，")
        let terms = rawPrompt
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { term in
                guard !term.isEmpty else { return false }
                if isCJKTarget {
                    return term.unicodeScalars.contains { scalar in
                        (0x4E00...0x9FFF).contains(scalar.value)
                            || (0x3400...0x4DBF).contains(scalar.value)
                    }
                }
                return true
            }
        guard !terms.isEmpty else { return "" }
        let joined = terms.joined(separator: ", ")
        return joined.count > 120 ? String(joined.prefix(120)) : joined
    }

    private func whisperDecodingOptions(
        _ configuration: TranscriptionConfiguration,
        isLivePartial: Bool = false
    ) -> DecodingOptions {
        let language = Self.whisperLanguage(configuration.language)
        return DecodingOptions(
            task: .transcribe,
            language: language,
            temperature: 0.0,
            temperatureFallbackCount: isLivePartial ? 0 : 1,
            usePrefillPrompt: true,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            suppressBlank: true
        )
    }

    nonisolated static func whisperLanguage(_ raw: String) -> String? {
        switch normalizedLanguage(raw)?.lowercased() {
        case nil, "", "auto":
            return nil
        case "zh", "zh-cn", "zh-hans", "zh-hant", "zh-tw", "cn", "chinese", "中文":
            return "zh"
        case "yue", "cantonese", "粤语", "廣東話":
            return "yue"
        case "en", "english":
            return "en"
        case let value?:
            return value
        }
    }

    nonisolated private static func normalizedLanguage(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func writeJobWAV(_ wav: Data) throws -> URL {
        let jobsDir = try runtimeDirectory().appendingPathComponent("jobs", isDirectory: true)
        let workDir = jobsDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        // Recorded speech, so keep it out of reach of other accounts on the machine.
        try FileManager.default.createDirectory(
            at: workDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: jobsDir.path
        )
        let audioURL = workDir.appendingPathComponent("recording.wav")
        try wav.write(to: audioURL, options: .atomic)
        return audioURL
    }

    /// Delete recordings from jobs that never reached their cleanup, which is what a
    /// crash or a force-quit mid-transcription leaves behind. Without this the WAVs
    /// accumulate on disk indefinitely.
    static func purgeAbandonedJobs() {
        let manager = FileManager.default
        guard let base = try? manager.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        ) else { return }
        let jobsDir = base.appendingPathComponent("VibeVoiceOSS/NativeASR/jobs", isDirectory: true)
        guard let entries = try? manager.contentsOfDirectory(
            at: jobsDir, includingPropertiesForKeys: nil
        ) else { return }
        for entry in entries {
            try? manager.removeItem(at: entry)
        }
    }

    private func runtimeDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base.appendingPathComponent("VibeVoiceOSS/NativeASR", isDirectory: true)
    }
}

private extension TranscriptionConfiguration {
    func withIntegratedModelPath(_ path: String) -> TranscriptionConfiguration {
        TranscriptionConfiguration(
            backend: backend,
            integratedEngine: integratedEngine,
            integratedModelPath: path,
            qwenModelRepo: qwenModelRepo,
            whisperKitModel: whisperKitModel,
            endpoint: endpoint,
            model: model,
            language: language,
            prompt: prompt,
            apiKey: apiKey,
            hfEndpoint: hfEndpoint
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
