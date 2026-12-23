import Foundation
import NaturalLanguage

/// Post-commit next-word association predictor (联想词).
///
/// Two-stage L1 + L2 architecture with Stage 3 async interface reservation:
/// - **L1 synchronous recall (< 1–3 ms)**: read-only `mmap` compressed 2/3-gram
///   store (`MmapNgramStore`), confirmed user transitions (dual-source + skip
///   decay), pure in-memory session working memory, curated anchors, demoted
///   `PinyinLexicon` fallback, document co-occurrence, and optional L3 async
///   semantic candidates.
/// - **L2 batched Core ML rerank (~1–3 ms)**: single `[48, 28] -> [48, 1]`
///   residual pass fusing statistical, personal, app-scene, bilingual,
///   sliding-window `NLEmbedding` topic similarity, and L3 confidence features.
/// - **Confidence gating**: dynamic `0 / 3 / 9` output via entropy, margin, and
///   sentence-ending particle suppression.
public final class AssociationPredictor: @unchecked Sendable {
    public static let shared = AssociationPredictor()
    public static let candidateSource = "association"
    private static let qualityFloor: Double = ConfidenceGate.defaultQualityFloor

    public struct PredictionDiagnostics: Sendable {
        public let candidates: [RimeCandidate]
        public let gateDecision: ConfidenceGate.Decision
        public let latencyMs: Double
        public let sceneBucket: AppSceneBucket
        public let usedCoreMLRanker: Bool
    }

    private let lock = NSLock()
    private var bundledTable: [String: [String]] = [:]
    private var userTable: [String: [String]] = [:]
    private var ready = false
    private var loading = false

    public var isReady: Bool {
        lock.lock(); defer { lock.unlock() }
        return ready
    }

    public init() {}

    /// Kick off background load if needed. Safe to call repeatedly.
    public func ensureLoaded(bundle: Bundle = .main) {
        lock.lock()
        if ready || loading {
            lock.unlock()
            return
        }
        loading = true
        lock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.loadFromBundle(bundle)
        }
    }

    /// Ensure the association table is loaded synchronously.
    @discardableResult
    public func prepareForUse(bundle: Bundle = .main) -> Bool {
        if isReady { return true }
        loadFromBundle(bundle)
        return isReady
    }

    /// Synchronous load for tests and tooling.
    public func loadSynchronously(from url: URL, userOverrideURL: URL? = nil) {
        let bundled = Self.parse(url: url) ?? [:]
        let user = userOverrideURL.flatMap { Self.parse(url: $0) } ?? [:]
        lock.lock()
        bundledTable = bundled
        userTable = user
        ready = true
        loading = false
        lock.unlock()
    }

    private func loadFromBundle(_ bundle: Bundle) {
        let bundledURL = Self.bundledTableURL(bundle: bundle)
        let bundled = bundledURL.flatMap { Self.parse(url: $0) } ?? [:]
        let user = Self.parse(url: Self.defaultUserOverrideURL()) ?? [:]
        lock.lock()
        bundledTable = bundled
        userTable = user
        ready = true
        loading = false
        lock.unlock()
    }

    public static func bundledTableURL(bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: "associations", withExtension: "tsv", subdirectory: "Lexicon")
            ?? bundle.url(forResource: "associations", withExtension: "tsv")
    }

    public static func defaultUserOverrideURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VibeVoiceOSS/Lexicon/associations.tsv")
    }

    static func parse(url: URL) -> [String: [String]]? {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return parse(text: text)
    }

    static func parse(text: String) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let trigger = String(parts[0]).trimmingCharacters(in: .whitespaces)
            guard !trigger.isEmpty else { continue }
            var values = result[trigger] ?? []
            var seen = Set(values)
            for item in parts[1].split(separator: ",") {
                let word = item.trimmingCharacters(in: .whitespaces)
                guard !word.isEmpty, seen.insert(word).inserted else { continue }
                values.append(word)
            }
            if !values.isEmpty {
                result[trigger] = values
            }
        }
        return result
    }

    private enum SourceKind: Hashable {
        case userTransition
        case sessionMemory
        case userCompound
        case userTable
        case bundledTable
        case ngramTrigram
        case ngramBigram
        case lexicon
        case document
        case asyncSemantic
    }

    private struct CandidateAccumulator {
        var bestSourceScore: Double = -Double.infinity
        var sources: Set<SourceKind> = []
        var hasSingleObservationNudge = false
        var isConfirmedPersonal = false
        var isCurated = false
        var isBilingual = false

        // L2 feature slots collected during L1 recall.
        var bigramLogProb: Double = 0
        var trigramLogProb: Double = 0
        var hasTrigramMatch = false
        var pmi: Double = 0
        var isFunctionWord = false
        var longTermStrength: Double = 0
        var shortTermStrength: Double = 0
        var isDualSource = false
        var docCooccurrence: Double = 0
        var domainMatchesScene = false
        var l3Confidence: Double = 0

        mutating func propose(
            score: Double,
            source: SourceKind,
            isConfirmedPersonal: Bool = false,
            isCurated: Bool = false,
            isBilingual: Bool = false
        ) {
            if score > bestSourceScore {
                bestSourceScore = score
            }
            sources.insert(source)
            if isConfirmedPersonal { self.isConfirmedPersonal = true }
            if isCurated { self.isCurated = true }
            if isBilingual { self.isBilingual = true }
        }
    }

    public func predict(
        after committed: String,
        context: String = "",
        previousWord: String = "",
        bundleIdentifier: String? = nil,
        lexicon: PinyinLexicon = .shared,
        vocabulary: PersonalVocabulary = .shared,
        ngramStore: MmapNgramStore = .shared,
        topicTracker: AssociationTopicTracker? = nil,
        ranker: AssociationRanker = AssociationRankerFactory.shared,
        asyncCandidates: [AsyncSemanticCandidate] = [],
        limit: Int = 9,
        applyConfidenceGate: Bool = true
    ) -> [RimeCandidate] {
        predictWithDiagnostics(
            after: committed,
            context: context,
            previousWord: previousWord,
            bundleIdentifier: bundleIdentifier,
            lexicon: lexicon,
            vocabulary: vocabulary,
            ngramStore: ngramStore,
            topicTracker: topicTracker,
            ranker: ranker,
            asyncCandidates: asyncCandidates,
            limit: limit,
            applyConfidenceGate: applyConfidenceGate
        ).candidates
    }

    public func predictWithDiagnostics(
        after committed: String,
        context: String = "",
        previousWord: String = "",
        bundleIdentifier: String? = nil,
        lexicon: PinyinLexicon = .shared,
        vocabulary: PersonalVocabulary = .shared,
        ngramStore: MmapNgramStore = .shared,
        topicTracker: AssociationTopicTracker? = nil,
        ranker: AssociationRanker = AssociationRankerFactory.shared,
        asyncCandidates: [AsyncSemanticCandidate] = [],
        limit: Int = 9,
        applyConfidenceGate: Bool = true
    ) -> PredictionDiagnostics {
        let start = CFAbsoluteTimeGetCurrent()
        let scene = AppSceneBucket.classify(bundleIdentifier: bundleIdentifier)
        let allowBilingual = (scene == .ideTerminal && AssociationPreferences.isBilingualIDEEnabled())

        func finish(
            _ candidates: [RimeCandidate],
            _ decision: ConfidenceGate.Decision,
            usedCoreML: Bool = false
        ) -> PredictionDiagnostics {
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            return PredictionDiagnostics(
                candidates: candidates,
                gateDecision: decision,
                latencyMs: ms,
                sceneBucket: scene,
                usedCoreMLRanker: usedCoreML
            )
        }

        guard limit > 0, !committed.isEmpty, let last = committed.last, Self.isHan(last) else {
            return finish([], ConfidenceGate.Decision(selectedCount: 0, entropy: 1.0, margin: 0.0))
        }
        let hanTail = Self.trailingHanRun(of: committed)
        guard !hanTail.isEmpty else {
            return finish([], ConfidenceGate.Decision(selectedCount: 0, entropy: 1.0, margin: 0.0))
        }

        let prevHan = Self.trailingHanRun(of: previousWord)
        let keys = Self.lookupKeys(for: hanTail)
        var candidates: [String: CandidateAccumulator] = [:]
        var nudgeWords = Set<String>()

        func propose(
            _ text: String,
            score: Double,
            source: SourceKind,
            isConfirmedPersonal: Bool = false,
            isCurated: Bool = false,
            isBilingual: Bool = false,
            configure: ((inout CandidateAccumulator) -> Void)? = nil
        ) {
            guard !text.isEmpty, text != hanTail else { return }
            if isBilingual && !allowBilingual { return }
            var acc = candidates[text] ?? CandidateAccumulator()
            acc.propose(
                score: score,
                source: source,
                isConfirmedPersonal: isConfirmedPersonal,
                isCurated: isCurated,
                isBilingual: isBilingual
            )
            configure?(&acc)
            candidates[text] = acc
        }

        // Source 1: User long-term transitions & short-term session working memory.
        if vocabulary.enabled {
            var transitionKeys: [(key: String, penalty: Double)] = [(hanTail, 0)]
            if hanTail.count >= 3 {
                transitionKeys.append((String(hanTail.suffix(2)), 0.8))
            }
            for (key, penalty) in transitionKeys {
                for hit in vocabulary.transitions(after: key, bucket: scene, limit: 12) {
                    guard !hit.text.isEmpty, hit.text != hanTail else { continue }
                    let isEn = !hit.text.allSatisfy(Self.isHan)
                    if isEn && !allowBilingual { continue }
                    if hit.confirmed {
                        var score = 4.5 + min(5.5, 2.2 * log2(1.0 + hit.strength)) - penalty
                        if hit.isDualSource { score += 0.6 }
                        score += hit.bucketBoost
                        propose(
                            hit.text,
                            score: score,
                            source: .userTransition,
                            isConfirmedPersonal: true,
                            isBilingual: isEn
                        ) { acc in
                            acc.longTermStrength = max(acc.longTermStrength, hit.strength)
                            if hit.isDualSource { acc.isDualSource = true }
                            if hit.bucketBoost > 0 { acc.domainMatchesScene = true }
                        }
                    } else {
                        nudgeWords.insert(hit.text)
                    }
                }
            }

            // Short-term session working memory (in-memory only, 5-min window).
            for sHit in vocabulary.sessionTransitions(after: hanTail, previousWord: prevHan, limit: 8) {
                let isEn = !sHit.text.allSatisfy(Self.isHan)
                if isEn && !allowBilingual { continue }
                if sHit.isTrigram || sHit.strength >= 1.35 {
                    let score = 3.8 + min(2.8, 1.1 * sHit.strength) + (sHit.isTrigram ? 0.9 : 0.0)
                    propose(
                        sHit.text,
                        score: score,
                        source: .sessionMemory,
                        isConfirmedPersonal: sHit.isTrigram,
                        isBilingual: isEn
                    ) { acc in
                        acc.shortTermStrength = max(acc.shortTermStrength, sHit.strength)
                        if sHit.isTrigram { acc.hasTrigramMatch = true }
                    }
                }
            }

            // Confirmed user compounds (already filtered to strength >= 1.5).
            for item in vocabulary.continuations(afterCommitted: hanTail, context: context, limit: 6) {
                let score = 4.2 + min(4.5, 2.0 * log2(item.strength))
                propose(item.text, score: score, source: .userCompound, isConfirmedPersonal: true) { acc in
                    acc.longTermStrength = max(acc.longTermStrength, item.strength)
                }
            }
        }

        // Source 2: Compressed mmap 2-gram & 3-gram N-gram store (L1 primary recall).
        var isSentenceEndingTrigger = SemanticSourceCleaner.isSentenceEndingParticle(hanTail)
        if ngramStore.isReady {
            if let info = ngramStore.wordInfo(for: hanTail), info.isSentenceEnding {
                isSentenceEndingTrigger = true
            }
            if !prevHan.isEmpty {
                for (rank, hit) in ngramStore.trigramCandidates(after: prevHan, hanTail, limit: 12).enumerated() {
                    guard !hit.isEnglishOrMixed || allowBilingual else { continue }
                    var score = 6.2 + 0.55 * max(-3.5, hit.logProb) + 0.14 * max(0.0, hit.pmi) - 0.12 * Double(rank)
                    let matchesScene = (hit.domain == scene && scene != .general)
                    if matchesScene { score += 1.0 }
                    if hit.isFunctionWord && hit.pmi < 1.5 { score -= 1.4 }
                    propose(
                        hit.text,
                        score: score,
                        source: .ngramTrigram,
                        isCurated: hit.isCuratedOverride,
                        isBilingual: hit.isEnglishOrMixed
                    ) { acc in
                        acc.trigramLogProb = hit.logProb
                        acc.hasTrigramMatch = true
                        acc.pmi = max(acc.pmi, hit.pmi)
                        acc.isFunctionWord = hit.isFunctionWord
                        if matchesScene { acc.domainMatchesScene = true }
                    }
                }
            }
            for key in keys {
                let isExact = (key == hanTail)
                for (rank, hit) in ngramStore.bigramCandidates(after: key, limit: 24).enumerated() {
                    guard !hit.isEnglishOrMixed || allowBilingual else { continue }
                    var score = (isExact ? 4.8 : 3.5)
                        + 0.65 * max(-4.0, hit.logProb)
                        + 0.14 * max(-1.0, hit.pmi)
                        - 0.08 * Double(rank)
                    if hit.isCuratedOverride { score += 0.55 }
                    let matchesScene = (hit.domain == scene && scene != .general)
                    if matchesScene { score += 1.25 }
                    if hit.isFunctionWord && hit.pmi < 1.5 { score -= 1.4 }
                    propose(
                        hit.text,
                        score: score,
                        source: .ngramBigram,
                        isCurated: hit.isCuratedOverride,
                        isBilingual: hit.isEnglishOrMixed
                    ) { acc in
                        if !acc.sources.contains(.ngramBigram) || hit.logProb > acc.bigramLogProb || acc.bigramLogProb == 0 {
                            acc.bigramLogProb = hit.logProb
                        }
                        acc.pmi = max(acc.pmi, hit.pmi)
                        if hit.isFunctionWord { acc.isFunctionWord = true }
                        if matchesScene { acc.domainMatchesScene = true }
                    }
                }
            }
        }

        // Sources 3 & 4: User override & curated associations.tsv anchors.
        lock.lock()
        let userSnap = userTable
        let bundledSnap = bundledTable
        lock.unlock()

        for key in keys {
            let isExact = (key == hanTail)
            if let list = userSnap[key] {
                let base = isExact ? 7.5 : 6.0
                for (rank, word) in list.enumerated() {
                    propose(word, score: base - 0.25 * Double(rank), source: .userTable, isCurated: true)
                }
            }
            if let list = bundledSnap[key] {
                let base = isExact ? 5.2 : 3.9
                for (rank, word) in list.enumerated() {
                    propose(word, score: base - 0.22 * Double(rank), source: .bundledTable, isCurated: true)
                }
            }
        }

        // Source 5: Demoted PinyinLexicon prefix continuations (fallback only).
        let useLexiconFallback = !ngramStore.isReady || hanTail.count == 1 || candidates.count < 4
        if useLexiconFallback, lexicon.isReady {
            for key in keys {
                let isExact = (key == hanTail)
                let prefixWeight = lexicon.wordWeight(for: key)
                for entry in lexicon.continuations(forPrefix: key, limit: 12) {
                    var score = (ngramStore.isReady ? 1.15 : 1.4) + 0.45 * log10(Double(max(entry.weight, 1)))
                    if prefixWeight > 0 {
                        let ratio = min(1.0, Double(entry.weight) / Double(prefixWeight))
                        score += min(1.6, 1.8 * sqrt(ratio))
                    }
                    if !isExact { score -= 0.8 }
                    propose(entry.text, score: score, source: .lexicon)
                }
            }
        }

        // Source 6: In-document / session co-occurrence (only for 2+ char triggers).
        if hanTail.count >= 2, !context.isEmpty {
            for item in Self.documentContinuations(after: hanTail, in: context, limit: 6) {
                if item.count >= 2 {
                    propose(item.text, score: 5.0, source: .document) { acc in
                        acc.docCooccurrence = max(acc.docCooccurrence, 1.0)
                    }
                } else if item.text.count >= 2 {
                    propose(item.text, score: 3.6, source: .document) { acc in
                        acc.docCooccurrence = max(acc.docCooccurrence, 0.5)
                    }
                }
            }
        }

        // Source 7 (Stage 3 seam): Optional L3 async semantic candidate pool.
        for item in asyncCandidates where item.confidence >= 0.25 {
            guard !item.isBilingual || allowBilingual else { continue }
            let score = 3.2 + 3.0 * item.confidence
            propose(item.text, score: score, source: .asyncSemantic, isBilingual: item.isBilingual) { acc in
                acc.l3Confidence = max(acc.l3Confidence, item.confidence)
            }
        }

        // Attach unconfirmed single-observation transition nudges only to existing candidates.
        for word in nudgeWords where candidates[word] != nil {
            candidates[word]?.hasSingleObservationNudge = true
        }

        // Compute L1 calibrated score & collect Top-48 candidates for L2 batch reranking.
        struct L1Entry {
            let text: String
            let l1Score: Double
            let acc: CandidateAccumulator
            let userWordStrength: Double
            let skips: Int
            let unigramLogProb: Double
        }

        var l1Entries: [L1Entry] = []
        l1Entries.reserveCapacity(candidates.count)
        for (text, acc) in candidates where !acc.sources.isEmpty && acc.bestSourceScore.isFinite {
            var total = acc.bestSourceScore
            if acc.sources.count >= 2 {
                total += 0.50 * Double(min(acc.sources.count - 1, 2))
            }
            if acc.hasSingleObservationNudge {
                total += 0.8
            }
            var wordStrength = 0.0
            var skips = 0
            if vocabulary.enabled {
                wordStrength = vocabulary.wordStrength(for: text)
                if wordStrength > 0 {
                    total += min(2.2, 0.75 * log2(1.0 + wordStrength))
                }
                skips = vocabulary.skipCount(after: hanTail, candidate: text)
                if skips > 0 {
                    total -= min(3.2, 0.75 * Double(skips))
                }
            }
            if lexicon.isReady {
                let ww = lexicon.wordWeight(for: text)
                if ww > 0 {
                    total += min(0.6, 0.12 * log10(Double(ww)))
                }
            }
            let uniLP = ngramStore.isReady ? (ngramStore.wordInfo(for: text)?.unigramLogProb ?? -5.0) : -5.0
            l1Entries.append(L1Entry(
                text: text,
                l1Score: total,
                acc: acc,
                userWordStrength: wordStrength,
                skips: skips,
                unigramLogProb: uniLP
            ))
        }

        l1Entries.sort { lhs, rhs in
            if lhs.l1Score != rhs.l1Score { return lhs.l1Score > rhs.l1Score }
            return lhs.text < rhs.text
        }
        let rerankPool = Array(l1Entries.prefix(AssociationFeatureVector.maxBatchSize))

        // L2: Populate 28-d features (including incremental NLEmbedding topic similarity).
        let useTopic = topicTracker?.hasTopicContext == true
        var featureBatch: [AssociationFeatureVector] = []
        featureBatch.reserveCapacity(rerankPool.count)
        let sceneIndex: Int = switch scene {
        case .general: 16
        case .ideTerminal: 17
        case .messaging: 18
        case .document: 19
        }

        for entry in rerankPool {
            var v = AssociationFeatureVector()
            let a = entry.acc
            v[0] = Float(min(0, max(-6, a.bigramLogProb)) / 6.0)
            v[1] = Float(min(0, max(-6, a.trigramLogProb)) / 6.0)
            v[2] = a.hasTrigramMatch ? 1 : 0
            v[3] = Float(min(10, max(-2, a.pmi)) / 10.0)
            v[4] = Float(min(0, max(-9, entry.unigramLogProb)) / 9.0)
            v[5] = Float(min(Double(entry.text.count), 8.0) / 8.0)
            v[6] = a.isFunctionWord ? 1 : 0
            v[7] = Float(min(10, max(0, entry.l1Score)) / 10.0)
            v[8] = Float(min(log2(1.0 + max(0, a.longTermStrength)), 5.0) / 5.0)
            v[9] = Float(min(max(0, a.shortTermStrength), 4.0) / 4.0)
            v[10] = Float(min(log2(1.0 + max(0, entry.userWordStrength)), 4.0) / 4.0)
            v[11] = a.isDualSource ? 1 : 0
            v[12] = a.isConfirmedPersonal ? 1 : 0
            v[13] = Float(min(Double(entry.skips), 6.0) / 6.0)
            v[14] = Float(min(1.0, (a.longTermStrength + a.shortTermStrength) / 3.0))
            v[15] = Float(a.docCooccurrence)
            v[sceneIndex] = 1
            v[20] = a.isBilingual ? 1 : 0
            v[21] = a.domainMatchesScene ? 1 : 0
            if useTopic, let tracker = topicTracker {
                let sim = tracker.similarity(for: entry.text)
                v[22] = Float(sim.maxAnchor)
                v[23] = Float(sim.emaCentroid)
            }
            v[24] = Float(min(Double(a.sources.count), 4.0) / 4.0)
            v[25] = a.isCurated ? 1 : 0
            v[26] = (a.sources.count == 1 && a.sources.contains(.lexicon)) ? 1 : 0
            v[27] = Float(a.l3Confidence)
            featureBatch.append(v)
        }

        let deltas = ranker.scoreBatch(featureBatch)
        let usedCoreML = ranker.isCoreMLActive

        var scored: [(text: String, score: Double, isConfirmedPersonal: Bool, isCurated: Bool)] = []
        scored.reserveCapacity(rerankPool.count)
        for (idx, entry) in rerankPool.enumerated() {
            let delta = idx < deltas.count ? deltas[idx] : 0.0
            let total = entry.l1Score + (useTopic || usedCoreML ? delta : delta * 0.45)
            guard total >= Self.qualityFloor else { continue }
            scored.append((
                text: entry.text,
                score: total,
                isConfirmedPersonal: entry.acc.isConfirmedPersonal,
                isCurated: entry.acc.isCurated
            ))
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.text < rhs.text
        }

        let decision: ConfidenceGate.Decision
        if applyConfidenceGate {
            let gateItems = scored.map {
                ConfidenceGate.ScoredItem(
                    text: $0.text,
                    score: $0.score,
                    isConfirmedPersonal: $0.isConfirmedPersonal,
                    isCurated: $0.isCurated
                )
            }
            decision = ConfidenceGate.evaluate(
                candidates: gateItems,
                trigger: hanTail,
                isSentenceEndingTrigger: isSentenceEndingTrigger,
                maxLimit: limit,
                qualityFloor: Self.qualityFloor
            )
        } else {
            decision = ConfidenceGate.Decision(
                selectedCount: min(scored.count, limit),
                entropy: 0.0,
                margin: 0.0
            )
        }

        let selected = scored
            .prefix(decision.selectedCount)
            .map { item in
                RimeCandidate(
                    text: item.text,
                    comment: nil,
                    engineIndex: -1,
                    rawWeight: item.score,
                    source: Self.candidateSource
                )
            }
        return finish(selected, decision, usedCoreML: usedCoreML)
    }

    private static func isHan(_ c: Character) -> Bool {
        guard c.unicodeScalars.count == 1, let value = c.unicodeScalars.first?.value else { return false }
        return (0x3400...0x9fff).contains(value)
    }

    private static func trailingHanRun(of text: String) -> String {
        var chars: [Character] = []
        for character in text.reversed() {
            if isHan(character) {
                chars.append(character)
            } else {
                break
            }
        }
        return String(chars.reversed())
    }

    /// Never fall back to a bare 1-char tail for a 2+ char word.
    private static func lookupKeys(for hanTail: String) -> [String] {
        switch hanTail.count {
        case 0:
            return []
        case 1, 2:
            return [hanTail]
        case 3:
            return [hanTail, String(hanTail.suffix(2))]
        default:
            var keys: [String] = []
            if hanTail.count <= 6 {
                keys.append(hanTail)
            }
            for length in [4, 3, 2] {
                let key = String(hanTail.suffix(length))
                if !keys.contains(key) {
                    keys.append(key)
                }
            }
            return keys
        }
    }

    private static func documentContinuations(
        after hanTail: String,
        in context: String,
        limit: Int
    ) -> [(text: String, count: Int)] {
        let priorContext: String
        if context.hasSuffix(hanTail) {
            priorContext = String(context.dropLast(hanTail.count))
        } else {
            priorContext = context
        }
        guard !priorContext.isEmpty else { return [] }

        var counts: [String: Int] = [:]
        var recency: [String: Int] = [:]
        var step = 0
        var searchRange = priorContext.startIndex..<priorContext.endIndex
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.simplifiedChinese)

        while let match = priorContext.range(of: hanTail, options: .backwards, range: searchRange) {
            searchRange = priorContext.startIndex..<match.lowerBound
            let afterIndex = match.upperBound
            guard afterIndex < priorContext.endIndex else { continue }

            var endIndex = afterIndex
            var count = 0
            while endIndex < priorContext.endIndex, count < 8, isHan(priorContext[endIndex]) {
                endIndex = priorContext.index(after: endIndex)
                count += 1
            }
            guard count > 0 else { continue }

            let followingRun = String(priorContext[afterIndex..<endIndex])
            tokenizer.string = followingRun
            var candidate: String?
            tokenizer.enumerateTokens(in: followingRun.startIndex..<followingRun.endIndex) { tokenRange, _ in
                let token = String(followingRun[tokenRange])
                if (1...4).contains(token.count) && token.allSatisfy(isHan) {
                    candidate = token
                }
                return false
            }
            if let candidate, candidate != hanTail {
                counts[candidate, default: 0] += 1
                if recency[candidate] == nil {
                    recency[candidate] = step
                }
                step += 1
            }
        }
        return counts
            .map { (text: $0.key, count: $0.value) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                let lr = recency[lhs.text] ?? Int.max
                let rr = recency[rhs.text] ?? Int.max
                if lr != rr { return lr < rr }
                return lhs.text < rhs.text
            }
            .prefix(limit)
            .map { $0 }
    }
}
