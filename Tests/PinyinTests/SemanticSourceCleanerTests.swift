import Foundation
import Testing
@testable import VibeVoicePinyin

struct SemanticSourceCleanerTests {
    @Test func filtersStopwordsAndPreservesCleanContentTransitions() {
        let text = "我们今天一起攀登雪山，然后嗯那个就是优化体验"
        let pairs = SemanticSourceCleaner.extractTransitions(transcript: text, delivered: text)
        #expect(pairs.contains { $0.from == "攀登" && $0.to == "雪山" })
        #expect(pairs.contains { $0.from == "优化" && $0.to == "体验" })
        #expect(!pairs.contains { SemanticSourceCleaner.isStopword($0.to) })
        #expect(!pairs.contains { SemanticSourceCleaner.isStopword($0.from) })
    }

    @Test func preservesControlledBilingualTechTokensAndRejectsSecrets() {
        let text = "我们需要优化 latency 并跑 benchmark，邮箱 user@example.com，地址 https://example.com/a，密钥 sk1234567890abcd9999"
        let pairs = SemanticSourceCleaner.extractTransitions(
            transcript: text,
            delivered: text,
            allowBilingual: true
        )
        #expect(pairs.contains { $0.from == "优化" && $0.to == "latency" })
        #expect(pairs.contains { $0.from == "跑" && $0.to == "benchmark" })
        #expect(!pairs.contains { $0.to.contains("@") || $0.to.contains("http") || $0.to.hasPrefix("sk123") })
    }

    @Test func blocksClauseBoundaryAndHallucinatedTargets() {
        let text = "先去攀登。选择很多"
        let pairs = SemanticSourceCleaner.extractTransitions(transcript: text, delivered: text)
        #expect(!pairs.contains { $0.from == "攀登" && $0.to == "选择" })

        let hallucinated = SemanticSourceCleaner.extractTransitions(
            transcript: "我们测试性能",
            delivered: "我们优化延迟"
        )
        #expect(!hallucinated.contains { $0.from == "优化" && $0.to == "延迟" })
    }

    @Test func mergesProtectedHanCompoundsSplitByTokenizer() {
        let text = "我们准备攀登南坡"
        let pairs = SemanticSourceCleaner.extractTransitions(
            transcript: text,
            delivered: text,
            protectedHanTerms: ["南坡"]
        )
        #expect(pairs.contains { $0.from == "攀登" && $0.to == "南坡" })
    }
}
