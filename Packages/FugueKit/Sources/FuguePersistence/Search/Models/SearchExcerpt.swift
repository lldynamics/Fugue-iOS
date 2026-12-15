import Foundation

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

    /// Parse once per search, including when none of the rows match.
    public struct Query: Sendable {
        public let text: String
        public let terms: [String]

        public init(_ raw: String) {
            text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            terms = SearchTokenizer.queryHighlightTerms(for: text)
        }
    }

    public init?(in text: String, query: String) {
        self.init(in: text, query: Query(query))
    }

    public init?(in text: String, query: Query) {
        guard !query.text.isEmpty, !text.isEmpty else { return nil }
        let anchor: Range<String.Index>
        let trailing: Int
        if let exact = text.localizedStandardRange(of: query.text) {
            anchor = exact
            highlightTerms = [query.text]
            trailing = 64
        } else {
            guard query.terms.count > 1 else { return nil }
            var earliest: Range<String.Index>?
            for term in query.terms {
                guard let range = text.localizedStandardRange(of: term) else { return nil }
                if range.lowerBound < (earliest?.lowerBound ?? text.endIndex) { earliest = range }
            }
            guard let earliest else { return nil }
            anchor = earliest
            highlightTerms = query.terms
            trailing = 96
        }
        let start = text.index(anchor.lowerBound, offsetBy: -24, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(anchor.upperBound, offsetBy: trailing, limitedBy: text.endIndex) ?? text.endIndex
        before = (start == text.startIndex ? "" : "…") + text[start..<anchor.lowerBound]
        match = String(text[anchor])
        after = text[anchor.upperBound..<end] + (end == text.endIndex ? "" : "…")
        sourceRange = NSRange(start..<end, in: text)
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
        let prefix = clean.prefix(96)
        let preview = String(prefix) + (prefix.endIndex < clean.endIndex ? "…" : "")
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
