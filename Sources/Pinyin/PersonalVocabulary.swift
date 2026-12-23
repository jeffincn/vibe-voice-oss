import Foundation
import NaturalLanguage
import Darwin

/// Both input processes contribute the same small vocabulary. Never feed this
/// store into a remote model, the editable project lexicon, or a document log.
public final class PersonalVocabulary: @unchecked Sendable {
    public static let shared = PersonalVocabulary()
    public static let candidateSource = "personal"
    private static let capacity = 768
    private static let transitionCapacity = 2048
    private static let lifetime: TimeInterval = 90 * 86_400
    private static let disabledKey = "personalVocabulary.disabled"

    private let file: URL
    private let transitionsFile: URL
    private let defaults: UserDefaults?
    private let writer = DispatchQueue(label: "app.linghan.vocabulary", qos: .utility)
    private let cacheLock = NSLock()
    private var cachedInode: ino_t?
    private var cache: [Term] = []
    private var termMapCache: [String: Term] = [:]
    private var cachedTransitionInode: ino_t?
    private var transitionCache: [String: [Transition]] = [:]

    // Pure in-memory short-term session working memory (never written to disk).
    private struct SessionEntry {
        let token: String
        let bucket: AppSceneBucket
        let timestamp: Date
    }
    private static let sessionCapacity = 64
    private static let sessionTTL: TimeInterval = 5 * 60
    private var sessionRing: [SessionEntry] = []
    private var sessionSkipCounts: [String: Int] = [:]

    public struct TransitionHit: Equatable, Sendable {
        public let text: String
        public let strength: Double
        public let confirmed: Bool
        public let isDualSource: Bool
        public let skipped: Int
        public let bucketBoost: Double

        public init(
            text: String,
            strength: Double,
            confirmed: Bool,
            isDualSource: Bool = false,
            skipped: Int = 0,
            bucketBoost: Double = 0
        ) {
            self.text = text
            self.strength = strength
            self.confirmed = confirmed
            self.isDualSource = isDualSource
            self.skipped = skipped
            self.bucketBoost = bucketBoost
        }
    }

    public init(directory: URL? = nil, defaults: UserDefaults? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VibeVoiceOSS/PersonalVocabulary", isDirectory: true)
        file = base.appendingPathComponent("terms.v1.json")
        transitionsFile = base.appendingPathComponent("transitions.v1.json")
        self.defaults = defaults ?? UserDefaults(suiteName: CandidateRankerFactory.defaultsSuiteName)
    }

    public var enabled: Bool {
        get { defaults?.bool(forKey: Self.disabledKey) == false }
        set { defaults?.set(!newValue, forKey: Self.disabledKey) }
    }

    private struct Term: Codable {
        var text: String
        var code: String
        var initials: String
        var syllables: [String]
        var typed = 0
        var spoken = 0
        var alias = ""
        var aliasCount = 0
        var last: Date

        func strength(_ now: Date) -> Double {
            let age = max(0, now.timeIntervalSince(last))
            return Double(typed + spoken) / (1 + age / (14 * 86_400))
        }
    }

    private struct Transition: Codable {
        var from: String
        var to: String
        var typed = 0
        var spoken = 0
        var picked = 0
        var shown = 0
        var skipped = 0
        var appBuckets: [String: Int]? = nil
        var last: Date

        init(
            from: String,
            to: String,
            typed: Int = 0,
            spoken: Int = 0,
            picked: Int = 0,
            shown: Int = 0,
            skipped: Int = 0,
            appBuckets: [String: Int]? = nil,
            last: Date
        ) {
            self.from = from
            self.to = to
            self.typed = typed
            self.spoken = spoken
            self.picked = picked
            self.shown = shown
            self.skipped = skipped
            self.appBuckets = appBuckets
            self.last = last
        }

        // Backward-compatible decoder for existing transitions.v1.json files.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            from = try c.decode(String.self, forKey: .from)
            to = try c.decode(String.self, forKey: .to)
            typed = try c.decodeIfPresent(Int.self, forKey: .typed) ?? 0
            spoken = try c.decodeIfPresent(Int.self, forKey: .spoken) ?? 0
            picked = try c.decodeIfPresent(Int.self, forKey: .picked) ?? 0
            shown = try c.decodeIfPresent(Int.self, forKey: .shown) ?? 0
            skipped = try c.decodeIfPresent(Int.self, forKey: .skipped) ?? 0
            appBuckets = try c.decodeIfPresent([String: Int].self, forKey: .appBuckets)
            last = try c.decode(Date.self, forKey: .last)
        }

        var isDualSource: Bool {
            (typed + picked) >= 1 && spoken >= 1
        }

        var isConfirmed: Bool {
            if picked >= 1 || typed >= 2 || isDualSource {
                return true
            }
            if spoken >= 3 {
                return true
            }
            if spoken >= 2 && to.count >= 2 && !SemanticSourceCleaner.isStopword(to) {
                return true
            }
            return false
        }

        func strength(_ now: Date) -> Double {
            let raw = Double(typed) + Double(picked) * 1.5 + Double(spoken) * 0.85
            let skipPenalty = 1.0 / (1.0 + 0.35 * Double(max(0, skipped - 1)))
            let age = max(0, now.timeIntervalSince(last))
            return (raw * skipPenalty) / (1 + age / (21 * 86_400))
        }

        func bucketBoost(for bucket: AppSceneBucket) -> Double {
            guard bucket != .general, let count = appBuckets?[bucket.rawValue], count > 0 else { return 0 }
            return min(0.8, 0.25 * log2(1.0 + Double(count)))
        }
    }

    private static func cleanTargetToken(_ text: String, allowBilingual: Bool = true) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if (1...4).contains(trimmed.count), trimmed.allSatisfy(isHan) {
            return trimmed
        }
        if allowBilingual, SemanticSourceCleaner.isSafeBilingualTarget(trimmed) {
            return trimmed
        }
        return nil
    }

    private static func trailingHanWord(_ text: String) -> String? {
        var chars: [Character] = []
        for c in text.reversed() {
            if isHan(c) {
                chars.append(c)
                if chars.count == 4 { break }
            } else if !chars.isEmpty {
                break
            } else {
                return nil
            }
        }
        guard (1...4).contains(chars.count) else { return nil }
        return String(chars.reversed())
    }

    private static func transitionKey(_ from: String, _ to: String) -> String {
        "\(from)\u{1f}\(to)"
    }

    private static func isHan(_ c: Character) -> Bool {
        guard c.unicodeScalars.count == 1, let value = c.unicodeScalars.first?.value else { return false }
        return (0x3400...0x9fff).contains(value)
    }

    /// Keep short tokens and adjacent collocations, even inside a long utterance.
    /// A revised caption, repeated prompt or stutter cannot inflate one observation.
    private static func tokens(_ text: String, previous: String) -> Set<String> {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.simplifiedChinese)
        tokenizer.string = text
        var found = Set<String>()
        var last = previous
        var end = text.startIndex
        func add(_ word: String) {
            guard (2...6).contains(word.count), word.allSatisfy(isHan) else { return }
            found.insert(word)
        }
        // Preserve a confirmed short name even when the tokenizer splits
        // it into individual characters.
        add(text)
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let token = String(text[range])
            if range.lowerBound != end { last = "" }
            if token.allSatisfy(isHan) {
                add(token)
                if !last.isEmpty { add(last + token) }
                last = token
            } else {
                last = ""
            }
            end = range.upperBound
            return found.count < 128
        }
        return found
    }

    private static func spelling(_ text: String) -> (code: String, initials: String, syllables: [String])? {
        guard let latin = text.applyingTransform(.mandarinToLatin, reverse: false) else { return nil }
        let parts = latin.folding(options: .diacriticInsensitive, locale: nil)
            .lowercased().split(separator: " ")
        guard parts.count == text.count else { return nil }
        return (parts.joined(), String(parts.compactMap(\.first)), parts.map(String.init))
    }

    /// Called on explicit selection (including inline selections), not on each
    /// keystroke. 'previous' comes from this session's last selection only.
    public func accept(_ word: String, code: String, previous: String = "", bundleIdentifier: String? = nil) {
        observe(word, previous: previous, code: code, spoken: false, delivered: nil)
        recordTypedTransition(word, after: previous, picked: false, bundleIdentifier: bundleIdentifier)
    }

    /// Explicitly selecting a post-commit association confirms and reinforces
    /// that transition habit immediately.
    public func acceptAssociation(_ word: String, after previous: String, bundleIdentifier: String? = nil) {
        observe(word, previous: previous, code: "", spoken: false, delivered: nil)
        recordTypedTransition(word, after: previous, picked: true, bundleIdentifier: bundleIdentifier)
    }

    /// Count ASR terms only if they survived post-processing and delivery.
    public func hear(_ transcript: String, delivered: String) {
        observe(transcript, previous: "", code: "", spoken: true, delivered: delivered)
        recordSpokenTransitions(transcript: transcript, delivered: delivered)
    }

    private func recordTypedTransition(
        _ word: String,
        after previous: String,
        picked: Bool,
        bundleIdentifier: String? = nil
    ) {
        guard enabled,
              let from = Self.trailingHanWord(previous),
              let to = Self.cleanTargetToken(word),
              from != to else { return }
        let bucket = AppSceneBucket.classify(bundleIdentifier: bundleIdentifier)
        let generation = defaults?.string(forKey: "personalVocabulary.generation")
        if picked {
            cacheLock.withLock {
                sessionSkipCounts.removeValue(forKey: Self.transitionKey(from, to))
            }
        }
        writer.async { [self] in
            guard enabled else { return }
            let now = Date()
            modifyTransitions { map in
                guard enabled, generation == defaults?.string(forKey: "personalVocabulary.generation") else { return }
                let key = Self.transitionKey(from, to)
                var item = map[key] ?? Transition(from: from, to: to, last: now)
                item.typed = min(64, item.typed + 1)
                if picked {
                    item.picked = min(64, item.picked + 1)
                    item.skipped = 0
                }
                if bucket != .general {
                    var buckets = item.appBuckets ?? [:]
                    buckets[bucket.rawValue] = min(64, (buckets[bucket.rawValue] ?? 0) + 1)
                    item.appBuckets = buckets
                }
                item.last = now
                map[key] = item
            }
        }
    }

    private func recordSpokenTransitions(transcript: String, delivered: String) {
        guard enabled, !delivered.isEmpty, !transcript.isEmpty else { return }
        let generation = defaults?.string(forKey: "personalVocabulary.generation")
        writer.async { [self] in
            guard enabled else { return }
            // Only merge split 2-char compounds (like `南坡`); never merge longer
            // concatenated bigram pairs (like `攀登雪山`) back into one token.
            let knownHan: Set<String> = cacheLock.withLock {
                refreshTermCacheLocked()
                return Set(termMapCache.keys.filter { $0.count == 2 })
            }
            let pairs = SemanticSourceCleaner.extractTransitions(
                transcript: transcript,
                delivered: delivered,
                allowBilingual: AssociationPreferences.isBilingualIDEEnabled(defaults: defaults),
                protectedHanTerms: knownHan
            )
            guard !pairs.isEmpty else { return }
            let now = Date()
            modifyTransitions { map in
                guard enabled, generation == defaults?.string(forKey: "personalVocabulary.generation") else { return }
                for (from, to) in pairs {
                    let key = Self.transitionKey(from, to)
                    var item = map[key] ?? Transition(from: from, to: to, last: now)
                    item.spoken = min(64, item.spoken + 1)
                    item.last = now
                    map[key] = item
                }
            }
        }
    }

    /// Record impression/skip feedback for displayed associations. Only the top 3
    /// unchosen suggestions are penalized on skip so rank 4–9 items never suffer
    /// unfair negative bias.
    public func recordAssociationImpressions(
        after previous: String,
        shown: [String],
        chosen: String?,
        bundleIdentifier: String? = nil
    ) {
        guard enabled,
              let from = Self.trailingHanWord(previous),
              !shown.isEmpty else { return }
        let topShown = Array(shown.prefix(3))
        let skippedWords = topShown.filter { $0 != chosen }
        guard !skippedWords.isEmpty else { return }
        let generation = defaults?.string(forKey: "personalVocabulary.generation")

        cacheLock.withLock {
            for word in skippedWords {
                let key = Self.transitionKey(from, word)
                sessionSkipCounts[key] = min(64, (sessionSkipCounts[key] ?? 0) + 1)
            }
            if let chosen {
                sessionSkipCounts.removeValue(forKey: Self.transitionKey(from, chosen))
            }
        }

        let bucket = AppSceneBucket.classify(bundleIdentifier: bundleIdentifier)
        writer.async { [self] in
            guard enabled else { return }
            let now = Date()
            modifyTransitions { map in
                guard enabled, generation == defaults?.string(forKey: "personalVocabulary.generation") else { return }
                for word in skippedWords {
                    let key = Self.transitionKey(from, word)
                    guard var item = map[key] else { continue }
                    item.shown = min(256, item.shown + 1)
                    item.skipped = min(64, item.skipped + 1)
                    map[key] = item
                }
                if let chosen {
                    let key = Self.transitionKey(from, chosen)
                    if var item = map[key] {
                        item.shown = min(256, item.shown + 1)
                        item.skipped = 0
                        if bucket != .general {
                            var buckets = item.appBuckets ?? [:]
                            buckets[bucket.rawValue] = min(64, (buckets[bucket.rawValue] ?? 0) + 1)
                            item.appBuckets = buckets
                        }
                        item.last = now
                        map[key] = item
                    }
                }
            }
        }
    }

    /// Current skip penalty count for `(previous -> candidate)`, combining
    /// persisted transition skips and in-memory session skips for bundled items.
    public func skipCount(after previous: String, candidate: String) -> Int {
        guard enabled,
              let from = Self.trailingHanWord(previous),
              !candidate.isEmpty else { return 0 }
        let key = Self.transitionKey(from, candidate)
        return cacheLock.withLock {
            refreshTransitionCacheLocked()
            let memSkips = sessionSkipCounts[key] ?? 0
            let persistedSkips = transitionCache[from]?.first(where: { $0.to == candidate })?.skipped ?? 0
            return max(memSkips, persistedSkips)
        }
    }

    /// Record a committed token in short-term in-memory session working memory
    /// (5-minute sliding window, max 64 tokens, never persisted to disk).
    public func recordSessionToken(_ token: String, bundleIdentifier: String? = nil) {
        guard enabled else { return }
        guard let clean = Self.cleanTargetToken(token) else { return }
        let bucket = AppSceneBucket.classify(bundleIdentifier: bundleIdentifier)
        let now = Date()
        cacheLock.withLock {
            sessionRing.removeAll { now.timeIntervalSince($0.timestamp) > Self.sessionTTL }
            sessionRing.append(SessionEntry(token: clean, bucket: bucket, timestamp: now))
            if sessionRing.count > Self.sessionCapacity {
                sessionRing.removeFirst(sessionRing.count - Self.sessionCapacity)
            }
        }
    }

    /// Query short-term session transitions (both 2-gram and 3-gram) from the
    /// in-memory ring buffer.
    public func sessionTransitions(
        after w1: String,
        previousWord w2: String = "",
        limit: Int = 8
    ) -> [(text: String, strength: Double, isTrigram: Bool)] {
        guard enabled, !w1.isEmpty, limit > 0 else { return [] }
        let now = Date()
        return cacheLock.withLock {
            let active = sessionRing.filter { now.timeIntervalSince($0.timestamp) <= Self.sessionTTL }
            guard active.count >= 2 else { return [] }
            var best: [String: (strength: Double, isTrigram: Bool)] = [:]
            for i in 0..<(active.count - 1) where active[i].token == w1 {
                let next = active[i + 1].token
                guard next != w1 else { continue }
                let age = max(0, now.timeIntervalSince(active[i + 1].timestamp))
                let recency = 1.0 / (1.0 + age / 90.0)
                let isTri = !w2.isEmpty && i > 0 && active[i - 1].token == w2
                let score = recency * (isTri ? 2.2 : 1.0)
                if let existing = best[next] {
                    best[next] = (existing.strength + score, existing.isTrigram || isTri)
                } else {
                    best[next] = (score, isTri)
                }
            }
            return best
                .map { (text: $0.key, strength: $0.value.strength, isTrigram: $0.value.isTrigram) }
                .sorted { lhs, rhs in
                    if lhs.isTrigram != rhs.isTrigram { return lhs.isTrigram }
                    if lhs.strength != rhs.strength { return lhs.strength > rhs.strength }
                    return lhs.text < rhs.text
                }
                .prefix(limit)
                .map { $0 }
        }
    }

    /// Split strictly on non-Han characters so punctuation, spaces, newlines
    /// and ASCII tokens break clauses and never produce cross-clause bigrams.
    private static func hanClauses(in text: String) -> [String] {
        var clauses: [String] = []
        var current = ""
        for character in text {
            if isHan(character) {
                current.append(character)
            } else if !current.isEmpty {
                clauses.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            clauses.append(current)
        }
        return clauses
    }

    private func observe(_ input: String, previous: String, code: String, spoken: Bool, delivered: String?) {
        guard enabled, !input.isEmpty else { return }
        let generation = defaults?.string(forKey: "personalVocabulary.generation")
        writer.async { [self] in
            guard enabled else { return }
            let text = String(input.prefix(4096))
            let words = Self.tokens(text, previous: previous)
            let now = Date()
            var updates: [Term] = []
            for word in words {
                if let delivered, !delivered.contains(word) { continue }
                guard let spelling = Self.spelling(word) else { continue }
                updates.append(Term(text: word, code: spelling.code, initials: spelling.initials,
                                    syllables: spelling.syllables, last: now))
            }
            guard !updates.isEmpty else { return }
            let typed = PinyinTypoCorrector.latinCode(from: code)
            modify { terms in
                guard enabled, generation == defaults?.string(forKey: "personalVocabulary.generation") else { return }
                for item in updates {
                    var term = terms[item.text] ?? item
                    term.last = now
                    if spoken {
                        term.spoken = min(32, term.spoken + 1)
                    } else {
                        term.typed = min(32, term.typed + 1)
                        // Do not persist arbitrary keystrokes, unconsumed suffixes
                        // or unrelated text alongside a selected word.
                        if item.text == text, typed != term.code, Self.near(typed, term.code) {
                            term.aliasCount = term.alias == typed ? min(8, term.aliasCount + 1) : 1
                            term.alias = typed
                        }
                    }
                    terms[item.text] = term
                }
            }
        }
    }

    /// A deletion directly following a selection cancels its positive vote.
    public func reject(_ word: String, previous: String) {
        guard enabled else { return }
        writer.async { [self] in
            let words = Self.tokens(word, previous: previous)
            modify { terms in
                for key in words {
                    guard var term = terms[key] else { continue }
                    term.typed = max(0, term.typed - 1)
                    term.aliasCount = max(0, term.aliasCount - 1)
                    terms[key] = term.typed + term.spoken == 0 ? nil : term
                }
            }
            if let from = Self.trailingHanWord(previous), let to = Self.cleanTargetToken(word) {
                let key = Self.transitionKey(from, to)
                modifyTransitions { map in
                    guard var item = map[key] else { return }
                    item.typed = max(0, item.typed - 1)
                    item.picked = max(0, item.picked - 1)
                    map[key] = (item.typed + item.spoken + item.picked) == 0 ? nil : item
                }
            }
        }
    }

    /// Local Qwen and Whisper only. Require independent uses before biasing a
    /// recognizer, and cap the prompt to keep past errors from feeding themselves.
    public func recognitionHints(limit: Int = 12) -> [String] {
        let now = Date()
        return snapshot(now).filter { $0.strength(now) >= 1.5 }
            .sorted {
                let a = $0.strength(now), b = $1.strength(now)
                if a == b { return $0.text.count > $1.text.count }
                return a > b
            }
            .prefix(max(0, limit)).map(\.text)
    }

    /// Current decayed unigram habit strength for a word (0 when absent or expired).
    public func wordStrength(for word: String) -> Double {
        guard enabled, !word.isEmpty else { return 0 }
        let now = Date()
        return cacheLock.withLock {
            refreshTermCacheLocked()
            guard let term = termMapCache[word],
                  now.timeIntervalSince(term.last) < Self.lifetime else { return 0 }
            return term.strength(now)
        }
    }

    /// Learned bigram transitions following `previous`, confirmed habits first.
    public func transitions(
        after previous: String,
        bucket: AppSceneBucket = .general,
        limit: Int = 12
    ) -> [TransitionHit] {
        guard enabled, !previous.isEmpty, limit > 0 else { return [] }
        let now = Date()
        let items = cacheLock.withLock { () -> [Transition] in
            refreshTransitionCacheLocked()
            return (transitionCache[previous] ?? []).filter {
                now.timeIntervalSince($0.last) < Self.lifetime && ($0.typed + $0.spoken + $0.picked) > 0
            }
        }
        return items
            .map {
                TransitionHit(
                    text: $0.to,
                    strength: $0.strength(now),
                    confirmed: $0.isConfirmed,
                    isDualSource: $0.isDualSource,
                    skipped: $0.skipped,
                    bucketBoost: $0.bucketBoost(for: bucket)
                )
            }
            .sorted { lhs, rhs in
                if lhs.confirmed != rhs.confirmed { return lhs.confirmed }
                let ls = lhs.strength + lhs.bucketBoost
                let rs = rhs.strength + rhs.bucketBoost
                if ls != rs { return ls > rs }
                return lhs.text < rhs.text
            }
            .prefix(limit)
            .map { $0 }
    }

    /// Post-commit next-word continuations from the user's personal vocabulary.
    /// Requires `strength >= 1.5` so a single one-off phrase never leaks as noise.
    public func continuations(
        afterCommitted committed: String,
        context: String = "",
        limit: Int = 9
    ) -> [(text: String, strength: Double)] {
        guard enabled, !committed.isEmpty, limit > 0 else { return [] }
        let now = Date()
        let tail = context.hasSuffix(committed) ? String(context.suffix(5)) : String(committed.suffix(5))
        var bestByText: [String: Double] = [:]
        for term in snapshot(now) {
            let strength = term.strength(now)
            guard strength >= 1.5, term.text.count >= 2 else { continue }
            for n in (1..<term.text.count).reversed() {
                if n == 1 && committed.count > 1 { continue }
                let prefix = term.text.prefix(n)
                guard tail.hasSuffix(prefix) else { continue }
                let rest = String(term.text.dropFirst(n))
                guard !rest.isEmpty else { continue }
                let score = strength + Double(n) * 0.5
                if let existing = bestByText[rest] {
                    if score > existing {
                        bestByText[rest] = score
                    }
                } else {
                    bestByText[rest] = score
                }
                break
            }
        }
        return bestByText
            .sorted { lhs, rhs in
                if lhs.value == rhs.value { return lhs.key < rhs.key }
                return lhs.value > rhs.value
            }
            .prefix(limit)
            .map { (text: $0.key, strength: $0.value) }
    }

    /// Apply after Core ML so the user's choices can affect a successful model
    /// prediction, not only its fallback. Never replace a Rime engine index.
    public func suggest(_ candidates: [RimeCandidate], raw: String, context: String) -> [RimeCandidate] {
        let query = PinyinTypoCorrector.latinCode(from: raw)
        guard (1...40).contains(query.count), raw.allSatisfy({ $0 == "'" || ($0.isASCII && $0.isLetter) }) else {
            return candidates
        }
        let now = Date()
        var matches: [(text: String, score: Double, promote: Bool)] = []
        let tail = String(context.suffix(5))
        for term in snapshot(now) {
            var text = term.text, code = term.code, initials = term.initials
            var continuation = false
            if !tail.isEmpty {
                for n in (1..<term.text.count).reversed() where tail.hasSuffix(term.text.prefix(n)) {
                    let rest = String(term.syllables.dropFirst(n).joined())
                    let short = String(term.initials.dropFirst(n))
                    if rest.hasPrefix(query) || short == query {
                        text = String(term.text.dropFirst(n))
                        code = rest
                        initials = short
                        continuation = true
                        break
                    }
                }
            }
            guard continuation || (query.count >= 2 && code.first == query.first) else { continue }
            let knownTypo = !continuation && query == term.alias && term.aliasCount > 0
            let exact = query == code
            let abbreviated = query == initials
            let quality: Double
            if exact { quality = 6 }
            else if knownTypo { quality = 5 }
            else if abbreviated { quality = 4 }
            else if code.hasPrefix(query) { quality = 3 }
            else if Self.near(query, code) { quality = 2 }
            else { continue }
            let strength = term.strength(now)
            let score = quality + min(4, log2(1 + strength)) + (continuation ? 4 : 0)
            let promote = strength >= 1.5 && (exact || (abbreviated && query.count >= 3)
                || (knownTypo && term.aliasCount >= 2) || continuation)
            matches.append((text, score, promote))
        }
        matches.sort { $0.score == $1.score ? $0.text < $1.text : $0.score > $1.score }
        var result = candidates
        var used = Set<String>()
        for match in matches where used.count < 2 {
            guard used.insert(match.text).inserted else { continue }
            let target = used.count == 1 && match.promote ? 0 : used.count
            if let index = result.firstIndex(where: { $0.text == match.text }) {
                if index > target { result.insert(result.remove(at: index), at: target) }
            } else {
                // A completion covers the entire current query, not the next
                // syllables of a longer composition.
                let row = RimeCandidate(text: match.text, engineIndex: -1, source: Self.candidateSource)
                result.insert(row, at: min(target, result.count))
            }
        }
        return result
    }

    /// One insertion, omission, substitution or adjacent transposition. A
    /// matching first letter and a minimum length keep short codes precise.
    private static func near(_ a: String, _ b: String) -> Bool {
        guard a.utf8.count >= 5, a.utf8.first == b.utf8.first,
              abs(a.utf8.count - b.utf8.count) <= 1 else { return false }
        let x = Array(a.utf8), y = Array(b.utf8)
        var i = 0
        while i < min(x.count, y.count), x[i] == y[i] { i += 1 }
        if i == min(x.count, y.count) { return x.count != y.count }
        if x.count > y.count { return x[(i+1)...] == y[i...] }
        if y.count > x.count { return x[i...] == y[(i+1)...] }
        if x[(i+1)...] == y[(i+1)...] { return true }
        return i+1 < x.count && x[i] == y[i+1] && x[i+1] == y[i] && x[(i+2)...] == y[(i+2)...]
    }

    // Writers serialize across Voice and IMK. Readers never wait on tokenization
    // or the file lock; atomic replacement changes the inode of the snapshot.
    private func read() -> [Term] {
        guard let data = try? Data(contentsOf: file),
              let rows = try? JSONDecoder().decode([Term].self, from: data) else { return [] }
        return rows.prefix(Self.capacity).filter {
            (2...6).contains($0.text.count) && $0.text.allSatisfy(Self.isHan)
                && $0.syllables.count == $0.text.count
                && (0...32).contains($0.typed) && (0...32).contains($0.spoken)
        }
    }

    private func refreshTermCacheLocked() {
        var metadata = stat()
        guard stat(file.path, &metadata) == 0 else {
            cache = []
            termMapCache = [:]
            cachedInode = nil
            return
        }
        if cachedInode != metadata.st_ino {
            let loaded = read()
            cache = loaded
            var map: [String: Term] = [:]
            map.reserveCapacity(loaded.count)
            for term in loaded {
                map[term.text] = term
            }
            termMapCache = map
            cachedInode = metadata.st_ino
        }
    }

    private func snapshot(_ now: Date) -> [Term] {
        guard enabled else { return [] }
        return cacheLock.withLock {
            refreshTermCacheLocked()
            return cache.filter { now.timeIntervalSince($0.last) < Self.lifetime }
        }
    }

    private func readTransitions() -> [Transition] {
        guard let data = try? Data(contentsOf: transitionsFile),
              let rows = try? JSONDecoder().decode([Transition].self, from: data) else { return [] }
        return rows.prefix(Self.transitionCapacity).filter {
            (1...4).contains($0.from.count)
                && $0.from.allSatisfy(Self.isHan)
                && $0.from != $0.to
                && Self.cleanTargetToken($0.to) != nil
                && (0...64).contains($0.typed) && (0...64).contains($0.spoken) && (0...64).contains($0.picked)
        }
    }

    private func refreshTransitionCacheLocked() {
        var metadata = stat()
        guard stat(transitionsFile.path, &metadata) == 0 else {
            transitionCache = [:]
            cachedTransitionInode = nil
            return
        }
        if cachedTransitionInode != metadata.st_ino {
            var grouped: [String: [Transition]] = [:]
            for item in readTransitions() {
                grouped[item.from, default: []].append(item)
            }
            transitionCache = grouped
            cachedTransitionInode = metadata.st_ino
        }
    }

    @discardableResult private func modifyTransitions(_ change: (inout [String: Transition]) -> Void) -> Bool {
        let dir = transitionsFile.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let fd = open(transitionsFile.path + ".lock", O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            guard flock(fd, LOCK_EX) == 0 else { return false }
            let now = Date()
            var map: [String: Transition] = [:]
            for item in readTransitions() where now.timeIntervalSince(item.last) < Self.lifetime {
                map[Self.transitionKey(item.from, item.to)] = item
            }
            change(&map)
            let ordered = map.values.sorted { lhs, rhs in
                if lhs.last != rhs.last { return lhs.last > rhs.last }
                let ls = lhs.strength(now), rs = rhs.strength(now)
                if ls != rs { return ls > rs }
                if lhs.from != rhs.from { return lhs.from < rhs.from }
                return lhs.to < rhs.to
            }
            try JSONEncoder().encode(Array(ordered.prefix(Self.transitionCapacity)))
                .write(to: transitionsFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: transitionsFile.path)
            return true
        } catch {
            return false
        }
    }

    @discardableResult private func modify(_ change: (inout [String: Term]) -> Void) -> Bool {
        let dir = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let fd = open(file.path + ".lock", O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            guard flock(fd, LOCK_EX) == 0 else { return false }
            let now = Date()
            var terms: [String: Term] = [:]
            for term in read() where now.timeIntervalSince(term.last) < Self.lifetime {
                terms[term.text] = term
            }
            change(&terms)
            let ordered = terms.values.sorted {
                if $0.last == $1.last { return $0.text < $1.text }
                return $0.last > $1.last
            }
            try JSONEncoder().encode(Array(ordered.prefix(Self.capacity))).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            return false
        }
    }

    public func clear() -> Bool {
        if let defaults {
            defaults.set(UUID().uuidString, forKey: "personalVocabulary.generation")
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("prediction.accepted.") {
                defaults.removeObject(forKey: key)
            }
        }
        return writer.sync {
            let termsOK = modify { $0.removeAll() }
            let transitionsOK = modifyTransitions { $0.removeAll() }
            cacheLock.withLock {
                cache = []
                termMapCache = [:]
                cachedInode = nil
                transitionCache = [:]
                cachedTransitionInode = nil
                sessionRing = []
                sessionSkipCounts = [:]
            }
            return termsOK && transitionsOK
        }
    }

    func flush() { writer.sync {} }
}
