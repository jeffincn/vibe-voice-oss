import Foundation
import NaturalLanguage
import Accelerate

/// An in-memory view of the active client, valid for one composition only.
/// The document is never part of personal vocabulary or an ASR prompt.
public final class WritingContext {
    public static let leftLimit = 2048
    public static let rightLimit = 512
    public static let source = "context"
    private let before: String
    private let after: String
    private let embedding: NLEmbedding?
    private lazy var anchors = topicVectors()

    public init(before: String, after: String, embedding: NLEmbedding?) {
        self.before = String(before.suffix(Self.leftLimit))
        self.after = String(after.prefix(Self.rightLimit))
        self.embedding = embedding
    }

    private func vector(_ word: String) -> [Double]? {
        guard let values = embedding?.vector(for: word) else { return nil }
        let length = sqrt(vDSP.dot(values, values))
        return length > 0 ? vDSP.divide(values, length) : nil
    }

    /// Sample both sides independently, including earlier paragraphs. Do not
    /// let a long recent paragraph displace every previous topic word.
    private func topicVectors() -> [[Double]] {
        guard embedding != nil else { return [] }
        var result: [[Double]] = []
        var seen = Set<String>()
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.simplifiedChinese)
        func collect(_ text: String, limit: Int, reverse: Bool) {
            tokenizer.string = text
            let ranges = tokenizer.tokens(for: text.startIndex..<text.endIndex)
            var added = 0
            for index in ranges.indices {
                let range = ranges[reverse ? ranges.count - 1 - index : index]
                let token = String(text[range])
                guard (2...8).contains(token.count), seen.insert(token).inserted,
                      let values = vector(token) else { continue }
                result.append(values)
                added += 1
                if added == limit { break }
            }
        }
        collect(after, limit: 8, reverse: false)
        collect(String(before.suffix(512)), limit: 10, reverse: true)
        collect(String(before.dropLast(min(before.count, 512))), limit: 8, reverse: true)
        return result
    }

    private func evidence(for word: String) -> Double {
        guard word.count >= 2 else { return 0 }
        if before.contains(word) || after.contains(word) { return 1 }
        guard let values = vector(word) else { return 0 }
        var closest = 0.0, next = 0.0
        for anchor in anchors {
            let similarity = vDSP.dot(values, anchor)
            if similarity > closest { next = closest; closest = similarity }
            else if similarity > next { next = similarity }
        }
        return closest + 0.12 * next
    }

    /// The compact dictionary keeps different cuts of a spelling together:
    /// fang-an / fan-gan, xian / xi-an. Also try a full word plus a single
    /// syllable on either side without enumerating every possible sentence.
    public func resolve(_ rows: [RimeCandidate], raw: String, lexicon: PinyinLexicon = .shared) -> [RimeCandidate] {
        guard (!before.isEmpty || !after.isEmpty), (4...18).contains(raw.utf8.count),
              raw.utf8.allSatisfy({ (97...122).contains($0) }), lexicon.isReady else { return rows }
        var scores: [String: Double] = [:]
        func consider(_ code: String, prefix: String = "", suffix: String = "") {
            let joined = !prefix.isEmpty || !suffix.isEmpty
            for entry in lexicon.entries(forCompactCode: code).prefix(16) where entry.text.count > 1 {
                let text = prefix + entry.text + suffix
                let score = evidence(for: entry.text) - (joined ? 0.085 : 0)
                scores[text] = max(scores[text] ?? 0, score)
            }
        }
        consider(raw)
        if raw.count >= 6 {
            for n in 1...min(6, raw.count - 4) {
                let left = String(raw.prefix(n)), right = String(raw.suffix(n))
                if PinyinSyllableTable.isSyllable(right),
                   let end = lexicon.bestEntry(forCompactCode: right), end.text.count == 1 {
                    consider(String(raw.dropLast(n)), suffix: end.text)
                }
                if PinyinSyllableTable.isSyllable(left),
                   let start = lexicon.bestEntry(forCompactCode: left), start.text.count == 1 {
                    consider(String(raw.dropFirst(n)), prefix: start.text)
                }
            }
        }
        let ranked = scores.sorted { $0.value > $1.value }
        guard let best = ranked.first, best.value >= 0.50,
              best.value - (ranked.dropFirst().first?.value ?? 0) >= 0.075 else { return rows }
        var result = rows
        if let index = result.firstIndex(where: { $0.text == best.key }) {
            result.insert(result.remove(at: index), at: 0)
        } else {
            result.insert(RimeCandidate(text: best.key, engineIndex: -1, source: Self.source), at: 0)
        }
        return result
    }
}
