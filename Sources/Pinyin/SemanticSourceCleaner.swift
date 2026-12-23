import Foundation
import NaturalLanguage

/// Cleans spoken dictation and LLM-formatted semantic text before it enters
/// `PersonalVocabulary` transitions.
///
/// Goals:
/// - Strict clause splitting so punctuation/newlines never create cross-clause bigrams.
/// - Drop oral fillers and bare function-word targets (`的/了/呢/啊/嗯/呃/那个/就是/...`).
/// - Preserve controlled bilingual technical tokens (`latency`, `benchmark`, `PR`, `API`, etc.)
///   while rejecting URLs, emails, paths, numbers, and secret-like alphanumeric strings.
public enum SemanticSourceCleaner {
    public static let stopwords: Set<String> = [
        "的", "了", "呢", "啊", "吧", "吗", "啦", "哦", "哈", "呀", "哇",
        "嗯", "呃", "唉", "嘿", "哎", "呗", "嘛", "咯", "哟",
        "着", "过", "之", "其", "均", "您",
        "那个", "这个", "就是", "然后", "什么的", "之类的", "怎么说", "我觉得", "其实吧",
    ]

    public static let sentenceEndingParticles: Set<String> = [
        "啊", "呢", "吧", "吗", "啦", "哦", "哈", "呀", "哇", "呗", "嘛", "咯", "哟", "哎",
    ]

    public static func isStopword(_ text: String) -> Bool {
        stopwords.contains(text)
    }

    public static func isSentenceEndingParticle(_ text: String) -> Bool {
        guard text.count == 1 else { return false }
        return sentenceEndingParticles.contains(text)
    }

    public static func isHan(_ c: Character) -> Bool {
        guard c.unicodeScalars.count == 1, let value = c.unicodeScalars.first?.value else { return false }
        return (0x3400...0x9fff).contains(value)
    }

    /// True when `token` is a safe, controlled English/mixed technical term
    /// suitable as a bilingual association target (never emails, URLs, digits, or secrets).
    public static func isSafeBilingualTarget(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...24).contains(trimmed.count) else { return false }
        guard let first = trimmed.first, first.isASCII, first.isLetter else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http") || lower.contains("://") || lower.contains("@") || lower.contains("/") {
            return false
        }
        var digitCount = 0
        var letterCount = 0
        for ch in trimmed {
            if ch.isASCII && ch.isLetter {
                letterCount += 1
            } else if ch.isASCII && ch.isNumber {
                digitCount += 1
            } else if ch == "." || ch == "_" || ch == "-" || ch == "+" || ch == " " {
                continue
            } else {
                return false
            }
        }
        guard letterCount >= 2 else { return false }
        // Reject secret/hash-like alphanumeric strings.
        if trimmed.count >= 16 && digitCount >= 4 { return false }
        if trimmed.count >= 8 && digitCount > letterCount { return false }
        return true
    }

    /// Extract clean `(from, to)` transitions from a single dictated/formatted utterance.
    public static func extractTransitions(
        transcript: String,
        delivered: String,
        allowBilingual: Bool = true,
        knownEnglishTokens: Set<String> = [],
        protectedHanTerms: Set<String> = [],
        maxPairs: Int = 64
    ) -> [(from: String, to: String)] {
        guard !transcript.isEmpty, !delivered.isEmpty, maxPairs > 0 else { return [] }
        let text = String(delivered.prefix(4096))
        let lowerTranscript = transcript.lowercased()
        let lowerKnownEnglish = Set(knownEnglishTokens.map { $0.lowercased() })

        let clauses = splitClauses(text, allowBilingual: allowBilingual)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.simplifiedChinese)

        var pairs: [(from: String, to: String)] = []
        var seen = Set<String>()

        for clause in clauses {
            let rawTokens = tokenizeClause(
                clause,
                tokenizer: tokenizer,
                allowBilingual: allowBilingual,
                lowerKnownEnglish: lowerKnownEnglish
            )
            let tokens = protectedHanTerms.isEmpty
                ? rawTokens
                : mergeProtectedHanTerms(rawTokens, protected: protectedHanTerms)
            guard tokens.count >= 2 else { continue }
            for i in 0..<(tokens.count - 1) {
                let from = tokens[i]
                let to = tokens[i + 1]
                guard !from.isEmpty, !to.isEmpty, from != to else { continue }
                // Source must be a 1–4 char Han word.
                guard (1...4).contains(from.count), from.allSatisfy(isHan) else { continue }
                // Drop filler/stopword edges so oral tics never pollute associations.
                if stopwords.contains(to) || stopwords.contains(from) { continue }

                let toIsHan = to.allSatisfy(isHan)
                if toIsHan {
                    guard (1...4).contains(to.count) else { continue }
                    guard transcript.contains(from), transcript.contains(to) else { continue }
                } else {
                    guard allowBilingual, isSafeBilingualTarget(to) else { continue }
                    guard transcript.contains(from), lowerTranscript.contains(to.lowercased()) else { continue }
                }

                let key = "\(from)\u{1f}\(to)"
                guard seen.insert(key).inserted else { continue }
                pairs.append((from: from, to: to))
                if pairs.count >= maxPairs { return pairs }
            }
        }
        return pairs
    }

    private struct ClauseSpan {
        let text: String
        let isHan: Bool
    }

    /// Break strictly on sentence punctuation, newlines, emails/URLs; allow spaces
    /// inside a clause to connect Chinese verbs with a following controlled English token.
    private static func splitClauses(_ text: String, allowBilingual: Bool) -> [[ClauseSpan]] {
        var clauses: [[ClauseSpan]] = []
        var currentSpans: [ClauseSpan] = []
        var buffer = ""
        var bufferIsHan = false

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            let trimmed = buffer.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                currentSpans.append(ClauseSpan(text: trimmed, isHan: bufferIsHan))
            }
            buffer = ""
        }

        func flushClause() {
            flushBuffer()
            if !currentSpans.isEmpty {
                clauses.append(currentSpans)
                currentSpans = []
            }
        }

        for ch in text {
            if isHan(ch) {
                if !buffer.isEmpty && !bufferIsHan {
                    flushBuffer()
                }
                bufferIsHan = true
                buffer.append(ch)
            } else if allowBilingual && ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-" || ch == "+" || ch == ".") {
                if !buffer.isEmpty && bufferIsHan {
                    flushBuffer()
                }
                bufferIsHan = false
                buffer.append(ch)
            } else if allowBilingual && (ch == " " || ch == "\t") {
                flushBuffer()
            } else {
                flushClause()
            }
        }
        flushClause()
        return clauses
    }

    private static func tokenizeClause(
        _ spans: [ClauseSpan],
        tokenizer: NLTokenizer,
        allowBilingual: Bool,
        lowerKnownEnglish: Set<String>
    ) -> [String] {
        var tokens: [String] = []
        for span in spans {
            if span.isHan {
                tokenizer.string = span.text
                var cursor = span.text.startIndex
                tokenizer.enumerateTokens(in: span.text.startIndex..<span.text.endIndex) { range, _ in
                    if range.lowerBound != cursor && !tokens.isEmpty {
                        tokens.append("")
                    }
                    let tok = String(span.text[range])
                    if (1...4).contains(tok.count), tok.allSatisfy(isHan) {
                        tokens.append(tok)
                    } else if !tokens.isEmpty {
                        tokens.append("")
                    }
                    cursor = range.upperBound
                    return true
                }
            } else if allowBilingual {
                let candidate = span.text.trimmingCharacters(in: CharacterSet(charactersIn: "._-+"))
                let isKnown = lowerKnownEnglish.contains(candidate.lowercased())
                if (isKnown || isSafeBilingualTarget(candidate)) && candidate.count >= 2 {
                    tokens.append(candidate)
                } else if !tokens.isEmpty {
                    tokens.append("")
                }
            }
        }
        return tokens
    }

    /// Re-merge adjacent single/short Han tokens when they form a known
    /// protected compound that `NLTokenizer` split (e.g. `["南", "坡"]` → `["南坡"]`).
    private static func mergeProtectedHanTerms(_ tokens: [String], protected: Set<String>) -> [String] {
        guard tokens.count >= 2 else { return tokens }
        var out: [String] = []
        out.reserveCapacity(tokens.count)
        var i = 0
        while i < tokens.count {
            var matchedLen = 0
            var matchedWord = ""
            let maxSpan = min(4, tokens.count - i)
            if maxSpan >= 2 {
                for span in stride(from: maxSpan, through: 2, by: -1) {
                    var valid = true
                    var joined = ""
                    for j in i..<(i + span) {
                        let tok = tokens[j]
                        if tok.isEmpty || !tok.allSatisfy(isHan) {
                            valid = false
                            break
                        }
                        joined += tok
                    }
                    if valid, (2...4).contains(joined.count), protected.contains(joined) {
                        matchedLen = span
                        matchedWord = joined
                        break
                    }
                }
            }
            if matchedLen > 0 {
                out.append(matchedWord)
                i += matchedLen
            } else {
                out.append(tokens[i])
                i += 1
            }
        }
        return out
    }
}
