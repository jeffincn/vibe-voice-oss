import Foundation
import Testing
@testable import VibeVoicePinyin

struct AssociationBenchmarkTests {
    private struct EvalCase: Decodable {
        let id: String
        let category: String
        let trigger: String
        let context: String?
        let previousWord: String?
        let bundleIdentifier: String?
        let singleNoiseTyped: String?
        let expected: [String]?
        let forbidden: [String]?
        let expectEmpty: Bool?
    }

    private struct CategorySummary: Encodable {
        let count: Int
        let hitAt5: Double
        let mrrAt3: Double
        let avgOutputCount: Double
    }

    private struct Report: Encodable {
        let totalCases: Int
        let mrrAt3: Double
        let recallAt5: Double
        let estimatedKSR: Double
        let badCaseViolations: Int
        let negativeSuppressionAccuracy: Double
        let invalidIntrusionRate: Double
        let offlineProxyAnnoyanceRate: Double
        let latencyP50Ms: Double
        let latencyP95Ms: Double
        let latencyP99Ms: Double
        let byCategory: [String: CategorySummary]
        let failures: [String]
    }

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test func benchmarkSuiteMeetsStage1Targets() throws {
        let root = Self.repoRoot()
        let fixturePath = ProcessInfo.processInfo.environment["LINGHAN_ASSOC_BENCH_FIXTURE"]
            ?? root.appendingPathComponent("Tests/Fixtures/association_eval.jsonl").path
        let raw = try String(contentsOfFile: fixturePath, encoding: .utf8)
        let decoder = JSONDecoder()
        let cases: [EvalCase] = try raw
            .split(separator: "\n")
            .compactMap { line in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
                return try decoder.decode(EvalCase.self, from: Data(trimmed.utf8))
            }
        #expect(!cases.isEmpty)

        let predictor = AssociationPredictor()
        predictor.loadSynchronously(from: root.appendingPathComponent("Resources/InputMethod/Lexicon/associations.tsv"))
        let ngram = MmapNgramStore()
        #expect(ngram.loadSynchronously(from: root.appendingPathComponent("Resources/InputMethod/Lexicon/associations.ngram.bin")))
        let lexicon = PinyinLexicon()
        lexicon.loadSynchronously(
            from: root.appendingPathComponent("Resources/InputMethod/RimeData/pinyin_simp.dict.yaml"),
            includeSharedCorrections: false
        )
        let ranker = CoreMLAssociationRanker(
            modelURL: root.appendingPathComponent("Resources/InputMethod/AssociationRanker/VibeAssociationRanker.mlmodelc")
        )
        #expect(ranker.isCoreMLActive)
        let topicTracker = AssociationTopicTracker()

        // Ensure bilingual IDE toggle is on during benchmark.
        let suite = "linghan.bench.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let vocabDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vocab = PersonalVocabulary(directory: vocabDir, defaults: defaults)
        defer {
            vocab.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: vocabDir)
        }

        // Warm-up
        topicTracker.ingestContext("周末户外登山")
        let warmup = predictor.predictWithDiagnostics(
            after: "攀登",
            context: "周末户外登山",
            lexicon: lexicon,
            vocabulary: vocab,
            ngramStore: ngram,
            topicTracker: topicTracker,
            ranker: ranker
        )
        #expect(warmup.usedCoreMLRanker)
        topicTracker.reset()

        var badCaseViolations = 0
        var positiveCount = 0
        var mrrSum = 0.0
        var recall5Hits = 0
        var proxyAnnoyanceCount = 0
        var ksrSaved = 0.0
        var ksrPossible = 0.0
        var negCount = 0
        var negCorrect = 0
        var latencies: [Double] = []
        var failures: [String] = []
        var catBuckets: [String: (n: Int, hit5: Int, mrr: Double, outSum: Int)] = [:]

        for c in cases {
            if let noise = c.singleNoiseTyped, !noise.isEmpty {
                vocab.clear()
                vocab.accept(noise, code: "noise", previous: c.trigger)
                vocab.flush()
            } else {
                vocab.clear()
            }

            topicTracker.reset()
            if let ctx = c.context, !ctx.isEmpty {
                topicTracker.ingestContext(ctx)
            }
            let diag = predictor.predictWithDiagnostics(
                after: c.trigger,
                context: c.context ?? "",
                previousWord: c.previousWord ?? "",
                bundleIdentifier: c.bundleIdentifier,
                lexicon: lexicon,
                vocabulary: vocab,
                ngramStore: ngram,
                topicTracker: topicTracker,
                ranker: ranker
            )
            latencies.append(diag.latencyMs)
            let texts = diag.candidates.map(\.text)

            let current = catBuckets[c.category] ?? (0, 0, 0.0, 0)
            var nextHit = current.hit5
            var nextMrr = current.mrr

            if let forbidden = c.forbidden {
                for bad in forbidden where texts.contains(bad) {
                    badCaseViolations += 1
                    failures.append("[\(c.id)] forbidden '\(bad)' leaked in \(texts)")
                }
            }

            if c.expectEmpty == true {
                negCount += 1
                if texts.isEmpty {
                    negCorrect += 1
                } else {
                    failures.append("[\(c.id)] expected empty, got \(texts)")
                }
            } else if let expected = c.expected, !expected.isEmpty {
                positiveCount += 1
                let expectedSet = Set(expected)
                let top5 = Array(texts.prefix(5))
                if top5.contains(where: { expectedSet.contains($0) }) {
                    recall5Hits += 1
                    nextHit += 1
                    // Estimate KSR: ~2.5 keystrokes saved per character vs 1 digit press.
                    if let matched = top5.first(where: { expectedSet.contains($0) }) {
                        let typingCost = Double(max(2, matched.count * 3))
                        ksrSaved += max(0.0, typingCost - 1.0)
                        ksrPossible += typingCost
                    }
                } else {
                    if !top5.isEmpty {
                        proxyAnnoyanceCount += 1
                    }
                    failures.append("[\(c.id)] expected one of \(expected), got \(top5)")
                    ksrPossible += 6.0
                }
                if let rankIdx = texts.prefix(3).firstIndex(where: { expectedSet.contains($0) }) {
                    let rr = 1.0 / Double(rankIdx + 1)
                    mrrSum += rr
                    nextMrr += rr
                }
            }

            catBuckets[c.category] = (current.n + 1, nextHit, nextMrr, current.outSum + texts.count)
        }

        latencies.sort()
        func percentile(_ p: Double) -> Double {
            guard !latencies.isEmpty else { return 0 }
            let idx = min(latencies.count - 1, Int((Double(latencies.count - 1) * p).rounded()))
            return latencies[idx]
        }

        let mrrAt3 = positiveCount > 0 ? mrrSum / Double(positiveCount) : 1.0
        let recallAt5 = positiveCount > 0 ? Double(recall5Hits) / Double(positiveCount) : 1.0
        let negAcc = negCount > 0 ? Double(negCorrect) / Double(negCount) : 1.0
        let intrusionRate = 1.0 - negAcc
        let offlineProxyAnnoyanceRate = positiveCount > 0 ? Double(proxyAnnoyanceCount) / Double(positiveCount) : 0.0
        let estimatedKSR = ksrPossible > 0 ? ksrSaved / ksrPossible : 0.0

        var byCategory: [String: CategorySummary] = [:]
        for (cat, st) in catBuckets {
            byCategory[cat] = CategorySummary(
                count: st.n,
                hitAt5: st.n > 0 ? Double(st.hit5) / Double(st.n) : 0,
                mrrAt3: st.n > 0 ? st.mrr / Double(st.n) : 0,
                avgOutputCount: st.n > 0 ? Double(st.outSum) / Double(st.n) : 0
            )
        }

        let report = Report(
            totalCases: cases.count,
            mrrAt3: mrrAt3,
            recallAt5: recallAt5,
            estimatedKSR: estimatedKSR,
            badCaseViolations: badCaseViolations,
            negativeSuppressionAccuracy: negAcc,
            invalidIntrusionRate: intrusionRate,
            offlineProxyAnnoyanceRate: offlineProxyAnnoyanceRate,
            latencyP50Ms: percentile(0.50),
            latencyP95Ms: percentile(0.95),
            latencyP99Ms: percentile(0.99),
            byCategory: byCategory,
            failures: failures
        )

        if let outPath = ProcessInfo.processInfo.environment["LINGHAN_ASSOC_BENCH_OUT"], !outPath.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            try data.write(to: URL(fileURLWithPath: outPath))
        }

        #expect(badCaseViolations == 0)
        #expect(negAcc >= 0.90)
        #expect(mrrAt3 >= 0.75)
        #expect(recallAt5 >= 0.88)
        #expect(report.latencyP95Ms < 5.0)
        #expect(report.latencyP99Ms < 15.0)
    }
}
