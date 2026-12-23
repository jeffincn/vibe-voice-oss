import Foundation
import Testing
@testable import VibeVoicePinyin

private final class StubSemanticBackend: SemanticAssociationBackend, @unchecked Sendable {
    let lock = NSLock()
    var callCount = 0
    var delaySeconds: TimeInterval
    var results: [AsyncSemanticCandidate]
    var isAvailable: Bool

    init(
        results: [AsyncSemanticCandidate],
        delaySeconds: TimeInterval = 0,
        isAvailable: Bool = true
    ) {
        self.results = results
        self.delaySeconds = delaySeconds
        self.isAvailable = isAvailable
    }

    func predict(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate] {
        lock.lock()
        callCount += 1
        let delay = delaySeconds
        let out = results
        lock.unlock()
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }
        return out
    }

    var calls: Int {
        lock.lock(); defer { lock.unlock() }
        return callCount
    }
}

private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = start
    }

    func now() -> Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }
}

struct AsyncSemanticAssociationProviderTests {
    @Test func preferenceDefaultsOnAndToggles() throws {
        let suite = "linghan.l3.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(AssociationPreferences.isAsyncSemanticEnabled(defaults: defaults) == true)
        AssociationPreferences.setAsyncSemanticEnabled(false, defaults: defaults)
        #expect(AssociationPreferences.isAsyncSemanticEnabled(defaults: defaults) == false)
        AssociationPreferences.setAsyncSemanticEnabled(true, defaults: defaults)
        #expect(AssociationPreferences.isAsyncSemanticEnabled(defaults: defaults) == true)
    }

    @Test func cacheHitsExpiresAndResets() async {
        let clock = ClockBox()
        let backend = StubSemanticBackend(results: [
            AsyncSemanticCandidate(text: "方案", confidence: 0.82, source: "stub")
        ])
        let provider = CachingAsyncSemanticProvider(
            backend: backend,
            maxEntries: 8,
            ttl: 10,
            now: { clock.now() }
        )
        let req = AsyncSemanticRequest(trigger: "优化", contextTail: "我们需要优化性能")

        #expect(provider.cachedCandidates(for: req).isEmpty)

        let first: [AsyncSemanticCandidate] = await withCheckedContinuation { cont in
            provider.prefetch(request: req) { cont.resume(returning: $0) }
        }
        #expect(first.map(\.text) == ["方案"])
        #expect(backend.calls == 1)

        // Cached read must hit without invoking backend again.
        #expect(provider.cachedCandidates(for: req).map(\.text) == ["方案"])
        #expect(backend.calls == 1)

        // After TTL expires, cachedCandidates returns empty.
        clock.advance(by: 11)
        #expect(provider.cachedCandidates(for: req).isEmpty)

        let second: [AsyncSemanticCandidate] = await withCheckedContinuation { cont in
            provider.prefetch(request: req) { cont.resume(returning: $0) }
        }
        #expect(second.map(\.text) == ["方案"])
        #expect(backend.calls == 2)

        // reset() clears cache immediately.
        provider.reset()
        #expect(provider.cachedCandidates(for: req).isEmpty)
    }

    @Test func deduplicatesConcurrentInFlightRequests() async {
        let backend = StubSemanticBackend(
            results: [AsyncSemanticCandidate(text: "接口", confidence: 0.78, source: "stub")],
            delaySeconds: 0.05
        )
        let provider = CachingAsyncSemanticProvider(backend: backend)
        let req = AsyncSemanticRequest(trigger: "开发", contextTail: "后端服务开发", timeoutMs: 500)

        let results = await withTaskGroup(of: [AsyncSemanticCandidate].self) { group in
            for _ in 0..<3 {
                group.addTask {
                    await withCheckedContinuation { cont in
                        provider.prefetch(request: req) { cont.resume(returning: $0) }
                    }
                }
            }
            var collected: [[AsyncSemanticCandidate]] = []
            for await r in group { collected.append(r) }
            return collected
        }

        #expect(results.count == 3)
        #expect(results.allSatisfy { $0.map(\.text) == ["接口"] })
        #expect(backend.calls == 1)
    }

    @Test func contextualBackendFiltersEmptyAndProducesBoundedResults() {
        let backend = ContextualSemanticAssociationBackend()
        #expect(backend.predict(for: AsyncSemanticRequest(trigger: "")).isEmpty)
        #expect(backend.predict(for: AsyncSemanticRequest(trigger: "abc")).isEmpty)

        guard backend.isAvailable else { return }
        let hits = backend.predict(for: AsyncSemanticRequest(
            trigger: "攀登",
            contextTail: "周末我们计划一起户外攀登",
            scene: .general
        ))
        #expect(hits.count <= ContextualSemanticAssociationBackend.maxResults)
        #expect(!hits.contains(where: { $0.text == "攀登" }))
        #expect(hits.allSatisfy { $0.confidence >= 0.35 && $0.confidence <= 0.92 })
    }

    @Test func predictorIntegratesAsyncSemanticCandidates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linghan-l3-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "linghan.l3.pred.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let vocab = PersonalVocabulary(directory: dir, defaults: defaults)
        let lexicon = PinyinLexicon()
        let predictor = AssociationPredictor()

        let asyncHit = AsyncSemanticCandidate(text: "远方", confidence: 0.88, source: "l3_embedding")
        let diag = predictor.predictWithDiagnostics(
            after: "走向",
            context: "我想走向更广阔的远方",
            lexicon: lexicon,
            vocabulary: vocab,
            asyncCandidates: [asyncHit]
        )
        #expect(diag.candidates.contains(where: { $0.text == "远方" }))
    }
}
