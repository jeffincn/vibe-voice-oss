import Foundation
import NaturalLanguage

/// Post-commit next-word association predictor (联想词).
///
/// Combines local, offline sources with calibrated habit & frequency scoring:
/// - Confirmed user transition habits (`PersonalVocabulary.transitions`)
/// - Unconfirmed 1-time transitions (tie-break nudge only; never propose noise)
/// - Confirmed user compound continuations (`PersonalVocabulary.continuations`)
/// - User override and curated `associations.tsv` tables
/// - Filtered `PinyinLexicon` multi-character compound continuations
/// - In-document / session co-occurrence
/// - User unigram habit strength and corpus word-frequency tie-breakers
public final class AssociationPredictor: @unchecked Sendable {
    public static let shared = AssociationPredictor()
    public static let candidateSource = "association"
    private static let qualityFloor: Double = 2.65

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
        case userCompound
        case userTable
        case bundledTable
        case lexicon
        case document
    }

    private struct CandidateAccumulator {
        var bestSourceScore: Double = -Double.infinity
        var sources: Set<SourceKind> = []
        var hasSingleObservationNudge = false

        mutating func propose(score: Double, source: SourceKind) {
            if score > bestSourceScore {
                bestSourceScore = score
            }
            sources.insert(source)
        }
    }

    public func predict(
        after committed: String,
        context: String = "",
        lexicon: PinyinLexicon = .shared,
        vocabulary: PersonalVocabulary = .shared,
        limit: Int = 9
    ) -> [RimeCandidate] {
        guard limit > 0, !committed.isEmpty, let last = committed.last, Self.isHan(last) else {
            return []
        }
        let hanTail = Self.trailingHanRun(of: committed)
        guard !hanTail.isEmpty else { return [] }

        let keys = Self.lookupKeys(for: hanTail)
        var candidates: [String: CandidateAccumulator] = [:]
        var nudgeWords = Set<String>()

        func propose(_ text: String, score: Double, source: SourceKind) {
            guard !text.isEmpty, text != hanTail else { return }
            var acc = candidates[text] ?? CandidateAccumulator()
            acc.propose(score: score, source: source)
            candidates[text] = acc
        }

        // Source 1: User transition habits (exact key + 2-char suffix for 3+ char commits).
        if vocabulary.enabled {
            var transitionKeys: [(key: String, penalty: Double)] = [(hanTail, 0)]
            if hanTail.count >= 3 {
                transitionKeys.append((String(hanTail.suffix(2)), 0.8))
            }
            for (key, penalty) in transitionKeys {
                for hit in vocabulary.transitions(after: key, limit: 12) {
                    guard !hit.text.isEmpty, hit.text != hanTail else { continue }
                    if hit.confirmed {
                        let score = 4.5 + min(5.5, 2.2 * log2(1.0 + hit.strength)) - penalty
                        propose(hit.text, score: score, source: .userTransition)
                    } else {
                        // A single accidental sequence never proposes a new candidate on its own.
                        nudgeWords.insert(hit.text)
                    }
                }
            }

            // Source 2: Confirmed user compounds (already filtered to strength >= 1.5).
            for item in vocabulary.continuations(afterCommitted: hanTail, context: context, limit: 6) {
                let score = 4.2 + min(4.5, 2.0 * log2(item.strength))
                propose(item.text, score: score, source: .userCompound)
            }
        }

        // Sources 3 & 4: User override & curated associations.tsv.
        lock.lock()
        let userSnap = userTable
        let bundledSnap = bundledTable
        lock.unlock()

        for key in keys {
            let isExact = (key == hanTail)
            if let list = userSnap[key] {
                let base = isExact ? 7.5 : 6.0
                for (rank, word) in list.enumerated() {
                    propose(word, score: base - 0.25 * Double(rank), source: .userTable)
                }
            }
            if let list = bundledSnap[key] {
                let base = isExact ? 5.2 : 3.9
                for (rank, word) in list.enumerated() {
                    propose(word, score: base - 0.22 * Double(rank), source: .bundledTable)
                }
            }
        }

        // Source 5: Filtered PinyinLexicon continuations with conditional ratio bonus.
        if lexicon.isReady {
            for key in keys {
                let isExact = (key == hanTail)
                let prefixWeight = lexicon.wordWeight(for: key)
                for entry in lexicon.continuations(forPrefix: key, limit: 12) {
                    var score = 1.4 + 0.45 * log10(Double(max(entry.weight, 1)))
                    if prefixWeight > 0 {
                        let ratio = min(1.0, Double(entry.weight) / Double(prefixWeight))
                        score += min(1.6, 1.8 * sqrt(ratio))
                    }
                    if !isExact {
                        score -= 0.8
                    }
                    propose(entry.text, score: score, source: .lexicon)
                }
            }
        }

        // Source 6: In-document / session co-occurrence (only for 2+ char triggers).
        if hanTail.count >= 2, !context.isEmpty {
            for item in Self.documentContinuations(after: hanTail, in: context, limit: 6) {
                if item.count >= 2 {
                    propose(item.text, score: 5.0, source: .document)
                } else if item.text.count >= 2 {
                    propose(item.text, score: 3.6, source: .document)
                }
            }
        }

        // Attach unconfirmed single-observation transition nudges only to candidates
        // that were already proposed by another source.
        for word in nudgeWords where candidates[word] != nil {
            candidates[word]?.hasSingleObservationNudge = true
        }

        // Compute final calibrated score and apply quality floor.
        var scored: [(text: String, score: Double)] = []
        scored.reserveCapacity(candidates.count)
        for (text, acc) in candidates where !acc.sources.isEmpty && acc.bestSourceScore.isFinite {
            var total = acc.bestSourceScore
            if acc.sources.count >= 2 {
                total += 0.55 * Double(min(acc.sources.count - 1, 2))
            }
            if acc.hasSingleObservationNudge {
                total += 0.8
            }
            if vocabulary.enabled {
                let ws = vocabulary.wordStrength(for: text)
                if ws > 0 {
                    total += min(2.2, 0.75 * log2(1.0 + ws))
                }
            }
            if lexicon.isReady {
                let ww = lexicon.wordWeight(for: text)
                if ww > 0 {
                    total += min(0.6, 0.12 * log10(Double(ww)))
                }
            }
            guard total >= Self.qualityFloor else { continue }
            scored.append((text: text, score: total))
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.text < rhs.text
            }
            .prefix(limit)
            .map { item in
                RimeCandidate(
                    text: item.text,
                    comment: nil,
                    engineIndex: -1,
                    rawWeight: item.score,
                    source: Self.candidateSource
                )
            }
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
