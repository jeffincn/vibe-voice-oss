import Foundation
import Testing
@testable import VibeVoicePinyin

struct AssociationRankerTests {
    private static func bundledModelURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/InputMethod/AssociationRanker/VibeAssociationRanker.mlmodelc")
    }

    @Test func compiledCoreMLRankerLoadsAndRespectsMonotonicPreferences() throws {
        let ranker = CoreMLAssociationRanker(modelURL: Self.bundledModelURL())
        #expect(ranker.isCoreMLActive)
        if case .ready = ranker.status {
            // ok
        } else {
            Issue.record("Expected ready Core ML ranker status, got \(ranker.status)")
        }

        // Pair 1: high semantic topic cosine beats unrelated candidate.
        var semanticPos = AssociationFeatureVector()
        semanticPos[0] = -0.3
        semanticPos[3] = 0.5
        semanticPos[7] = 0.5
        semanticPos[16] = 1.0
        semanticPos[22] = 0.85
        semanticPos[23] = 0.72

        var semanticNeg = semanticPos
        semanticNeg[22] = 0.05
        semanticNeg[23] = 0.04

        // Pair 2: dual-source confirmed habit beats unconfirmed candidate.
        var habitPos = AssociationFeatureVector()
        habitPos[0] = -0.3
        habitPos[3] = 0.5
        habitPos[7] = 0.5
        habitPos[8] = 0.7
        habitPos[10] = 0.6
        habitPos[11] = 1.0
        habitPos[12] = 1.0
        habitPos[14] = 0.9
        habitPos[16] = 1.0

        var habitNeg = habitPos
        habitNeg[8] = 0.0
        habitNeg[11] = 0.0
        habitNeg[12] = 0.0
        habitNeg[14] = 0.0

        // Pair 3: unskipped beats heavily skipped.
        var unskipped = habitPos
        var skipped = habitPos
        skipped[13] = 0.9

        // Pair 4: L3 async semantic candidate beats lexicon-only fallback.
        var l3Pos = AssociationFeatureVector()
        l3Pos[16] = 1.0
        l3Pos[24] = 0.75
        l3Pos[27] = 0.9

        var lexNeg = AssociationFeatureVector()
        lexNeg[16] = 1.0
        lexNeg[24] = 0.25
        lexNeg[26] = 1.0

        let deltas = ranker.scoreBatch([semanticPos, semanticNeg, habitPos, habitNeg, unskipped, skipped, l3Pos, lexNeg])
        #expect(deltas.count == 8)
        #expect(deltas[0] > deltas[1])
        #expect(deltas[2] > deltas[3])
        #expect(deltas[4] > deltas[5])
        #expect(deltas[6] > deltas[7])
        #expect(deltas.allSatisfy { abs($0) <= 2.5 })

        // Verify linear fallback agrees directionally on all pairs.
        let linear = LinearAssociationRanker()
        let fallbackDeltas = linear.scoreBatch([semanticPos, semanticNeg, habitPos, habitNeg, unskipped, skipped, l3Pos, lexNeg])
        #expect(fallbackDeltas[0] > fallbackDeltas[1])
        #expect(fallbackDeltas[2] > fallbackDeltas[3])
        #expect(fallbackDeltas[4] > fallbackDeltas[5])
        #expect(fallbackDeltas[6] > fallbackDeltas[7])
    }

    @Test func batchedInferenceLatencyFitsUnderTwoMilliseconds() throws {
        let ranker = CoreMLAssociationRanker(modelURL: Self.bundledModelURL())
        #expect(ranker.isCoreMLActive)

        var batch: [AssociationFeatureVector] = []
        batch.reserveCapacity(48)
        for i in 0..<48 {
            var v = AssociationFeatureVector()
            v[0] = -0.25
            v[3] = 0.55
            v[7] = 0.5
            v[17] = 1.0
            v[22] = Float(i) / 48.0
            v[23] = Float(i) / 64.0
            batch.append(v)
        }
        // Warm up ANE/CPU graph
        _ = ranker.scoreBatch(batch)

        let runs = 30
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<runs {
            _ = ranker.scoreBatch(batch)
        }
        let avgMs = ((CFAbsoluteTimeGetCurrent() - start) * 1000.0) / Double(runs)
        #expect(avgMs < 2.0)
    }

    @Test func missingModelFallsBackToLinearRanker() {
        let missing = CoreMLAssociationRanker(modelURL: nil)
        #expect(!missing.isCoreMLActive)
        var v = AssociationFeatureVector()
        v[22] = 0.8
        let res = missing.scoreBatch([v])
        #expect(res.count == 1 && res[0] > 0)
    }
}
