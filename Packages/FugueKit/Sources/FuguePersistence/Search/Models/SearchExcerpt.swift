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
