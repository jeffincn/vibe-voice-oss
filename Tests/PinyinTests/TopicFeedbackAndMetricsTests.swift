import Foundation
import Testing
@testable import VibeVoicePinyin

private final class TopicStubBackend: SemanticAssociationBackend, @unchecked Sendable {
    let candidates: [AsyncSemanticCandidate]
    let topicVector: [Float]
    let delaySeconds: TimeInterval

    init(
        candidates: [AsyncSemanticCandidate],
        topicVector: [Float],
        delaySeconds: TimeInterval = 0
    ) {
        self.candidates = candidates
        self.topicVector = topicVector
        self.delaySeconds = delaySeconds
    }

    var isAvailable: Bool { true }

    func predict(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate] {
        candidates
    }

    func predictWithTopic(for request: AsyncSemanticRequest) -> AsyncSemanticPrediction {
        if delaySeconds > 0 {
            Thread.sleep(forTimeInterval: delaySeconds)
        }
        return AsyncSemanticPrediction(candidates: candidates, topicVector: topicVector)
    }
}

private final class TopicCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    var events: [([Float], AppSceneBucket)] = []

    func append(_ vector: [Float], scene: AppSceneBucket) {
        lock.lock()
        events.append((vector, scene))
        lock.unlock()
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return events.count
    }
}

struct TopicFeedbackAndMetricsTests {
    @Test func neuralTopicEMAIsSceneIsolatedAndExpiresOnIdle() {
        let tracker = AssociationTopicTracker(embedding: nil)
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        tracker.ingestTopicVector([1, 0, 0, 0], scene: .ideTerminal, alpha: 0.5, now: start)
        tracker.ingestTopicVector([0, 1, 0, 0], scene: .messaging, alpha: 0.5, now: start)

        // Scene isolation: IDE vector must not pollute messaging vector.
        #expect(tracker.neuralSimilarity(with: [1, 0, 0, 0], scene: .ideTerminal, now: start) > 0.99)
        #expect(tracker.neuralSimilarity(with: [1, 0, 0, 0], scene: .messaging, now: start) < 0.01)

        // EMA smoothing on IDE scene moves halfway toward [0, 1, 0, 0] and stays L2-normalized.
        tracker.ingestTopicVector([0, 1, 0, 0], scene: .ideTerminal, alpha: 0.5, now: start.addingTimeInterval(5))
        let ideVec = tracker.neuralTopicVector(for: .ideTerminal, now: start.addingTimeInterval(5))
        #expect(ideVec != nil)
        if let ideVec {
            let norm = sqrt(ideVec.reduce(0.0) { $0 + $1 * $1 })
            #expect(abs(norm - 1.0) < 1e-6)
            #expect(ideVec[0] > 0.65 && ideVec[1] > 0.65)
        }

        // Idle expiry after >10 minutes.
        #expect(tracker.neuralTopicVector(for: .ideTerminal, now: start.addingTimeInterval(700)) == nil)
    }

    @Test func asyncProviderForwardsTopicVectorOnlyWhenNotTimedOut() async {
        let capture = TopicCaptureBox()
        let fastBackend = TopicStubBackend(
            candidates: [AsyncSemanticCandidate(text: "接口", confidence: 0.85, source: "l3_tiny_lm_2a")],
            topicVector: [0.3, 0.4, 0.0, 0.0]
        )
        let fastProvider = CachingAsyncSemanticProvider(
            backend: fastBackend,
            onTopicVector: { vec, scene in capture.append(vec, scene: scene) }
        )

        let req = AsyncSemanticRequest(trigger: "开发", scene: .ideTerminal, timeoutMs: 300)
        let hits: [AsyncSemanticCandidate] = await withCheckedContinuation { cont in
            fastProvider.prefetch(request: req) { cont.resume(returning: $0) }
        }
        #expect(hits.map(\.text) == ["接口"])
        #expect(capture.count == 1)

        // Timed-out request must NOT emit topic feedback.
        let timeoutCapture = TopicCaptureBox()
        let slowBackend = TopicStubBackend(
            candidates: [AsyncSemanticCandidate(text: "超时", confidence: 0.9, source: "l3_tiny_lm_2a")],
            topicVector: [1, 0, 0, 0],
            delaySeconds: 0.15
        )
        let slowProvider = CachingAsyncSemanticProvider(
            backend: slowBackend,
            onTopicVector: { vec, scene in timeoutCapture.append(vec, scene: scene) }
        )
        let slowReq = AsyncSemanticRequest(trigger: "开发", scene: .messaging, timeoutMs: 20)
        slowProvider.prefetch(request: slowReq) { _ in }
        try? await Task.sleep(for: .milliseconds(250))
        #expect(timeoutCapture.count == 0)
    }

    @Test func metricsComputesAnnoyanceRateAndPersists() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fileURL = dir.appendingPathComponent("metrics.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let metrics = AssociationMetrics(storageURL: fileURL)
        metrics.recordImpression(scene: .ideTerminal, source: .l1L2)
        metrics.recordImpression(scene: .ideTerminal, source: .l1L2)
        metrics.promoteImpressionSource(scene: .ideTerminal, from: .l1L2, to: .l32A)
        metrics.recordSkipAndContinue(scene: .ideTerminal, source: .l32A)
        metrics.recordSelection(scene: .ideTerminal, source: .l1L2)
        metrics.flush()

        let reloaded = AssociationMetrics(storageURL: fileURL)
        let l1 = reloaded.stats(scene: .ideTerminal, source: .l1L2)
        let l3 = reloaded.stats(scene: .ideTerminal, source: .l32A)
        #expect(l1.impressions == 1)
        #expect(l1.selected == 1)
        #expect(l1.invalidAnnoyanceRate == 0)
        #expect(l3.impressions == 1)
        #expect(l3.skippedAndContinued == 1)
        #expect(l3.invalidAnnoyanceRate == 1.0)
        #expect(reloaded.overallStats().invalidAnnoyanceRate == 0.5)
    }
}
