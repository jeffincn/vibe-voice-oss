import Foundation
import NaturalLanguage
import Darwin

/// Both input processes contribute the same small vocabulary. Never feed this
/// store into a remote model, the editable project lexicon, or a document log.
public final class PersonalVocabulary: @unchecked Sendable {
    public static let shared = PersonalVocabulary()
    public static let candidateSource = "personal"
    private static let capacity = 768
    private static let lifetime: TimeInterval = 90 * 86_400
    private static let disabledKey = "personalVocabulary.disabled"

    private let file: URL
    private let defaults: UserDefaults?
    private let writer = DispatchQueue(label: "app.linghan.vocabulary", qos: .utility)
    private let cacheLock = NSLock()
    private var cachedInode: ino_t?
    private var cache: [Term] = []

    public init(directory: URL? = nil, defaults: UserDefaults? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VibeVoiceOSS/PersonalVocabulary", isDirectory: true)
        file = base.appendingPathComponent("terms.v1.json")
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
    public func accept(_ word: String, code: String, previous: String = "") {
        observe(word, previous: previous, code: code, spoken: false, delivered: nil)
    }

    /// Count ASR terms only if they survived post-processing and delivery.
    public func hear(_ transcript: String, delivered: String) {
        observe(transcript, previous: "", code: "", spoken: true, delivered: delivered)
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

    private func snapshot(_ now: Date) -> [Term] {
        guard enabled else { return [] }
        return cacheLock.withLock {
            var metadata = stat()
            guard stat(file.path, &metadata) == 0 else {
                cache = []
                cachedInode = nil
                return []
            }
            if cachedInode != metadata.st_ino {
                cache = read()
                cachedInode = metadata.st_ino
            }
            return cache.filter { now.timeIntervalSince($0.last) < Self.lifetime }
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
        return writer.sync { modify { $0.removeAll() } }
    }

    func flush() { writer.sync {} }
}
