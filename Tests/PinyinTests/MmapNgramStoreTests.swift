import Foundation
import Testing
@testable import VibeVoicePinyin

struct MmapNgramStoreTests {
    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func bundledBinaryURL() -> URL {
        repoRoot().appendingPathComponent("Resources/InputMethod/Lexicon/associations.ngram.bin")
    }

    @Test func loadsBundledBinaryAndQueriesBigramsAndTrigrams() throws {
        let store = MmapNgramStore()
        let ok = store.loadSynchronously(from: Self.bundledBinaryURL())
        #expect(ok)
        #expect(store.isReady)
        #expect(store.vocabCount > 10_000)
        #expect(store.bigramPostingCount > 1_000)
        #expect(store.trigramPostingCount > 10)

        let panDeng = store.bigramCandidates(after: "攀登", limit: 10)
        #expect(panDeng.first?.text == "高峰")
        #expect(panDeng.contains { $0.text == "珠峰" })

        let outdoor = store.trigramCandidates(after: "户外", "攀登", limit: 6)
        #expect(outdoor.first?.text == "珠峰")

        let realEstate = store.trigramCandidates(after: "地产", "开发", limit: 6)
        #expect(realEstate.first?.text == "商")

        let codeDev = store.trigramCandidates(after: "代码", "开发", limit: 6)
        #expect(codeDev.first?.text == "环境")

        // Bad-case regression checks on binary directly.
        #expect(!store.bigramCandidates(after: "内容").contains { $0.text == "均" })
        #expect(!store.bigramCandidates(after: "方面").contains { $0.text == "军" })
        #expect(!store.bigramCandidates(after: "优化").contains { $0.text == "大师" })
        #expect(!store.bigramCandidates(after: "输入").contains { $0.text == "您" })

        // Sentence-ending flag check.
        let particleInfo = store.wordInfo(for: "啊")
        #expect(particleInfo?.isSentenceEnding == true)
    }

    @Test func corruptedOrTruncatedFilesFailSafelyWithoutCrashing() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let badMagic = tmp.appendingPathComponent("bad_magic.bin")
        try Data(repeating: 0x41, count: 128).write(to: badMagic)

        let truncated = tmp.appendingPathComponent("truncated.bin")
        let fullData = try Data(contentsOf: Self.bundledBinaryURL())
        try fullData.prefix(256).write(to: truncated)

        let store = MmapNgramStore()
        #expect(!store.loadSynchronously(from: badMagic))
        #expect(!store.isReady)
        #expect(store.bigramCandidates(after: "攀登").isEmpty)

        #expect(!store.loadSynchronously(from: truncated))
        #expect(!store.isReady)
    }

    @Test func bigramAndTrigramLookupLatencyIsSubMillisecond() throws {
        let store = MmapNgramStore()
        #expect(store.loadSynchronously(from: Self.bundledBinaryURL()))
        // Warm page cache
        _ = store.bigramCandidates(after: "攀登")
        _ = store.trigramCandidates(after: "户外", "攀登")

        let iterations = 200
        let start = CFAbsoluteTimeGetCurrent()
        for i in 0..<iterations {
            if i % 2 == 0 {
                _ = store.bigramCandidates(after: "优化", limit: 24)
            } else {
                _ = store.trigramCandidates(after: "代码", "开发", limit: 12)
            }
        }
        let avgMs = ((CFAbsoluteTimeGetCurrent() - start) * 1000.0) / Double(iterations)
        #expect(avgMs < 1.0)
    }
}
