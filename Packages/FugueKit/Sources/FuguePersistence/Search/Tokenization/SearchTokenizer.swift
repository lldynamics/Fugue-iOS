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

    private static let queryTrimCharacters = CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "-_."))

    /// Converts raw text into space-separated tokens compatible with SQLite FTS5 `unicode61`.
    public static func indexText(_ raw: String, maxCharacters: Int = 120_000) -> String {
        guard !raw.isEmpty, maxCharacters > 0 else { return "" }
        let bounded = raw.utf8.count > maxCharacters ? String(raw.prefix(maxCharacters)) : raw
        let lowered = bounded.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)

        var output = ""
        output.reserveCapacity(min(lowered.utf8.count * 3, 262_144))

        scanTokenRuns(in: lowered) { latinWord in
            if !output.isEmpty { output.append(" ") }
            output.append(latinWord)
        } onCJK: { cjkRun in
            for ch in cjkRun {
                if !output.isEmpty { output.append(" ") }
                output.append(ch)
            }
            if cjkRun.count >= 2 {
                for i in 0..<(cjkRun.count - 1) {
                    output.append(" ")
                    output.append(cjkRun[i])
                    output.append(cjkRun[i + 1])
                }
            }
        }
        return output
    }

    public static let maximumQueryPartLength = 64
    public static let maximumQueryClauses = 32

    public static func queryHighlightTerms(for rawQuery: String) -> [String] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var seen = Set<String>()
        var terms: [String] = []
        for rawPart in trimmed.split(whereSeparator: \.isWhitespace) {
            let clean = String(rawPart.prefix(maximumQueryPartLength)).trimmingCharacters(in: queryTrimCharacters)
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                terms.append(clean)
            }
            if terms.count >= 12 { break }
        }
        return terms.isEmpty ? [String(trimmed.prefix(maximumQueryPartLength))] : terms
    }

    public static func parseQuery(_ rawQuery: String, useOR: Bool = false) -> ParsedQuery {
        let highlightTerms = queryHighlightTerms(for: rawQuery)
        guard !highlightTerms.isEmpty else {
            return ParsedQuery(ftsMatchExpression: "", highlightTerms: [])
        }

        let joiner = useOR ? " OR " : " AND "
        var groupClauses: [String] = []
        var totalClauses = 0
        for term in highlightTerms {
            guard totalClauses < maximumQueryClauses else { break }
            let folded = term.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            var subClauses: [String] = []
            scanTokenRuns(in: folded) { latinWord in
                guard totalClauses < maximumQueryClauses else { return }
                let escaped = ftsQuoted(latinWord)
                subClauses.append(latinWord.count >= 2 ? "\(escaped)*" : escaped)
                totalClauses += 1
            } onCJK: { cjkRun in
                if cjkRun.count == 1 {
                    guard totalClauses < maximumQueryClauses else { return }
                    subClauses.append(ftsQuoted(String(cjkRun[0])))
                    totalClauses += 1
                } else {
                    for i in 0..<(cjkRun.count - 1) {
                        guard totalClauses < maximumQueryClauses else { break }
                        subClauses.append(ftsQuoted(String([cjkRun[i], cjkRun[i + 1]])))
                        totalClauses += 1
                    }
                }
            }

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

    private static func scanTokenRuns(
        in text: String,
        onLatin: (String) -> Void,
        onCJK: ([Character]) -> Void
    ) {
        var latinWord = ""
        latinWord.reserveCapacity(32)
        var cjkRun: [Character] = []
        cjkRun.reserveCapacity(64)

        func flushLatin() {
            if !latinWord.isEmpty {
                onLatin(latinWord)
                latinWord.removeAll(keepingCapacity: true)
            }
        }

        func flushCJK() {
            if !cjkRun.isEmpty {
                onCJK(cjkRun)
                cjkRun.removeAll(keepingCapacity: true)
            }
        }

        for ch in text {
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
    }

    private static func ftsQuoted(_ token: String) -> String {
        let safe = token.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(safe)\""
    }
}
