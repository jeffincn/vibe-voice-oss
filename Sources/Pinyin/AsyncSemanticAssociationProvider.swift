import Foundation
import NaturalLanguage

/// A candidate produced asynchronously off the IMK keystroke thread (Stage 3:
/// e.g. on-device semantic neighbor expansion, a compact distilled Core ML LM,
/// or an XPC/app-side 0.5B 4-bit model).
public struct AsyncSemanticCandidate: Equatable, Sendable {
    public let text: String
    /// Normalized confidence in [0, 1].
    public let confidence: Double
    public let source: String
    public let isBilingual: Bool

    public init(
        text: String,
        confidence: Double,
        source: String = "async_semantic",
        isBilingual: Bool = false
    ) {
        self.text = text
        self.confidence = min(1.0, max(0.0, confidence))
        self.source = source
        self.isBilingual = isBilingual
    }
}

/// Request envelope passed to an out-of-process or background semantic
/// association provider. Implementations must respect `timeoutMs` and never
/// block the IMK synchronous fast path.
public struct AsyncSemanticRequest: Equatable, Sendable {
    public let trigger: String
    public let previousWord: String
    public let contextTail: String
    public let scene: AppSceneBucket
    public let allowBilingual: Bool
    public let timeoutMs: Int

    public init(
        trigger: String,
        previousWord: String = "",
        contextTail: String = "",
        scene: AppSceneBucket = .general,
        allowBilingual: Bool = false,
        timeoutMs: Int = 180
    ) {
        self.trigger = trigger
        self.previousWord = previousWord
        self.contextTail = String(contextTail.suffix(256))
        self.scene = scene
        self.allowBilingual = allowBilingual
        self.timeoutMs = max(10, timeoutMs)
    }
}

/// Stage 3 protocol reserving a zero-blocking seam for asynchronous semantic
/// slow-path providers (on-device embedding expansion, Scheme 2A distilled
/// Core ML LM, or Scheme 2B XPC 0.5B). When unavailable or timed out, IMK falls
/// back seamlessly to L1 + L2.
public protocol AsyncSemanticAssociationProvider: AnyObject, Sendable {
    var isAvailable: Bool { get }
    func cachedCandidates(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate]
    func prefetch(
        request: AsyncSemanticRequest,
        completion: @escaping @Sendable ([AsyncSemanticCandidate]) -> Void
    )
    func reset()
}

public extension AsyncSemanticAssociationProvider {
    func reset() {}
}

/// Combined Stage 3 prediction carrying both ranked candidates and an optional
/// 64-dim neural topic vector (e.g. from Scheme 2A `TinyAssociationLM`) so
/// `CachingAsyncSemanticProvider` can feed non-timed-out context back into
/// `AssociationTopicTracker`.
public struct AsyncSemanticPrediction: Equatable, Sendable {
    public let candidates: [AsyncSemanticCandidate]
    public let topicVector: [Float]?

    public init(candidates: [AsyncSemanticCandidate], topicVector: [Float]? = nil) {
        self.candidates = candidates
        self.topicVector = topicVector
    }
}

/// Pluggable synchronous worker executed off the IMK keystroke thread by
/// `CachingAsyncSemanticProvider`. Future distilled Core ML or XPC 0.5B
/// engines only need to conform to this protocol.
public protocol SemanticAssociationBackend: AnyObject, Sendable {
    var isAvailable: Bool { get }
    func predict(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate]
    func predictWithTopic(for request: AsyncSemanticRequest) -> AsyncSemanticPrediction
}

public extension SemanticAssociationBackend {
    func predictWithTopic(for request: AsyncSemanticRequest) -> AsyncSemanticPrediction {
        AsyncSemanticPrediction(candidates: predict(for: request), topicVector: nil)
    }
}

/// Default zero-overhead implementation used when no L3 provider is active.
public final class NoOpAsyncSemanticProvider: AsyncSemanticAssociationProvider, Sendable {
    public static let shared = NoOpAsyncSemanticProvider()
    public var isAvailable: Bool { false }

    public init() {}

    public func cachedCandidates(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate] {
        []
    }

    public func prefetch(
        request: AsyncSemanticRequest,
        completion: @escaping @Sendable ([AsyncSemanticCandidate]) -> Void
    ) {
        completion([])
    }
}

/// Thread-safe, LRU-bounded, TTL-cached Stage 3 async semantic provider.
///
/// Guarantees:
/// - `cachedCandidates(for:)` is an O(1) dictionary lookup (never blocks IMK).
/// - Duplicate in-flight requests share a single background evaluation.
/// - `timeoutMs` caps callback latency; late completions are dropped.
/// - `reset()` clears cached semantic suggestions and invalidates in-flight work.
public final class CachingAsyncSemanticProvider: AsyncSemanticAssociationProvider, @unchecked Sendable {
    private struct CacheKey: Hashable, Sendable {
        let trigger: String
        let previousWord: String
        let contextSignature: String
        let scene: AppSceneBucket
        let allowBilingual: Bool

        init(request: AsyncSemanticRequest) {
            self.trigger = request.trigger
            self.previousWord = request.previousWord
            self.contextSignature = String(request.contextTail.suffix(48))
            self.scene = request.scene
            self.allowBilingual = request.allowBilingual
        }
    }

    private struct CacheEntry {
        let candidates: [AsyncSemanticCandidate]
        let topicVector: [Float]?
        let expiresAt: Date
        var lastAccess: UInt64
    }

    private let backend: SemanticAssociationBackend
    private let queue: DispatchQueue
    private let maxEntries: Int
    private let maxPendingJobs: Int
    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private let onTopicVector: (@Sendable ([Float], AppSceneBucket) -> Void)?

    private let lock = NSLock()
    private var cache: [CacheKey: CacheEntry] = [:]
    private var accessCounter: UInt64 = 0
    private var epoch: UInt64 = 0
    private var pendingJobCount = 0
    private var inFlight: [CacheKey: [@Sendable ([AsyncSemanticCandidate]) -> Void]] = [:]
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    public var isAvailable: Bool { backend.isAvailable }

    public init(
        backend: SemanticAssociationBackend,
        maxEntries: Int = 256,
        maxPendingJobs: Int = 4,
        ttl: TimeInterval = 30,
        queueLabel: String = "app.vibevoice.oss.pinyin.l3-semantic",
        now: @escaping @Sendable () -> Date = Date.init,
        onTopicVector: (@Sendable ([Float], AppSceneBucket) -> Void)? = nil
    ) {
        self.backend = backend
        self.maxEntries = max(8, maxEntries)
        self.maxPendingJobs = max(1, maxPendingJobs)
        self.ttl = max(1, ttl)
        self.queue = DispatchQueue(label: queueLabel, qos: .userInitiated)
        self.now = now
        self.onTopicVector = onTopicVector

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.reset()
        }
        source.resume()
        self.memoryPressureSource = source
    }

    deinit {
        memoryPressureSource?.cancel()
    }

    public func cachedCandidates(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate] {
        guard backend.isAvailable, !request.trigger.isEmpty else { return [] }
        let key = CacheKey(request: request)
        let current = now()
        lock.lock()
        guard var entry = cache[key] else {
            lock.unlock()
            return []
        }
        if entry.expiresAt <= current {
            cache.removeValue(forKey: key)
            lock.unlock()
            return []
        }
        accessCounter &+= 1
        entry.lastAccess = accessCounter
        cache[key] = entry
        let topicVec = entry.topicVector
        let out = entry.candidates
        lock.unlock()
        if let topicVec, !topicVec.isEmpty {
            onTopicVector?(topicVec, request.scene)
        }
        return out
    }

    public func prefetch(
        request: AsyncSemanticRequest,
        completion: @escaping @Sendable ([AsyncSemanticCandidate]) -> Void
    ) {
        guard backend.isAvailable, !request.trigger.isEmpty else {
            completion([])
            return
        }
        let key = CacheKey(request: request)
        let current = now()

        lock.lock()
        if var entry = cache[key] {
            if entry.expiresAt > current {
                accessCounter &+= 1
                entry.lastAccess = accessCounter
                cache[key] = entry
                let cached = entry.candidates
                lock.unlock()
                completion(cached)
                return
            } else {
                cache.removeValue(forKey: key)
            }
        }
        if var waiters = inFlight[key] {
            waiters.append(completion)
            inFlight[key] = waiters
            lock.unlock()
            return
        }
        if pendingJobCount >= maxPendingJobs {
            lock.unlock()
            completion([])
            return
        }
        inFlight[key] = [completion]
        pendingJobCount += 1
        let startEpoch = epoch
        lock.unlock()

        let timeoutSeconds = Double(request.timeoutMs) / 1000.0
        let deadline = current.addingTimeInterval(timeoutSeconds)

        queue.async { [weak self] in
            guard let self else { return }
            let startedAt = self.now()
            if startedAt > deadline {
                self.lock.lock()
                self.pendingJobCount = max(0, self.pendingJobCount - 1)
                self.inFlight.removeValue(forKey: key)
                self.lock.unlock()
                return
            }

            let prediction = autoreleasepool {
                self.backend.predictWithTopic(for: request)
            }
            let results = prediction.candidates
            let topicVec = prediction.topicVector
            let finishedAt = self.now()

            self.lock.lock()
            self.pendingJobCount = max(0, self.pendingJobCount - 1)
            let waiters = self.inFlight.removeValue(forKey: key) ?? []
            let validEpoch = (self.epoch == startEpoch)
            if validEpoch {
                self.insertLocked(
                    key: key,
                    candidates: results,
                    topicVector: topicVec,
                    now: finishedAt
                )
            }
            self.lock.unlock()

            guard validEpoch, finishedAt <= deadline else { return }
            if let topicVec, !topicVec.isEmpty {
                self.onTopicVector?(topicVec, request.scene)
            }
            for waiter in waiters {
                waiter(results)
            }
        }
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll(keepingCapacity: false)
        inFlight.removeAll(keepingCapacity: false)
        epoch &+= 1
    }

    private func insertLocked(
        key: CacheKey,
        candidates: [AsyncSemanticCandidate],
        topicVector: [Float]?,
        now: Date
    ) {
        accessCounter &+= 1
        cache[key] = CacheEntry(
            candidates: candidates,
            topicVector: topicVector,
            expiresAt: now.addingTimeInterval(ttl),
            lastAccess: accessCounter
        )
        guard cache.count > maxEntries else { return }
        if let oldestKey = cache.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
            cache.removeValue(forKey: oldestKey)
        }
    }
}

/// On-device Stage 3 semantic backend powered by Apple `NLEmbedding` and
/// verified against `MmapNgramStore`.
///
/// Expands semantic neighbors around the committed trigger and recent context
/// anchors off the IMK keystroke thread, complementing L1's direct N-gram edges
/// without requiring any extra model download.
public final class ContextualSemanticAssociationBackend: SemanticAssociationBackend, @unchecked Sendable {
    public static let sourceTag = "l3_embedding"
    public static let maxResults = 6
    private static let maxNeighborsPerAnchor = 10
    private static let maxContextAnchors = 3

    private let embedding: NLEmbedding?
    private let ngramStore: MmapNgramStore
    private let lock = NSLock()

    public var isAvailable: Bool { embedding != nil }

    public init(
        embedding: NLEmbedding? = NLEmbedding.wordEmbedding(for: .simplifiedChinese),
        ngramStore: MmapNgramStore = .shared
    ) {
        self.embedding = embedding
        self.ngramStore = ngramStore
    }

    public func predict(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate] {
        guard let embedding else { return [] }
        let trigger = request.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trigger.isEmpty, trigger.allSatisfy(SemanticSourceCleaner.isHan) else {
            return []
        }

        let anchors = Self.extractAnchors(
            trigger: trigger,
            previousWord: request.previousWord,
            contextTail: request.contextTail,
            limit: Self.maxContextAnchors
        )
        guard !anchors.isEmpty else { return [] }

        var candidateScores: [String: Double] = [:]
        var blocked = Set<String>([trigger])
        if !request.previousWord.isEmpty {
            blocked.insert(request.previousWord)
        }

        // `NLEmbedding` neighbor queries are not guaranteed re-entrant across threads.
        lock.lock()
        for (anchor, weight) in anchors {
            let neighbors = embedding.neighbors(for: anchor, maximumCount: Self.maxNeighborsPerAnchor)
            for (word, distance) in neighbors {
                let candidate = word.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !blocked.contains(candidate),
                      candidate.count >= 2,
                      candidate.count <= 4,
                      candidate.allSatisfy(SemanticSourceCleaner.isHan),
                      !SemanticSourceCleaner.isStopword(candidate),
                      !SemanticSourceCleaner.isSentenceEndingParticle(candidate) else {
                    continue
                }
                // `NLEmbedding` cosine distance is typically in [0, 2]; convert to similarity.
                let similarity = max(0.0, min(1.0, 1.0 - distance * 0.5))
                guard similarity >= 0.45 else { continue }
                let weighted = similarity * weight
                if let existing = candidateScores[candidate] {
                    candidateScores[candidate] = min(1.0, existing + weighted * 0.35)
                } else {
                    candidateScores[candidate] = weighted
                }
            }
        }
        lock.unlock()

        guard !candidateScores.isEmpty else { return [] }

        var scored: [AsyncSemanticCandidate] = []
        scored.reserveCapacity(min(candidateScores.count, Self.maxResults * 2))

        for (word, rawSim) in candidateScores {
            var confidence = rawSim
            if ngramStore.isReady {
                guard let info = ngramStore.wordInfo(for: word) else { continue }
                if info.isFunctionWord || info.isSentenceEnding { continue }
                // Mildly prefer natural high-frequency modern Chinese vocabulary.
                let freqBoost = max(-0.15, min(0.15, (info.unigramLogProb + 4.5) * 0.06))
                confidence = min(0.92, max(0.0, confidence + freqBoost))
            } else {
                confidence = min(0.85, confidence)
            }
            guard confidence >= 0.35 else { continue }
            scored.append(AsyncSemanticCandidate(
                text: word,
                confidence: confidence,
                source: Self.sourceTag,
                isBilingual: false
            ))
        }

        scored.sort { lhs, rhs in
            if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
            return lhs.text < rhs.text
        }
        return Array(scored.prefix(Self.maxResults))
    }

    private static func extractAnchors(
        trigger: String,
        previousWord: String,
        contextTail: String,
        limit: Int
    ) -> [(word: String, weight: Double)] {
        var result: [(String, Double)] = []
        var seen = Set<String>()

        if trigger.count >= 2, seen.insert(trigger).inserted {
            result.append((trigger, 1.0))
        }
        let prev = previousWord.trimmingCharacters(in: .whitespacesAndNewlines)
        if prev.count >= 2,
           prev.allSatisfy(SemanticSourceCleaner.isHan),
           seen.insert(prev).inserted {
            result.append((prev, 0.72))
        }
        if result.count < limit, !contextTail.isEmpty {
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.setLanguage(.simplifiedChinese)
            tokenizer.string = contextTail
            for range in tokenizer.tokens(for: contextTail.startIndex..<contextTail.endIndex).reversed() {
                let token = String(contextTail[range])
                guard token.count >= 2,
                      token.count <= 4,
                      token.allSatisfy(SemanticSourceCleaner.isHan),
                      seen.insert(token).inserted else { continue }
                result.append((token, 0.55))
                if result.count >= limit { break }
            }
        }
        return Array(result.prefix(limit))
    }
}
