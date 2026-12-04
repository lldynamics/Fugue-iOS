import Foundation

// MARK: - CJK + Latin Search Tokenizer

public enum SearchTokenizer {
    public struct ParsedQuery: Equatable, Sendable {
        public let ftsMatchExpression: String
        public let highlightTerms: [String]

        public var isEmpty: Bool {
            ftsMatchExpression.isEmpty
        }

        public init(ftsMatchExpression: String, highlightTerms: [String]) {
            self.ftsMatchExpression = ftsMatchExpression
            self.highlightTerms = highlightTerms
        }
    }

    public static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x3040...0x309F,
             0x30A0...0x30FF,
             0xAC00...0xD7AF,
             0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    /// Converts raw text into space-separated tokens compatible with SQLite FTS5 `unicode61`.
    public static func indexText(_ raw: String, maxCharacters: Int = 120_000) -> String {
        guard !raw.isEmpty else { return "" }
        let bounded = raw.count > maxCharacters ? String(raw.prefix(maxCharacters)) : raw
        let lowered = bounded.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)

        var tokens: [String] = []
        tokens.reserveCapacity(min(lowered.count, 4096))

        var latinWord = ""
        var cjkRun: [Character] = []

        func flushLatin() {
            if !latinWord.isEmpty {
                tokens.append(latinWord)
                latinWord.removeAll(keepingCapacity: true)
            }
        }

        func flushCJK() {
            guard !cjkRun.isEmpty else { return }
            for ch in cjkRun {
                tokens.append(String(ch))
            }
            if cjkRun.count >= 2 {
                for i in 0..<(cjkRun.count - 1) {
                    tokens.append(String([cjkRun[i], cjkRun[i + 1]]))
                }
            }
            cjkRun.removeAll(keepingCapacity: true)
        }

        for ch in lowered {
            if let scalar = ch.unicodeScalars.first, isCJK(scalar) {
                flushLatin()
                cjkRun.append(ch)
            } else if ch.isLetter || ch.isNumber {
                flushCJK()
                latinWord.append(ch)
            } else {
                flushLatin()
                flushCJK()
            }
        }
        flushLatin()
        flushCJK()
        return tokens.joined(separator: " ")
    }

    public static func queryHighlightTerms(for rawQuery: String) -> [String] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var seen = Set<String>()
        var terms: [String] = []
        for rawPart in trimmed.split(whereSeparator: \.isWhitespace) {
            let clean = String(rawPart).trimmingCharacters(
                in: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "-_."))
            )
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                terms.append(clean)
            }
            if terms.count >= 12 { break }
        }
        return terms.isEmpty ? [trimmed] : terms
    }

    public static func parseQuery(_ rawQuery: String, useOR: Bool = false) -> ParsedQuery {
        let highlightTerms = queryHighlightTerms(for: rawQuery)
        guard !highlightTerms.isEmpty else {
            return ParsedQuery(ftsMatchExpression: "", highlightTerms: [])
        }

        let joiner = useOR ? " OR " : " AND "
        var groupClauses: [String] = []
        for term in highlightTerms {
            let folded = term.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            var subClauses: [String] = []
            var latinWord = ""
            var cjkRun: [Character] = []

            func flushLatin() {
                guard !latinWord.isEmpty else { return }
                let escaped = ftsQuoted(latinWord)
                subClauses.append(latinWord.count >= 2 ? "\(escaped)*" : escaped)
                latinWord.removeAll(keepingCapacity: true)
            }

            func flushCJK() {
                guard !cjkRun.isEmpty else { return }
                if cjkRun.count == 1 {
                    subClauses.append(ftsQuoted(String(cjkRun[0])))
                } else {
                    for i in 0..<(cjkRun.count - 1) {
                        subClauses.append(ftsQuoted(String([cjkRun[i], cjkRun[i + 1]])))
                    }
                }
                cjkRun.removeAll(keepingCapacity: true)
            }

            for ch in folded {
                if let scalar = ch.unicodeScalars.first, isCJK(scalar) {
                    flushLatin()
                    cjkRun.append(ch)
                } else if ch.isLetter || ch.isNumber {
                    flushCJK()
                    latinWord.append(ch)
                } else {
                    flushLatin()
                    flushCJK()
                }
            }
            flushLatin()
            flushCJK()

            if subClauses.count == 1 {
                groupClauses.append(subClauses[0])
            } else if subClauses.count > 1 {
                groupClauses.append("(" + subClauses.joined(separator: joiner) + ")")
            }
        }

        return ParsedQuery(
            ftsMatchExpression: groupClauses.joined(separator: joiner),
            highlightTerms: highlightTerms
        )
    }

    public static func matchesAllTerms(in text: String, query: String) -> Bool {
        let terms = queryHighlightTerms(for: query)
        guard !terms.isEmpty, !text.isEmpty else { return false }
        return terms.allSatisfy { text.localizedStandardRange(of: $0) != nil }
    }

    private static func ftsQuoted(_ token: String) -> String {
        let safe = token.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(safe)\""
    }
}
