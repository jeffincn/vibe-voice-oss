import Foundation
import MLXASR
import XCTest
@testable import VibeVoiceOSS

final class Qwen3TokenizerSynthesizerTests: XCTestCase {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Qwen3TokenizerSynthesizerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeMinimalFixtures(into dir: URL) throws {
        // Provide a small vocab + merges covering ASCII letters/digits/whitespace and Qwen3 special tokens.
        var vocab: [String: Int] = [:]
        let baseTokens = [
            "!", "\"", "#", "$", "%", "&", "'", "(", ")", "*", "+", ",", "-", ".", "/",
            "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", ":", ";", "<", "=", ">", "?", "@",
            "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z",
            "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
            "Ġ", "Ċ", "_", "|",
            "l", "a", "n", "g", "u", "e",
            "la", "ng", "ua", "ge", "lang", "uage", "language",
            "Ch", "in", "es", "ese", "Chin", "Chinese",
            "ĠC", "ĠCh", "ĠChinese",
            "s", "y", "st", "em", "system",
            "us", "er", "user",
            "as", "si", "an", "ant", "assistant",
            "he", "ll", "lo", "hello",
            "Ġw", "or", "ld", "Ġworld",
        ]
        for token in baseTokens where vocab[token] == nil {
            vocab[token] = vocab.count
        }
        let vocabData = try JSONSerialization.data(withJSONObject: vocab, options: [.sortedKeys])
        try vocabData.write(to: dir.appendingPathComponent("vocab.json"))

        let merges = """
        #version: 0.2
        l a
        n g
        u a
        g e
        la ng
        ua ge
        lang uage
        C h
        i n
        e s
        es e
        s t
        e m
        u s
        e r
        a s
        s i
        a n
        h e
        l l
        o r
        l d
        """
        try merges.write(to: dir.appendingPathComponent("merges.txt"), atomically: true, encoding: .utf8)

        let tokenizerConfig: [String: Any] = [
            "tokenizer_class": "Qwen2Tokenizer",
            "eos_token": "<|im_end|>",
            "pad_token": "<|endoftext|>",
            "clean_up_tokenization_spaces": false,
            "added_tokens_decoder": [
                "151643": ["content": "<|endoftext|>", "lstrip": false, "normalized": false, "rstrip": false, "single_word": false, "special": true],
                "151644": ["content": "<|im_start|>", "lstrip": false, "normalized": false, "rstrip": false, "single_word": false, "special": true],
                "151645": ["content": "<|im_end|>", "lstrip": false, "normalized": false, "rstrip": false, "single_word": false, "special": true],
                "151669": ["content": "<|audio_start|>", "lstrip": false, "normalized": false, "rstrip": false, "single_word": false, "special": true],
                "151670": ["content": "<|audio_end|>", "lstrip": false, "normalized": false, "rstrip": false, "single_word": false, "special": true],
                "151676": ["content": "<|audio_pad|>", "lstrip": false, "normalized": false, "rstrip": false, "single_word": false, "special": true],
                "151704": ["content": "<asr_text>", "lstrip": false, "normalized": false, "rstrip": false, "single_word": false, "special": false],
            ],
        ]
        let configData = try JSONSerialization.data(withJSONObject: tokenizerConfig, options: [.sortedKeys])
        try configData.write(to: dir.appendingPathComponent("tokenizer_config.json"))
    }

    func testSynthesizedTokenizerJSONLoadsInMLXASRAndPreservesAudioTokens() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeMinimalFixtures(into: dir)

        let created = try Qwen3TokenizerSynthesizer.ensureTokenizerJSON(in: dir, minimumBytes: 100)
        XCTAssertTrue(created)

        let tokenizerURL = dir.appendingPathComponent("tokenizer.json")
        XCTAssertTrue(Qwen3TokenizerSynthesizer.isValidTokenizerJSON(at: tokenizerURL, minimumBytes: 100))

        // Calling again with a valid file should be a no-op.
        let recreated = try Qwen3TokenizerSynthesizer.ensureTokenizerJSON(in: dir, minimumBytes: 100)
        XCTAssertFalse(recreated)

        let modelConfigJSON = """
        {
          "model_type": "qwen3_asr",
          "thinker_config": {
            "audio_config": {
              "num_mel_bins": 128,
              "encoder_layers": 24,
              "encoder_attention_heads": 16,
              "encoder_ffn_dim": 4096,
              "d_model": 1024,
              "dropout": 0.0,
              "attention_dropout": 0.0,
              "activation_function": "gelu",
              "activation_dropout": 0.0,
              "scale_embedding": false,
              "initializer_range": 0.02,
              "max_source_positions": 1500,
              "n_window": 50,
              "output_dim": 2048,
              "n_window_infer": 800,
              "conv_chunksize": 500,
              "downsample_hidden_size": 480
            },
            "text_config": {
              "model_type": "qwen3",
              "vocab_size": 151936,
              "hidden_size": 2048,
              "intermediate_size": 6144,
              "num_hidden_layers": 28,
              "num_attention_heads": 16,
              "num_key_value_heads": 8,
              "head_dim": 128,
              "hidden_act": "silu",
              "max_position_embeddings": 65536,
              "initializer_range": 0.02,
              "rms_norm_eps": 1e-6,
              "use_cache": true,
              "tie_word_embeddings": true,
              "rope_theta": 1000000.0,
              "attention_bias": false,
              "attention_dropout": 0.0
            },
            "audio_token_id": 151676,
            "audio_start_token_id": 151669,
            "audio_end_token_id": 151670
          }
        }
        """
        let config = try JSONDecoder().decode(Qwen3ASRConfig.self, from: Data(modelConfigJSON.utf8))
        let tokenizer = try await Qwen3ASRTokenizer.load(from: dir, config: config)

        let promptIDs = tokenizer.buildPrompt(numAudioTokens: 4, language: "Chinese")
        let audioRange = tokenizer.findAudioTokenPositions(promptIDs)
        XCTAssertNotNil(audioRange)
        XCTAssertEqual(audioRange?.count, 4)
        XCTAssertTrue(promptIDs.contains(151644)) // <|im_start|>
        XCTAssertTrue(promptIDs.contains(151645)) // <|im_end|>
        XCTAssertTrue(promptIDs.contains(151669)) // <|audio_start|>
        XCTAssertTrue(promptIDs.contains(151670)) // <|audio_end|>
        XCTAssertTrue(promptIDs.contains(151676)) // <|audio_pad|>
        XCTAssertTrue(promptIDs.contains(151704)) // <asr_text>
    }

    func testRepairsTinyInvalidTokenizerJSON() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeMinimalFixtures(into: dir)

        let tokenizerURL = dir.appendingPathComponent("tokenizer.json")
        try Data("{}".utf8).write(to: tokenizerURL)
        XCTAssertFalse(Qwen3TokenizerSynthesizer.isValidTokenizerJSON(at: tokenizerURL, minimumBytes: 100))

        let repaired = try Qwen3TokenizerSynthesizer.ensureTokenizerJSON(in: dir, minimumBytes: 100)
        XCTAssertTrue(repaired)
        XCTAssertTrue(Qwen3TokenizerSynthesizer.isValidTokenizerJSON(at: tokenizerURL, minimumBytes: 100))
    }

    func testCandidateQwenModelDirectoriesOrderAndDeduplication() {
        let docs = URL(fileURLWithPath: "/tmp/test-docs", isDirectory: true)
        let hfPath = docs.appendingPathComponent("huggingface/models/mlx-community/Qwen3-ASR-0.6B-6bit", isDirectory: true)
        let legacyPath = docs.appendingPathComponent("VibeVoiceOSS/Models/Qwen3-ASR-0.6B-6bit", isDirectory: true)

        let candidatesDefault = NativeASRClient.candidateQwenModelDirectories(
            repoID: "mlx-community/Qwen3-ASR-0.6B-6bit",
            configuredPath: "",
            documentsDirectory: docs
        )
        XCTAssertEqual(candidatesDefault.map(\.path), [hfPath.path, legacyPath.path])

        let candidatesWithConfigured = NativeASRClient.candidateQwenModelDirectories(
            repoID: "mlx-community/Qwen3-ASR-0.6B-6bit",
            configuredPath: hfPath.path,
            documentsDirectory: docs
        )
        XCTAssertEqual(candidatesWithConfigured.map(\.path), [hfPath.path, legacyPath.path])

        let custom = "/tmp/custom-qwen-model"
        let candidatesWithCustom = NativeASRClient.candidateQwenModelDirectories(
            repoID: "mlx-community/Qwen3-ASR-0.6B-6bit",
            configuredPath: custom,
            documentsDirectory: docs
        )
        XCTAssertEqual(candidatesWithCustom.map(\.path), [custom, hfPath.path, legacyPath.path])
    }
}
