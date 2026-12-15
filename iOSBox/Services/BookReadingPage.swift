import Foundation
import FugueCore
import FuguePersistence

/// Local provenance only: this identity is never appended to a model prompt.
enum QuoteOrigin: Codable, Equatable, Hashable, Sendable {
    case message(conversationID: UUID, messageID: UUID)
    case book(ReadingCitation)
}

struct ReadingCitation: Codable, Equatable, Hashable, Sendable {
    let volumeID: UUID
    let documentTitle: String
    let chapter: String
    let chapterIndex: Int?
    let utf16Offset: Int?
    let excerpt: String
    var number: Int

    init(_ passage: KnowledgePassage) {
        volumeID = passage.volumeID; documentTitle = passage.documentTitle; chapter = passage.sectionTitle
        chapterIndex = passage.chapterIndex; utf16Offset = passage.utf16Offset; excerpt = passage.excerpt; number = passage.id
    }

    init(_ part: BookExcerpt, in volumeID: UUID, number: Int, documentTitle: String = "") {
        self.volumeID = volumeID; self.documentTitle = documentTitle; chapter = part.chapter
        chapterIndex = part.chapterIndex; utf16Offset = part.utf16Offset; excerpt = part.text; self.number = number
    }

    var quoteHeading: String { "《\(documentTitle)》 · \(chapter)" }
    var quotedText: String { "\(quoteHeading)\n\(excerpt)" }

    func selecting(_ range: NSRange?) -> Self? {
        guard let range, range.length > 0, let substring = Range(range, in: excerpt), let utf16Offset, let chapterIndex else { return nil }
        let (offset, overflow) = utf16Offset.addingReportingOverflow(range.location)
        guard !overflow, Self.validLocation(index: chapterIndex, offset: offset) != nil else { return nil }
        return Self(KnowledgePassage(id: number, volumeID: volumeID, documentTitle: documentTitle, sectionTitle: chapter,
            excerpt: String(excerpt[substring]), chapterIndex: chapterIndex, utf16Offset: offset))
    }

    var marker: String { Self.marker(document: documentTitle, chapter: chapter, index: chapterIndex, offset: utf16Offset) }

    static func validLocation(index: Int?, offset: Int?) -> (index: Int, offset: Int)? {
        guard let index, let offset, (0..<BookManuscript.maximumChapters).contains(index),
              (0..<BookManuscript.maximumTextBytes).contains(offset) else { return nil }
        return (index, offset)
    }

    private static let markerReplacements: [Character: Character] = [
        "[": "［", "]": "］", "*": "＊", "_": "＿", "`": "｀", "\\": "＼", "|": "｜", "<": "＜", ">": "＞", "&": "＆"
    ]

    /// The location still identifies the same passage if a later tool call reorders search results.
    static func marker(document: String, chapter: String, index: Int?, offset: Int?) -> String {
        let location = validLocation(index: index, offset: offset).map { " #\($0.index + 1).\($0.offset)" } ?? ""
        func label(_ title: String) -> String {
            String(title.map { markerReplacements[$0] ?? $0 }).split(whereSeparator: \.isNewline).joined(separator: " ")
        }
        return "[\(label(document)) · \(label(chapter))\(location)]"
    }
}

struct ReadingRequest { let id = UUID(); var chapter: Int?; var citation: ReadingCitation?; var paragraph: Int? = nil }

/// Iterates original string slices without allocating an array for every newline in the book.
struct BookTextLines: Sequence, IteratorProtocol {
    private var remaining: Substring

    init(_ text: String) { remaining = text[...] }

    mutating func next() -> Substring? {
        remaining = remaining.drop(while: \.isNewline)
        guard !remaining.isEmpty else { return nil }
        let line = remaining.prefix(while: { !$0.isNewline })
        remaining = remaining[line.endIndex...]
        return line
    }
}

struct BookReadingPlace { var volumeID: UUID?; var chapter = 0; var paragraph: Int? = 0; var lastRequest: UUID? }

struct BookReadingPage: Sendable {
    struct Paragraph: Identifiable, Sendable {
        let id: Int; let text: String; let utf16Offset: Int; let highlight: NSRange?; let endsCitation: Bool
    }
    let chapterIndex: Int
    let paragraphs: [Paragraph]
    let located: Bool
    var hasMoreParagraphs = false
    static let pageSize = 256

    func clampedParagraph(_ preferred: Int?) -> Int { min(max(paragraphs.first?.id ?? 0, preferred ?? 0), paragraphs.last?.id ?? 0) }

    private static func sliceChapters<T>(_ items: [T], through limit: Int?) throws -> [T] {
        guard !items.isEmpty, limit.map(items.indices.contains) ?? true else { throw BookImportError.invalidBook }
        return limit.map { Array(items.prefix($0 + 1)) } ?? items
    }

    static func chapters(from data: Data, through limit: Int?) throws -> [BookChapter] {
        try sliceChapters(try JSONDecoder().decode([BookChapter].self, from: data), through: limit)
    }

    static func chapters(from manifest: [BookChapterMeta], through limit: Int?, in store: CASBlobStore = .shared) throws -> [BookChapter] {
        let slice = try sliceChapters(manifest, through: limit)
        let loaded = BookChapterCASHelper.loadChapters(manifest: slice, from: store)
        guard loaded.count == slice.count else { throw BookImportError.invalidBook }
        return loaded
    }

    /// Old backups contain titles and quotes only. An ambiguous match must never jump to
    /// an arbitrary occurrence, and the caller supplies only chapters within the reading scope.
    static func make(chapters: [BookChapter], preferred: Int, citation: ReadingCitation?, paragraph requested: Int = 0) throws -> Self {
        try make(titles: chapters.map(\.title), preferred: preferred, citation: citation, paragraph: requested) { chapters[$0].text }
    }

    static func make(manifest: [BookChapterMeta], preferred: Int, citation: ReadingCitation?, paragraph: Int = 0,
                     store: CASBlobStore = .shared) throws -> Self {
        try make(titles: manifest.map(\.title), preferred: preferred, citation: citation, paragraph: paragraph) { index in
            guard let text = store.loadText(forDigest: manifest[index].blobDigest) else { throw BookImportError.unavailable }
            return text
        }
    }

    private static func make(titles: [String], preferred: Int, citation: ReadingCitation?, paragraph requested: Int,
                             loadText: (Int) throws -> String) throws -> Self {
        guard !titles.isEmpty else { throw BookImportError.invalidBook }
        let match = try citation.flatMap { try locate($0, titles: titles, loadText: loadText) }
        let index = match?.chapter ?? min(max(0, preferred), titles.count - 1)
        let source = try match?.text ?? loadText(index)
        var paragraphs: [Paragraph] = []
        var previousEnd = source.startIndex
        var utf16End = 0
        var paragraphID = 0
        var targetFound = false
        for line in BookTextLines(source) {
            var remaining = line[...]
            utf16End += source[previousEnd..<line.startIndex].utf16.count
            while !remaining.isEmpty {
                try Task.checkCancellation()
                if paragraphs.count == pageSize {
                    if targetFound { return Self(chapterIndex: index, paragraphs: paragraphs, located: match != nil, hasMoreParagraphs: true) }
                    paragraphs.removeAll(keepingCapacity: true)
                }
                let chunk = remaining.prefix(720)
                let length = chunk.utf16.count
                let overlap = match.map { NSIntersectionRange($0.range, NSRange(location: utf16End, length: length)) }
                let local = overlap.flatMap { $0.length > 0 ? NSRange(location: $0.location - utf16End, length: $0.length) : nil }
                let endsCitation = match.map { local != nil && NSMaxRange($0.range) <= utf16End + length } ?? false
                if match == nil ? paragraphID == max(0, requested) : local != nil { targetFound = true }
                paragraphs.append(.init(id: paragraphID, text: String(chunk), utf16Offset: utf16End, highlight: local, endsCitation: endsCitation))
                paragraphID += 1
                utf16End += length
                remaining = remaining[chunk.endIndex...]
            }
            previousEnd = line.endIndex
        }
        return Self(chapterIndex: index, paragraphs: paragraphs, located: match != nil)
    }

    private static func locate(_ citation: ReadingCitation, titles: [String], loadText: (Int) throws -> String) throws -> (chapter: Int, range: NSRange, text: String)? {
        guard citation.excerpt.contains(where: { !$0.isWhitespace }) else { return nil }
        var compiledRegex: NSRegularExpression?
        func whitespaceRegex() throws -> NSRegularExpression {
            if let compiledRegex { return compiledRegex }
            let pattern = citation.excerpt.split(whereSeparator: \.isWhitespace)
                .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
            let regex = try NSRegularExpression(pattern: pattern)
            compiledRegex = regex
            return regex
        }
        let candidateIndices = citation.chapterIndex.map { titles.indices.contains($0) ? $0..<($0 + 1) : 0..<0 } ?? titles.indices
        var found: (Int, NSRange, String)?
        for i in candidateIndices where titles[i] == citation.chapter {
            try Task.checkCancellation()
            let text = try loadText(i)
            let length = text.utf16.count
            if let offset = citation.utf16Offset {
                guard (0..<length).contains(offset) else { continue }
                let exactRange = NSRange(location: offset, length: citation.excerpt.utf16.count)
                if exactRange.length <= length - offset, (text as NSString).substring(with: exactRange) == citation.excerpt {
                    return (i, exactRange, text)
                }
                guard let result = try whitespaceRegex().firstMatch(in: text, options: .anchored, range: NSRange(location: offset, length: length - offset)) else { continue }
                return (i, result.range, text)
            }
            var ambiguous = false
            try whitespaceRegex().enumerateMatches(in: text, range: NSRange(location: 0, length: length)) { result, _, stop in
                guard let result else { return }
                if found != nil { ambiguous = true; stop.pointee = true }
                else { found = (i, result.range, text) }
            }
            if ambiguous { return nil }
        }
        return found
    }
}
