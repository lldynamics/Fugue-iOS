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

// MARK: - Search Excerpt (Single & Multi-Term)

public struct SearchExcerpt: Sendable {
    public let before: String
    public let match: String
    public let after: String
    public let highlightTerms: [String]
    public var sourceRange: NSRange?

    public var fullSnippet: String {
        before + match + after
    }

    public init?(in text: String, query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !text.isEmpty else { return nil }

        if let range = text.localizedStandardRange(of: trimmed) {
            let start = text.index(range.lowerBound, offsetBy: -24, limitedBy: text.startIndex) ?? text.startIndex
            let end = text.index(range.upperBound, offsetBy: 64, limitedBy: text.endIndex) ?? text.endIndex
            before = (start == text.startIndex ? "" : "…") + text[start..<range.lowerBound]
            match = String(text[range])
            after = text[range.upperBound..<end] + (end == text.endIndex ? "" : "…")
            sourceRange = NSRange(start..<end, in: text)
            highlightTerms = [trimmed]
            return
        }

        let terms = SearchTokenizer.queryHighlightTerms(for: trimmed)
        guard terms.count > 1 else { return nil }
        var matchedRanges: [Range<String.Index>] = []
        for term in terms {
            guard let r = text.localizedStandardRange(of: term) else { return nil }
            matchedRanges.append(r)
        }
        guard let anchor = matchedRanges.min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        let start = text.index(anchor.lowerBound, offsetBy: -24, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(anchor.upperBound, offsetBy: 96, limitedBy: text.endIndex) ?? text.endIndex
        before = (start == text.startIndex ? "" : "…") + text[start..<anchor.lowerBound]
        match = String(text[anchor])
        after = text[anchor.upperBound..<end] + (end == text.endIndex ? "" : "…")
        sourceRange = NSRange(start..<end, in: text)
        highlightTerms = terms
    }

    public static func fallbackSnippet(in text: String, query: String) -> SearchExcerpt? {
        if let exact = SearchExcerpt(in: text, query: query) {
            return exact
        }
        let terms = SearchTokenizer.queryHighlightTerms(for: query)
        for term in terms {
            if let hit = SearchExcerpt(in: text, query: term) {
                return SearchExcerpt(
                    before: hit.before,
                    match: hit.match,
                    after: hit.after,
                    highlightTerms: terms,
                    sourceRange: hit.sourceRange
                )
            }
        }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let preview = String(clean.prefix(96)) + (clean.count > 96 ? "…" : "")
        return SearchExcerpt(before: "", match: "", after: preview, highlightTerms: terms)
    }

    public init(before: String, match: String, after: String, highlightTerms: [String], sourceRange: NSRange? = nil) {
        self.before = before
        self.match = match
        self.after = after
        self.highlightTerms = highlightTerms
        self.sourceRange = sourceRange
    }
}

// MARK: - Indexed Document & Query Types

public enum FTSIndexEntityType: String, Sendable {
    case conversation
    case message
    case bookChunk = "book_chunk"
}

/// Ephemeral payload passed during indexing. Body and aux texts are tokenized into the
/// contentless FTS5 index in flight and NEVER persisted in `search_meta`.
public struct FTSIndexedDocument: Sendable {
    public let docKey: String
    public let entityType: FTSIndexEntityType
    public let parentID: String
    public let itemID: String
    public let title: String
    public let subtitle: String
    public let rawBody: String
    public let rawAux: String
    public let folderTag: String?
    public let isBookmarked: Bool
    public let isOtherBranch: Bool
    public let role: String?
    public let speaker: String?
    public let chapterIndex: Int?
    public let utf16Offset: Int?
    public let createdAt: Date
    public let updatedAt: Date
    public let fingerprint: String

    public init(
        docKey: String,
        entityType: FTSIndexEntityType,
        parentID: String,
        itemID: String,
        title: String,
        subtitle: String,
        rawBody: String,
        rawAux: String,
        folderTag: String?,
        isBookmarked: Bool,
        isOtherBranch: Bool,
        role: String?,
        speaker: String?,
        chapterIndex: Int?,
        utf16Offset: Int?,
        createdAt: Date,
        updatedAt: Date,
        fingerprint: String
    ) {
        self.docKey = docKey
        self.entityType = entityType
        self.parentID = parentID
        self.itemID = itemID
        self.title = title
        self.subtitle = subtitle
        self.rawBody = rawBody
        self.rawAux = rawAux
        self.folderTag = folderTag
        self.isBookmarked = isBookmarked
        self.isOtherBranch = isOtherBranch
        self.role = role
        self.speaker = speaker
        self.chapterIndex = chapterIndex
        self.utf16Offset = utf16Offset
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.fingerprint = fingerprint
    }
}

/// Contentless hit record containing only identity, metadata, and BM25 score.
/// Callers hydrate full snippets for the Top-K winners from SwiftData / CAS.
public struct FTSHitRecord: Sendable {
    public let docKey: String
    public let entityType: FTSIndexEntityType
    public let parentID: String
    public let itemID: String
    public let title: String
    public let subtitle: String
    public let folderTag: String?
    public let isBookmarked: Bool
    public let isOtherBranch: Bool
    public let role: String?
    public let speaker: String?
    public let chapterIndex: Int?
    public let utf16Offset: Int?
    public let createdAt: Date
    public let updatedAt: Date
    public let bm25Score: Double
}

public struct RAGStoredChunk: Sendable {
    public let chunkID: String
    public let volumeID: UUID
    public let documentTitle: String
    public let sectionIndex: Int
    public let sectionTitle: String
    public let utf16Offset: Int
    public let utf16Length: Int
    public let rawText: String

    public init(
        chunkID: String,
        volumeID: UUID,
        documentTitle: String,
        sectionIndex: Int,
        sectionTitle: String,
        utf16Offset: Int,
        utf16Length: Int? = nil,
        rawText: String
    ) {
        self.chunkID = chunkID
        self.volumeID = volumeID
        self.documentTitle = documentTitle
        self.sectionIndex = sectionIndex
        self.sectionTitle = sectionTitle
        self.utf16Offset = utf16Offset
        self.utf16Length = utf16Length ?? rawText.utf16.count
        self.rawText = rawText
    }
}

public struct RAGLexicalCandidate: Sendable {
    public let chunkID: String
    public let volumeID: UUID
    public let documentTitle: String
    public let sectionIndex: Int
    public let sectionTitle: String
    public let utf16Offset: Int
    public let utf16Length: Int
    public let textHash: String
    public let bm25Rank: Double
}

public struct FullTextIndexStats: Equatable, Sendable {
    public var conversationCount: Int = 0
    public var messageCount: Int = 0
    public var bookChunkCount: Int = 0
    public var ragVolumeCount: Int = 0
    public var ragChunkCount: Int = 0
    public var databaseBytes: Int64 = 0

    public init() {}
}

public enum FTSDatabaseError: LocalizedError {
    case openFailed
    case statementFailed(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed:
            return String(localized: "无法打开全文检索索引库。")
        case .statementFailed(let detail):
            return String(localized: "索引查询准备失败：\(detail)")
        case .executionFailed(let detail):
            return String(localized: "索引操作失败：\(detail)")
        }
    }
}
