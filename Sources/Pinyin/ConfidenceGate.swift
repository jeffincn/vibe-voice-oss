import Foundation

/// Dynamic 0 / 3 / 9 confidence gate for post-commit associations.
///
/// Uses temperature-scaled softmax entropy and top-1/top-2 score margin alongside
/// sentence-ending rules so low-confidence contexts stay silent instead of
/// padding the candidate bar with weak guesses.
public enum ConfidenceGate {
    public struct ScoredItem: Sendable {
        public let text: String
        public let score: Double
        public let isConfirmedPersonal: Bool
        public let isCurated: Bool

        public init(
            text: String,
            score: Double,
            isConfirmedPersonal: Bool = false,
            isCurated: Bool = false
        ) {
            self.text = text
            self.score = score
            self.isConfirmedPersonal = isConfirmedPersonal
            self.isCurated = isCurated
        }
    }

    public struct Decision: Equatable, Sendable {
        public let selectedCount: Int
        public let entropy: Double
        public let margin: Double

        public init(selectedCount: Int, entropy: Double, margin: Double) {
            self.selectedCount = selectedCount
            self.entropy = entropy
            self.margin = margin
        }
    }

    public static let defaultQualityFloor: Double = 2.65
    public static let softmaxTemperature: Double = 0.85

    public static func evaluate(
        candidates: [ScoredItem],
        trigger: String,
        isSentenceEndingTrigger: Bool = false,
        maxLimit: Int = 9,
        qualityFloor: Double = defaultQualityFloor
    ) -> Decision {
        guard maxLimit > 0, let top = candidates.first else {
            return Decision(selectedCount: 0, entropy: 1.0, margin: 0.0)
        }

        // Suppress sentence-ending particles (啊/呢/吧/吗/啦/哦/哈...) unless the user
        // has a confirmed personal habit or explicit curated override.
        if (isSentenceEndingTrigger || SemanticSourceCleaner.isSentenceEndingParticle(trigger))
            && !top.isConfirmedPersonal && !top.isCurated {
            return Decision(selectedCount: 0, entropy: 1.0, margin: 0.0)
        }

        let window = Array(candidates.prefix(min(9, maxLimit)))
        let maxScore = top.score
        let margin = window.count >= 2 ? max(0.0, top.score - window[1].score) : 1.0

        // Temperature-scaled softmax normalized Shannon entropy in [0, 1].
        let normalizedEntropy: Double
        if window.count <= 1 {
            normalizedEntropy = 0.0
        } else {
            var exps: [Double] = []
            exps.reserveCapacity(window.count)
            var sumExp = 0.0
            for item in window {
                let e = exp((item.score - maxScore) / softmaxTemperature)
                exps.append(e)
                sumExp += e
            }
            var h = 0.0
            if sumExp > 0 {
                for e in exps {
                    let p = e / sumExp
                    if p > 1e-12 {
                        h -= p * log(p)
                    }
                }
            }
            normalizedEntropy = h / log(Double(window.count))
        }

        // 0 candidates: below floor or flat/high-entropy unconfirmed noise.
        if top.score < qualityFloor {
            return Decision(selectedCount: 0, entropy: normalizedEntropy, margin: margin)
        }
        if top.score < 3.4
            && normalizedEntropy > 0.94
            && !top.isConfirmedPersonal
            && !top.isCurated {
            return Decision(selectedCount: 0, entropy: normalizedEntropy, margin: margin)
        }

        // 3 candidates: moderate confidence with flat distribution or tight margin.
        if window.count > 3
            && top.score < 4.3
            && (normalizedEntropy > 0.86 || margin < 0.25)
            && !top.isConfirmedPersonal {
            return Decision(selectedCount: min(3, maxLimit), entropy: normalizedEntropy, margin: margin)
        }

        // Up to 9 candidates (full bar).
        return Decision(selectedCount: min(window.count, maxLimit), entropy: normalizedEntropy, margin: margin)
    }
}
