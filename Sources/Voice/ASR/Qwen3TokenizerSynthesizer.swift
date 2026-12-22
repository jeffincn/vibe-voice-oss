import Foundation

/// Pure-Swift generator for Hugging Face `tokenizer.json` (v1.0) from
/// `vocab.json`, `merges.txt`, and `tokenizer_config.json`.
///
/// The quantized `mlx-community/Qwen3-ASR-0.6B-6bit` repository does not ship
/// a prebuilt `tokenizer.json`, which `swift-transformers` `AutoTokenizer`
/// requires. Building it directly in Swift removes any runtime dependency on
/// Python or `transformers`.
enum Qwen3TokenizerSynthesizer: Sendable {
    /// A real Qwen3 `tokenizer.json` (without pretty-printing) is ~6–11 MB.
    /// Tiny files are typically misnamed copies of `tokenizer_config.json` or
    /// truncated downloads.
    static let minimumValidTokenizerBytes: Int64 = 4_000_000

    static func isValidTokenizerJSON(
        at url: URL,
        minimumBytes: Int64 = minimumValidTokenizerBytes
    ) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.int64Value >= minimumBytes
    }

    /// Ensures `directory/tokenizer.json` exists and meets `minimumBytes`.
    /// Returns `true` if a new `tokenizer.json` was synthesized, or `false` if a
    /// valid one was already present.
    @discardableResult
    static func ensureTokenizerJSON(
        in directory: URL,
        minimumBytes: Int64 = minimumValidTokenizerBytes
    ) throws -> Bool {
        let outputURL = directory.appendingPathComponent("tokenizer.json")
        if isValidTokenizerJSON(at: outputURL, minimumBytes: minimumBytes) {
            return false
        }

        let vocabURL = directory.appendingPathComponent("vocab.json")
        let mergesURL = directory.appendingPathComponent("merges.txt")
        let configURL = directory.appendingPathComponent("tokenizer_config.json")

        let fm = FileManager.default
        guard fm.fileExists(atPath: vocabURL.path) else {
            throw TranscriptionError.localRuntime(
                "Qwen3-ASR 模型目录缺少 vocab.json：\(directory.path)"
            )
        }
        guard fm.fileExists(atPath: mergesURL.path) else {
            throw TranscriptionError.localRuntime(
                "Qwen3-ASR 模型目录缺少 merges.txt：\(directory.path)"
            )
        }

        let vocabData: Data
        do {
            vocabData = try Data(contentsOf: vocabURL)
        } catch {
            throw TranscriptionError.localRuntime(
                "无法读取 vocab.json：\(error.localizedDescription)"
            )
        }
        guard let vocab = (try? JSONSerialization.jsonObject(with: vocabData)) as? [String: Any],
              !vocab.isEmpty else {
            throw TranscriptionError.localRuntime(
                "vocab.json 格式无效或为空：\(vocabURL.path)"
            )
        }

        let mergesText: String
        do {
            mergesText = try String(contentsOf: mergesURL, encoding: .utf8)
        } catch {
            throw TranscriptionError.localRuntime(
                "无法读取 merges.txt：\(error.localizedDescription)"
            )
        }

        var merges: [[String]] = []
        merges.reserveCapacity(160_000)
        for rawLine in mergesText.split(whereSeparator: \.isNewline) {
            if rawLine.hasPrefix("#version:") { continue }
            guard let spaceIndex = rawLine.firstIndex(of: " ") else { continue }
            let left = String(rawLine[..<spaceIndex])
            let rightStart = rawLine.index(after: spaceIndex)
            let right = String(rawLine[rightStart...])
            if left.isEmpty && right.isEmpty { continue }
            merges.append([left, right])
        }
        guard !merges.isEmpty else {
            throw TranscriptionError.localRuntime(
                "merges.txt 格式无效或为空：\(mergesURL.path)"
            )
        }

        var addedTokens: [[String: Any]] = []
        if let configData = try? Data(contentsOf: configURL),
           let configJSON = (try? JSONSerialization.jsonObject(with: configData)) as? [String: Any],
           let decoderMap = configJSON["added_tokens_decoder"] as? [String: [String: Any]] {
            let sorted = decoderMap.compactMap { key, entry -> (Int, [String: Any])? in
                guard let id = Int(key), let content = entry["content"] as? String else {
                    return nil
                }
                return (
                    id,
                    [
                        "id": id,
                        "content": content,
                        "single_word": (entry["single_word"] as? Bool) ?? false,
                        "lstrip": (entry["lstrip"] as? Bool) ?? false,
                        "rstrip": (entry["rstrip"] as? Bool) ?? false,
                        "normalized": (entry["normalized"] as? Bool) ?? false,
                        "special": (entry["special"] as? Bool) ?? false,
                    ]
                )
            }
            addedTokens = sorted.sorted { $0.0 < $1.0 }.map(\.1)
        }

        let root: [String: Any] = [
            "version": "1.0",
            "truncation": NSNull(),
            "padding": NSNull(),
            "added_tokens": addedTokens,
            "normalizer": ["type": "NFC"],
            "pre_tokenizer": [
                "type": "Sequence",
                "pretokenizers": [
                    [
                        "type": "Split",
                        "pattern": [
                            "Regex": #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#
                        ],
                        "behavior": "Isolated",
                        "invert": false,
                    ] as [String: Any],
                    [
                        "type": "ByteLevel",
                        "add_prefix_space": false,
                        "trim_offsets": false,
                        "use_regex": false,
                    ] as [String: Any],
                ],
            ] as [String: Any],
            "post_processor": [
                "type": "ByteLevel",
                "add_prefix_space": false,
                "trim_offsets": false,
                "use_regex": false,
            ] as [String: Any],
            "decoder": [
                "type": "ByteLevel",
                "add_prefix_space": false,
                "trim_offsets": false,
                "use_regex": false,
            ] as [String: Any],
            "model": [
                "type": "BPE",
                "dropout": NSNull(),
                "unk_token": NSNull(),
                "continuing_subword_prefix": "",
                "end_of_word_suffix": "",
                "fuse_unk": false,
                "byte_fallback": false,
                "ignore_merges": false,
                "vocab": vocab,
                "merges": merges,
            ] as [String: Any],
        ]

        let data: Data
        do {
            data = try JSONSerialization.data(
                withJSONObject: root,
                options: [.withoutEscapingSlashes]
            )
            try data.write(to: outputURL, options: .atomic)
        } catch {
            throw TranscriptionError.localRuntime(
                "生成 tokenizer.json 失败：\(error.localizedDescription)"
            )
        }
        return true
    }
}
