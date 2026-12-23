import Foundation
import Testing
@testable import VibeVoicePinyin

struct ConfidenceGateTests {
    @Test func suppressesSentenceEndingParticlesAndLowFloor() {
        let items = [
            ConfidenceGate.ScoredItem(text: "不错", score: 4.5),
            ConfidenceGate.ScoredItem(text: "好", score: 4.1),
        ]
        for particle in ["啊", "呢", "吧", "吗", "啦", "哦"] {
            let decision = ConfidenceGate.evaluate(candidates: items, trigger: particle)
            #expect(decision.selectedCount == 0)
        }

        // Confirmed personal habit overrides particle suppression.
        let personal = [ConfidenceGate.ScoredItem(text: "哈哈", score: 6.0, isConfirmedPersonal: true)]
        #expect(ConfidenceGate.evaluate(candidates: personal, trigger: "啊").selectedCount == 1)

        // Below quality floor returns 0.
        let weak = [ConfidenceGate.ScoredItem(text: "测试", score: 2.2)]
        #expect(ConfidenceGate.evaluate(candidates: weak, trigger: "攀登").selectedCount == 0)
    }

    @Test func restrainsFlatMediumCandidatesToThree() {
        let flatMedium = (0..<9).map { idx in
            ConfidenceGate.ScoredItem(text: "词\(idx)", score: 3.6 - 0.02 * Double(idx))
        }
        let decision = ConfidenceGate.evaluate(candidates: flatMedium, trigger: "探索")
        #expect(decision.selectedCount == 3)
        #expect(decision.entropy > 0.9)
    }

    @Test func allowsFullNineOnHighConfidenceOrConfirmedDistribution() {
        let strong = (0..<9).map { idx in
            ConfidenceGate.ScoredItem(text: "词\(idx)", score: 6.2 - 0.3 * Double(idx), isCurated: true)
        }
        let decision = ConfidenceGate.evaluate(candidates: strong, trigger: "攀登")
        #expect(decision.selectedCount == 9)
    }
}
