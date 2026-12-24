import Accelerate
import Foundation
import NaturalLanguage

/// Session-scoped, incremental sliding-window topic tracker powered by Apple's
/// on-device `NLEmbedding`.
///
/// Unlike `WritingContext` (which re-tokenizes the whole document window on
/// every composition), `AssociationTopicTracker` caches normalized word vectors,
/// keeps up to 12 recent content anchors plus an exponential moving-average
/// topic centroid, and skips redundant re-ingestion when context is unchanged.
public final class AssociationTopicTracker: @unchecked Sendable {
    private static let maxAnchors = 12
    private static let maxVectorCache = 512
    private static let emaAlpha = 0.25
    private static let contextTailLimit = 256
    private static let neuralIdleExpirySeconds: TimeInterval = 600

    private struct NeuralTopicState {
        var centroid: [Double]
        var updatedAt: Date
    }

    private let lock = NSLock()
    private let embedding: NLEmbedding?
    private var vectorCache: [String: [Double]] = [:]
    private var anchors: [[Double]] = []
    private var emaCentroid: [Double] = []
    private var neuralTopicByScene: [AppSceneBucket: NeuralTopicState] = [:]
    private var activeScene: AppSceneBucket = .general
    private var lastContextKey = ""
    private var lastBundleID = ""

    public init(embedding: NLEmbedding? = NLEmbedding.wordEmbedding(for: .simplifiedChinese)) {
        self.embedding = embedding
    }

    public var hasTopicContext: Bool {
        lock.lock(); defer { lock.unlock() }
        return !anchors.isEmpty || !emaCentroid.isEmpty
    }

    public var hasNeuralTopicContext: Bool {
        lock.lock(); defer { lock.unlock() }
        return neuralTopicByScene[activeScene] != nil
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        anchors.removeAll(keepingCapacity: true)
        emaCentroid.removeAll(keepingCapacity: true)
        neuralTopicByScene.removeAll(keepingCapacity: true)
        lastContextKey = ""
        lastBundleID = ""
    }

    /// Reset topic state automatically when the active host app changes so
    /// cross-app context never bleeds between IDE, chat, and document windows.
    public func switchHostApp(_ bundleIdentifier: String?) {
        let key = bundleIdentifier ?? ""
        let scene = AppSceneBucket.classify(bundleIdentifier: bundleIdentifier)
        lock.lock(); defer { lock.unlock() }
        if !lastBundleID.isEmpty, lastBundleID != key {
            anchors.removeAll(keepingCapacity: true)
            emaCentroid.removeAll(keepingCapacity: true)
            lastContextKey = ""
        }
        activeScene = scene
        lastBundleID = key
    }

    /// Smoothly fold a Scheme 2A `topicVector` (64-dim) into the scene-bucketed
    /// neural EMA centroid without touching the `NLEmbedding` anchor space.
    /// Long pauses (>10 min) automatically reset the bucket before ingesting.
    public func ingestTopicVector(
        _ vector: [Float],
        scene: AppSceneBucket? = nil,
        alpha: Double = 0.25,
        now: Date = Date()
    ) {
        guard !vector.isEmpty else { return }
        let doubles = vector.map(Double.init)
        let norm = sqrt(vDSP.dot(doubles, doubles))
        guard norm > 0, norm.isFinite else { return }
        let unit = vDSP.divide(doubles, norm)
        let clampedAlpha = min(1.0, max(0.05, alpha))

        lock.lock(); defer { lock.unlock() }
        let bucket = scene ?? activeScene
        if let existing = neuralTopicByScene[bucket],
           existing.centroid.count == unit.count,
           now.timeIntervalSince(existing.updatedAt) <= Self.neuralIdleExpirySeconds {
            let oneMinus = 1.0 - clampedAlpha
            var updated = [Double](repeating: 0.0, count: unit.count)
            for i in 0..<unit.count {
                updated[i] = oneMinus * existing.centroid[i] + clampedAlpha * unit[i]
            }
            let updatedNorm = sqrt(vDSP.dot(updated, updated))
            if updatedNorm > 0, updatedNorm.isFinite {
                neuralTopicByScene[bucket] = NeuralTopicState(
                    centroid: vDSP.divide(updated, updatedNorm),
                    updatedAt: now
                )
                return
            }
        }
        neuralTopicByScene[bucket] = NeuralTopicState(centroid: unit, updatedAt: now)
    }

    /// Returns the L2-normalized Scheme 2A neural topic vector for `scene`,
    /// or `nil` if empty/expired.
    public func neuralTopicVector(for scene: AppSceneBucket? = nil, now: Date = Date()) -> [Double]? {
        lock.lock(); defer { lock.unlock() }
        let bucket = scene ?? activeScene
        guard let state = neuralTopicByScene[bucket] else { return nil }
        if now.timeIntervalSince(state.updatedAt) > Self.neuralIdleExpirySeconds {
            neuralTopicByScene.removeValue(forKey: bucket)
            return nil
        }
        return state.centroid
    }

    /// Cosine similarity in [0, 1] between a candidate 2A `topicVector` and the
    /// scene-bucketed neural EMA centroid.
    public func neuralSimilarity(
        with topicVector: [Float],
        scene: AppSceneBucket? = nil,
        now: Date = Date()
    ) -> Double {
        guard !topicVector.isEmpty else { return 0 }
        let doubles = topicVector.map(Double.init)
        let norm = sqrt(vDSP.dot(doubles, doubles))
        guard norm > 0, norm.isFinite else { return 0 }
        let unit = vDSP.divide(doubles, norm)

        guard let centroid = neuralTopicVector(for: scene, now: now),
              centroid.count == unit.count else {
            return 0
        }
        return min(1.0, max(0.0, vDSP.dot(unit, centroid)))
    }

    /// Incrementally record a committed content word into the sliding topic window.
    public func observe(word: String) {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isEligibleContentWord(trimmed) else { return }
        lock.lock(); defer { lock.unlock() }
        guard let vec = normalizedVectorLocked(for: trimmed) else { return }
        pushAnchorLocked(vec)
    }

    /// Ingest the trailing window of active document/session text. Redundant calls
    /// with the same tail are O(1) no-ops.
    public func ingestContext(_ text: String) {
        guard !text.isEmpty else { return }
        let tail = String(text.suffix(Self.contextTailLimit))
        lock.lock()
        if tail == lastContextKey {
            lock.unlock()
            return
        }
        lastContextKey = tail
        let hasEmbedding = (embedding != nil)
        lock.unlock()

        guard hasEmbedding else { return }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.simplifiedChinese)
        tokenizer.string = tail
        let ranges = tokenizer.tokens(for: tail.startIndex..<tail.endIndex)
        var picked: [String] = []
        var seen = Set<String>()
        for range in ranges.reversed() {
            let token = String(tail[range])
            guard isEligibleContentWord(token), seen.insert(token).inserted else { continue }
            picked.append(token)
            if picked.count >= 8 { break }
        }
        guard !picked.isEmpty else { return }

        lock.lock(); defer { lock.unlock() }
        // Feed oldest -> newest so EMA leans toward the latest topic.
        for word in picked.reversed() {
            if let vec = normalizedVectorLocked(for: word) {
                pushAnchorLocked(vec)
            }
        }
    }

    /// Cosine similarity between `candidate` and the sliding topic window.
    /// Returns `(0, 0)` for OOV, English, or single-character words.
    public func similarity(for candidate: String) -> (maxAnchor: Double, emaCentroid: Double) {
        guard candidate.count >= 2, candidate.allSatisfy(SemanticSourceCleaner.isHan) else {
            return (0, 0)
        }
        lock.lock(); defer { lock.unlock() }
        guard !anchors.isEmpty, let vec = normalizedVectorLocked(for: candidate) else {
            return (0, 0)
        }
        var maxSim = 0.0
        for anchor in anchors where anchor.count == vec.count {
            let dot = vDSP.dot(vec, anchor)
            if dot > maxSim { maxSim = dot }
        }
        let emaSim: Double
        if emaCentroid.count == vec.count {
            emaSim = max(0.0, vDSP.dot(vec, emaCentroid))
        } else {
            emaSim = 0.0
        }
        return (min(1.0, max(0.0, maxSim)), min(1.0, max(0.0, emaSim)))
    }

    private func isEligibleContentWord(_ word: String) -> Bool {
        guard (2...6).contains(word.count),
              word.allSatisfy(SemanticSourceCleaner.isHan),
              !SemanticSourceCleaner.isStopword(word) else {
            return false
        }
        return true
    }

    private func normalizedVectorLocked(for word: String) -> [Double]? {
        if let cached = vectorCache[word] {
            return cached
        }
        guard let raw = embedding?.vector(for: word), !raw.isEmpty else { return nil }
        let norm = sqrt(vDSP.dot(raw, raw))
        guard norm > 0, norm.isFinite else { return nil }
        let unit = vDSP.divide(raw, norm)
        if vectorCache.count >= Self.maxVectorCache {
            vectorCache.removeAll(keepingCapacity: true)
        }
        vectorCache[word] = unit
        return unit
    }

    private func pushAnchorLocked(_ vec: [Double]) {
        anchors.append(vec)
        if anchors.count > Self.maxAnchors {
            anchors.removeFirst(anchors.count - Self.maxAnchors)
        }
        if emaCentroid.count != vec.count {
            emaCentroid = vec
            return
        }
        let oneMinus = 1.0 - Self.emaAlpha
        var updated = [Double](repeating: 0.0, count: vec.count)
        for i in 0..<vec.count {
            updated[i] = oneMinus * emaCentroid[i] + Self.emaAlpha * vec[i]
        }
        let norm = sqrt(vDSP.dot(updated, updated))
        if norm > 0, norm.isFinite {
            emaCentroid = vDSP.divide(updated, norm)
        }
    }
}
