import Foundation
import FugueCore
import FuguePersistence

/// Fast, off-main-actor full-text search scoped to a single book volume and optional
/// anti-spoiler chapter boundary.
enum BookInTextSearch {
    struct Match: Identifiable, Hashable, Sendable {
        let id: String
        let chapterIndex: Int
        let chapterTitle: String
        let utf16Offset: Int
        let before: String
        let matched: String
        let after: String
        let citation: ReadingCitation
    }

    struct SearchResult: Equatable, Sendable {
        let matches: [Match]
        let truncated: Bool

        static let empty = SearchResult(matches: [], truncated: false)
    }

    static let defaultLimit = 120

    static func search(
        query: String,
        volumeID: UUID,
        bookTitle: String,
        manifest: [BookChapterMeta],
        throughChapter: Int?,
        maxMatches: Int = defaultLimit,
        store: CASBlobStore = .shared
    ) throws -> SearchResult {
        try search(
            query: query,
            volumeID: volumeID,
            bookTitle: bookTitle,
            chapterTitles: manifest.map(\.title),
            throughChapter: throughChapter,
            maxMatches: maxMatches
        ) { index in
            store.loadText(forDigest: manifest[index].blobDigest)
        }
    }

    static func search(
        query: String,
        volumeID: UUID,
        bookTitle: String,
        chapters: [BookChapter],
        throughChapter: Int?,
        maxMatches: Int = defaultLimit
    ) throws -> SearchResult {
        try search(
            query: query,
            volumeID: volumeID,
            bookTitle: bookTitle,
            chapterTitles: chapters.map(\.title),
            throughChapter: throughChapter,
            maxMatches: maxMatches
        ) { index in
            chapters[index].text
        }
    }

    private static func search(
        query: String,
        volumeID: UUID,
        bookTitle: String,
        chapterTitles: [String],
        throughChapter: Int?,
        maxMatches: Int,
        loadText: (Int) -> String?
    ) throws -> SearchResult {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !chapterTitles.isEmpty, maxMatches > 0 else {
            return .empty
        }

        let upperBound: Int
        if let throughChapter {
            guard chapterTitles.indices.contains(throughChapter) else { return .empty }
            upperBound = throughChapter
        } else {
            upperBound = chapterTitles.count - 1
        }

        var matches: [Match] = []
        var truncated = false
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

        for chapterIndex in 0...upperBound {
            try Task.checkCancellation()
            guard let text = loadText(chapterIndex), !text.isEmpty else { continue }
            let chapterTitle = chapterTitles[chapterIndex]
            var searchStart = text.startIndex
            var utf16Cursor = 0
            var previousIndex = text.startIndex

            while searchStart < text.endIndex,
                  let range = text.range(of: cleaned, options: options, range: searchStart..<text.endIndex) {
                if matches.count.isMultiple(of: 32) {
                    try Task.checkCancellation()
                }
                if matches.count >= maxMatches {
                    truncated = true
                    break
                }

                utf16Cursor += text[previousIndex..<range.lowerBound].utf16.count
                previousIndex = range.lowerBound

                let lineBounds = citationBounds(in: text, around: range)
                let snippet = buildSnippet(in: text, matchRange: range, lineBounds: lineBounds)
                let citationSlice = buildCitationSlice(
                    in: text,
                    matchRange: range,
                    matchUTF16Offset: utf16Cursor,
                    lineBounds: lineBounds
                )

                let citation = ReadingCitation(
                    KnowledgePassage(
                        id: matches.count + 1,
                        volumeID: volumeID,
                        documentTitle: bookTitle,
                        sectionTitle: chapterTitle,
                        excerpt: citationSlice.excerpt,
                        chapterIndex: chapterIndex,
                        utf16Offset: citationSlice.utf16Offset
                    )
                )

                matches.append(
                    Match(
                        id: "\(chapterIndex):\(utf16Cursor)",
                        chapterIndex: chapterIndex,
                        chapterTitle: chapterTitle,
                        utf16Offset: utf16Cursor,
                        before: snippet.before,
                        matched: snippet.matched,
                        after: snippet.after,
                        citation: citation
                    )
                )

                searchStart = range.upperBound > searchStart
                    ? range.upperBound
                    : text.index(after: searchStart)
            }

            if truncated { break }
        }

        return SearchResult(matches: matches, truncated: truncated)
    }

    // Don't walk an entire unbroken chapter twice for each hit. The snippet is
    // narrower than this citation window, so it still knows when to show "…".
    private static func citationBounds(
        in text: String,
        around range: Range<String.Index>
    ) -> Range<String.Index> {
        var lineStart = range.lowerBound
        for _ in 0..<48 {
            guard lineStart > text.startIndex else { break }
            let prev = text.index(before: lineStart)
            if text[prev].isNewline { break }
            lineStart = prev
        }
        var lineEnd = range.upperBound
        for _ in 0..<120 {
            guard lineEnd < text.endIndex, !text[lineEnd].isNewline else { break }
            lineEnd = text.index(after: lineEnd)
        }
        return lineStart..<lineEnd
    }

    private static func buildSnippet(
        in text: String,
        matchRange: Range<String.Index>,
        lineBounds: Range<String.Index>
    ) -> (before: String, matched: String, after: String) {
        let beforeLimit = text.index(matchRange.lowerBound, offsetBy: -26, limitedBy: lineBounds.lowerBound) ?? lineBounds.lowerBound
        let afterLimit = text.index(matchRange.upperBound, offsetBy: 60, limitedBy: lineBounds.upperBound) ?? lineBounds.upperBound

        let rawBefore = String(text[beforeLimit..<matchRange.lowerBound]).replacingOccurrences(of: "\n", with: " ")
        let rawMatched = String(text[matchRange]).replacingOccurrences(of: "\n", with: " ")
        let rawAfter = String(text[matchRange.upperBound..<afterLimit]).replacingOccurrences(of: "\n", with: " ")

        let leading = beforeLimit > lineBounds.lowerBound ? "…" + rawBefore : rawBefore.trimmingCharacters(in: .whitespaces)
        let trailing = afterLimit < lineBounds.upperBound ? rawAfter + "…" : rawAfter.trimmingCharacters(in: .whitespaces)
        return (leading, rawMatched, trailing)
    }

    /// Captures a bounded same-line excerpt around the match so highlighting and follow-up quoting
    /// carry full local context while preserving an exact UTF-16 offset for `BookReadingPage.make`.
    private static func buildCitationSlice(
        in text: String,
        matchRange: Range<String.Index>,
        matchUTF16Offset: Int,
        lineBounds: Range<String.Index>
    ) -> (excerpt: String, utf16Offset: Int) {
        let prefixDelta = text[lineBounds.lowerBound..<matchRange.lowerBound].utf16.count
        let slice = String(text[lineBounds])
        let trimmedLeading = slice.prefix(while: \.isWhitespace)
        let trimmedTrailing = slice.reversed().prefix(while: \.isWhitespace)
        let trimStartOffset = trimmedLeading.utf16.count
        let trimEndCount = trimmedTrailing.count

        let trimmedStartIndex = slice.index(slice.startIndex, offsetBy: trimmedLeading.count)
        let trimmedEndIndex = slice.index(slice.endIndex, offsetBy: -trimEndCount, limitedBy: trimmedStartIndex) ?? trimmedStartIndex
        let cleaned = String(slice[trimmedStartIndex..<trimmedEndIndex])

        if cleaned.isEmpty {
            return (String(text[matchRange]), matchUTF16Offset)
        }
        return (cleaned, max(0, matchUTF16Offset - prefixDelta + trimStartOffset))
    }
}
