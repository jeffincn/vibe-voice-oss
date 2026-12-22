import Foundation
import VibeVoiceSherpaOnnx

enum SenseVoiceModelManifest: Sendable {
    static let directoryName = "SenseVoiceSmall-int8"
    static let displayName = "SenseVoiceSmall int8"

    static let modelFilename = "model.int8.onnx"
    static let modelExpectedSize: Int64 = 239_233_841
    static let modelExpectedSHA256 = "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51"

    static let tokensFilename = "tokens.txt"
    static let tokensExpectedSize: Int64 = 315_894
    static let tokensExpectedSHA256 = "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc"

    static let archiveFilename = "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17.tar.bz2"
    static let archiveExpectedSize: Int64 = 163_002_883
    static let archiveExpectedSHA256 = "7d1efa2138a65b0b488df37f8b89e3d91a60676e416f515b952358d83dfd347e"

    static let modelScopeRepo = "pengzhendong/sherpa-onnx-sense-voice-zh-en-ja-ko-yue"
    static let huggingFaceRepo = "csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17"

    static func defaultModelDirectory(documentsDirectory: URL? = nil) -> URL {
        let documents = documentsDirectory
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
        return documents
            .appendingPathComponent("VibeVoiceOSS/Models", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    static func hasValidModelFiles(in directory: URL) -> Bool {
        let modelURL = directory.appendingPathComponent(modelFilename)
        let tokensURL = directory.appendingPathComponent(tokensFilename)
        return ResumableModelDownloader.fileMatches(
            modelURL, expectedSize: modelExpectedSize, expectedSHA256: modelExpectedSHA256
        ) && ResumableModelDownloader.fileMatches(
            tokensURL, expectedSize: tokensExpectedSize, expectedSHA256: tokensExpectedSHA256
        )
    }

    /// Fast size-only check for runtime loading (SHA-256 is verified on download).
    static func hasExpectedFileSizes(in directory: URL) -> Bool {
        let modelURL = directory.appendingPathComponent(modelFilename)
        let tokensURL = directory.appendingPathComponent(tokensFilename)
        return ResumableModelDownloader.fileSize(at: modelURL) == modelExpectedSize
            && ResumableModelDownloader.fileSize(at: tokensURL) == tokensExpectedSize
    }

    /// Returns `[tokens.txt, model.int8.onnx]` specs ordered with China-friendly mirrors first:
    /// optional custom HTTPS mirror → ModelScope → HF-Mirror → Hugging Face.
    static func fileSpecs(hfEndpoint: String? = nil) -> [DownloadFileSpec] {
        [
            DownloadFileSpec(
                filename: tokensFilename,
                expectedSize: tokensExpectedSize,
                expectedSHA256: tokensExpectedSHA256,
                sources: buildSources(for: tokensFilename, hfEndpoint: hfEndpoint)
            ),
            DownloadFileSpec(
                filename: modelFilename,
                expectedSize: modelExpectedSize,
                expectedSHA256: modelExpectedSHA256,
                sources: buildSources(for: modelFilename, hfEndpoint: hfEndpoint)
            ),
        ]
    }

    static func archiveFallbackSpec() -> DownloadFileSpec {
        DownloadFileSpec(
            filename: archiveFilename,
            expectedSize: archiveExpectedSize,
            expectedSHA256: archiveExpectedSHA256,
            sources: [
                DownloadSource(
                    name: "GitHub Release",
                    url: URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/\(archiveFilename)")!,
                    isArchive: true
                )
            ]
        )
    }

    private static func buildSources(for filename: String, hfEndpoint: String?) -> [DownloadSource] {
        var sources: [DownloadSource] = []

        if let raw = hfEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let trimmed = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            if let url = URL(string: "\(trimmed)/\(huggingFaceRepo)/resolve/main/\(filename)"),
               let scheme = url.scheme?.lowercased(),
               ["https", "http"].contains(scheme),
               !EndpointSecurity.isCleartextRemote(url) {
                sources.append(DownloadSource(name: "自定义镜像", url: url))
            }
        }

        sources.append(DownloadSource(
            name: "ModelScope",
            url: URL(string: "https://www.modelscope.cn/models/\(modelScopeRepo)/resolve/master/\(filename)")!
        ))
        sources.append(DownloadSource(
            name: "HF-Mirror",
            url: URL(string: "https://hf-mirror.com/\(huggingFaceRepo)/resolve/main/\(filename)")!
        ))
        sources.append(DownloadSource(
            name: "Hugging Face",
            url: URL(string: "https://huggingface.co/\(huggingFaceRepo)/resolve/main/\(filename)")!
        ))
        return sources
    }

    static func normalizedLanguage(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "auto":
            return "auto"
        case "zh", "zh-cn", "zh-hans", "zh-hant", "zh-tw", "cn", "chinese", "中文":
            return "zh"
        case "en", "english":
            return "en"
        case "ja", "jp", "japanese", "日本語", "日语":
            return "ja"
        case "ko", "korean", "韩语", "한국어":
            return "ko"
        case "yue", "cantonese", "粤语", "廣東話":
            return "yue"
        default:
            return "auto"
        }
    }
}

final class SenseVoiceRecognizer: @unchecked Sendable {
    private let handle: OpaquePointer
    private let lock = NSLock()
    let modelDirectory: URL
    let language: String

    init(modelDirectory: URL, language: String) throws {
        let modelURL = modelDirectory.appendingPathComponent(SenseVoiceModelManifest.modelFilename)
        let tokensURL = modelDirectory.appendingPathComponent(SenseVoiceModelManifest.tokensFilename)
        let mappedLanguage = SenseVoiceModelManifest.normalizedLanguage(language)
        let threadCount = Int32(min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2)))

        let created = modelURL.path.withCString { modelPtr in
            tokensURL.path.withCString { tokensPtr in
                mappedLanguage.withCString { langPtr in
                    "cpu".withCString { providerPtr in
                        vv_sherpa_create_sense_voice(
                            modelPtr,
                            tokensPtr,
                            langPtr,
                            1,
                            threadCount,
                            providerPtr
                        )
                    }
                }
            }
        }
        guard let created else {
            throw TranscriptionError.localRuntime(
                "SenseVoiceSmall 模型初始化失败，请确认 \(modelDirectory.path) 中的模型文件完整。"
            )
        }
        self.handle = created
        self.modelDirectory = modelDirectory
        self.language = mappedLanguage
    }

    deinit {
        vv_sherpa_destroy(handle)
    }

    func transcribe(samples: [Float], sampleRate: Int = 16_000) throws -> String {
        guard !samples.isEmpty else { throw TranscriptionError.emptyText }
        return try lock.withLock {
            let textPtr = samples.withUnsafeBufferPointer { buffer -> UnsafeMutablePointer<CChar>? in
                guard let base = buffer.baseAddress else { return nil }
                return vv_sherpa_transcribe_pcm(
                    handle,
                    Int32(sampleRate),
                    base,
                    Int32(buffer.count)
                )
            }
            guard let textPtr else {
                throw TranscriptionError.emptyText
            }
            defer { vv_sherpa_free_string(textPtr) }
            let text = String(cString: textPtr).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw TranscriptionError.emptyText }
            return text
        }
    }
}
