import Foundation
import Testing
@testable import VibeVoicePinyin

private final class FixedStubBackend: SemanticAssociationBackend, @unchecked Sendable {
    let isAvailable: Bool
    let hits: [AsyncSemanticCandidate]
    init(isAvailable: Bool, hits: [AsyncSemanticCandidate]) {
        self.isAvailable = isAvailable
        self.hits = hits
    }
    func predict(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate] { hits }
}

struct TinyAssociationLMTests {
    @Test func contractShapesAreFixed() {
        #expect(TinyAssociationLMContract.contextLength == 8)
        #expect(TinyAssociationLMContract.candidateBatchSize == 16)
        #expect(TinyAssociationLMContract.topicDimension == 64)
        #expect(TinyAssociationLMContract.padTokenID == 0)
        #expect(TinyAssociationLMContract.unkTokenID == 1)
    }

    @Test func missingDirectoryFailsGracefully() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("linghan-no-2a-\(UUID())")
        let lm = TinyAssociationLM(directoryURL: missing)
        #expect(!lm.isAvailable)
        #expect(lm.score(contextTokens: ["优化"], candidates: ["性能"]) == nil)

        let backend = TinyAssociationLMBackend(lm: lm)
        #expect(!backend.isAvailable)
        #expect(backend.predict(for: AsyncSemanticRequest(trigger: "优化")).isEmpty)
    }

    @Test func encodesFixedLengthPaddingAndUnknowns() {
        let lm = TinyAssociationLM(directoryURL: nil)
        let ctx = lm.encodeContext(["一", "二", "三"])
        #expect(ctx.count == TinyAssociationLMContract.contextLength)
        #expect(ctx.prefix(5).allSatisfy { $0 == TinyAssociationLMContract.padTokenID })
        #expect(ctx.suffix(3).allSatisfy { $0 == TinyAssociationLMContract.unkTokenID })

        let longCtx = lm.encodeContext(Array(repeating: "词", count: 20))
        #expect(longCtx.count == TinyAssociationLMContract.contextLength)

        let cands = lm.encodeCandidates(["高峰", "山峰"])
        #expect(cands.count == TinyAssociationLMContract.candidateBatchSize)
        #expect(cands[0] == TinyAssociationLMContract.unkTokenID)
        #expect(cands[1] == TinyAssociationLMContract.unkTokenID)
        #expect(cands.dropFirst(2).allSatisfy { $0 == TinyAssociationLMContract.padTokenID })
    }

    @Test func compositeBackendFallsBackWhenPrimaryUnavailableOrEmpty() {
        let unavailable = FixedStubBackend(isAvailable: false, hits: [
            AsyncSemanticCandidate(text: "不会出现", confidence: 0.9, source: "primary")
        ])
        let empty = FixedStubBackend(isAvailable: true, hits: [])
        let fallback = FixedStubBackend(isAvailable: true, hits: [
            AsyncSemanticCandidate(text: "高峰", confidence: 0.8, source: "fallback")
        ])

        let composite = CompositeSemanticAssociationBackend([unavailable, empty, fallback])
        #expect(composite.isAvailable)
        let out = composite.predict(for: AsyncSemanticRequest(trigger: "攀登"))
        #expect(out.map(\.text) == ["高峰"])
        #expect(out.first?.source == "fallback")
    }

    @Test func bundledModelRunsFixedShapeCoreMLInference() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dir = root.appendingPathComponent("Resources/InputMethod/TinyAssociationLM")
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("VibeTinyAssociationLM.mlmodelc").path) else {
            return
        }

        let lm = TinyAssociationLM(directoryURL: dir)
        #expect(lm.isAvailable)
        let result = try #require(lm.score(
            contextTokens: ["周末", "攀登"],
            candidates: ["高峰", "山峰", "表格", "键盘"]
        ))
        #expect(result.topicVector.count == TinyAssociationLMContract.topicDimension)
        let norm = sqrt(result.topicVector.reduce(0.0) { $0 + Double($1 * $1) })
        #expect(abs(norm - 1.0) < 0.05)
        #expect(!result.scores.isEmpty)
        for (_, score) in result.scores {
            #expect(score >= 0.0 && score <= 0.95)
        }
    }
}
