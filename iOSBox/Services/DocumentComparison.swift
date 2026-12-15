import Foundation
import FugueCore
import FuguePersistence

/// A local line diff. Only the selected chapters are read from the file store.
/// Intern lines once so repeated long paragraphs are cheap in the alignment table.
enum DocumentComparison {
    static let maximumLines = 2_000
    static let maximumBytes = 2_000_000

    struct Document: Equatable, Sendable {
        let id: UUID
        let title: String
        let chapters: [BookChapterMeta]
        let selected: Int?

        func lines(store: CASBlobStore = .shared) throws -> [ReadingCitation] {
            guard !chapters.isEmpty, selected.map(chapters.indices.contains) ?? true else {
                throw BookImportError.invalidBook
            }
            var result: [ReadingCitation] = []
            var remaining = maximumBytes
            for index in chapters.indices where selected == nil || selected == index {
                try Task.checkCancellation()
                let chapter = chapters[index]
                guard chapter.byteSize <= remaining else { throw Failure.tooLarge }
                guard chapter.byteSize >= 0, chapter.index == index,
                      let data = store.loadData(forDigest: chapter.blobDigest, maximumBytes: chapter.byteSize),
                      data.count == chapter.byteSize,
                      let text = String(data: data, encoding: .utf8) else { throw BookImportError.unavailable }
                remaining -= data.count
                var previous = text.startIndex, offset = 0
                for line in BookTextLines(text) {
                    try Task.checkCancellation()
                    guard line.contains(where: { !$0.isWhitespace }) else { continue }
                    guard result.count < maximumLines else { throw Failure.tooLarge }
                    offset += text[previous..<line.startIndex].utf16.count
                    previous = line.startIndex
                    result.append(ReadingCitation(KnowledgePassage(id: result.count + 1, volumeID: id,
                        documentTitle: title, sectionTitle: chapter.title, excerpt: String(line),
                        chapterIndex: index, utf16Offset: offset)))
                }
            }
            guard !result.isEmpty else { throw BookImportError.noText }
            return result
        }
    }

    enum Failure: LocalizedError {
        case tooLarge

        var errorDescription: String? {
            String(localized: "比较范围太大。每份最多 2 MB、2,000 行，请缩小章节范围。")
        }
    }

    struct Pair: Equatable, Sendable {
        let before: Document
        let after: Document

        @concurrent func compare() async throws -> Result {
            try DocumentComparison.compare(before: before.lines(), after: after.lines())
        }
    }

    struct Change: Identifiable, Sendable {
        enum Kind: Sendable { case added, removed, changed }
        let id: Int
        let before: ReadingCitation?
        let after: ReadingCitation?
        let shortened: Bool
        var kind: Kind { before == nil ? .added : (after == nil ? .removed : .changed) }

        init(id: Int, before: ReadingCitation?, after: ReadingCitation?) {
            self.id = id
            let common: Int
            if let before, let after, before.excerpt.utf8.count > 480 || after.excerpt.utf8.count > 480 {
                common = before.excerpt.commonPrefix(with: after.excerpt).count
            } else { common = 0 }
            self.before = before.map { Self.preview($0, common: common) }
            self.after = after.map { Self.preview($0, common: common) }
            shortened = self.before != before || self.after != after
        }

        /// Center the reader's highlight on the first differing character.
        /// This also keeps a long single-line chapter out of the draft.
        private static func preview(_ source: ReadingCitation, common: Int) -> ReadingCitation {
            guard source.excerpt.utf8.count > 480, source.excerpt.count > 480 else { return source }
            let start = source.excerpt.index(source.excerpt.startIndex, offsetBy: min(max(0, common - 120), source.excerpt.count - 480))
            let slice = source.excerpt[start...].prefix(480)
            return source.selecting(NSRange(slice.startIndex..<slice.endIndex, in: source.excerpt)) ?? source
        }

        var sources: [ReadingCitation] { [before, after].compactMap { $0 } }
    }

    struct Result: Sendable {
        let changes: [Change]
        let added: Int
        let removed: Int
        var modified: Int { changes.count - added - removed }
    }

    static func compare(before: [ReadingCitation], after: [ReadingCitation]) throws -> Result {
        guard before.count <= maximumLines, after.count <= maximumLines else { throw Failure.tooLarge }
        try Task.checkCancellation()
        var start = 0, oldEnd = before.count, newEnd = after.count
        while start < min(oldEnd, newEnd), before[start].excerpt == after[start].excerpt { start += 1 }
        while oldEnd > start, newEnd > start, before[oldEnd - 1].excerpt == after[newEnd - 1].excerpt {
            oldEnd -= 1
            newEnd -= 1
        }
        // A repeated line can change which occurrence the deletion-first tie break
        // selects. Keep the full suffix in that case so citation offsets stay identical.
        if oldEnd < before.count {
            let middle = Set(before[start..<oldEnd].map(\.excerpt) + after[start..<newEnd].map(\.excerpt))
            if before[oldEnd...].contains(where: { middle.contains($0.excerpt) }) {
                oldEnd = before.count
                newEnd = after.count
            }
        }
        var symbols = [String: Int]()
        func symbol(_ citation: ReadingCitation) -> Int {
            if let known = symbols[citation.excerpt] { return known }
            let id = symbols.count
            symbols[citation.excerpt] = id
            return id
        }
        let a = before[start..<oldEnd].map(symbol)
        let firstNewSymbol = symbols.count
        let b = after[start..<newEnd].map(symbol)
        // Only symbols interned on the left can anchor a match. With none
        // in common, the whole range is one block of replacements.
        let hasAnchor = b.contains { $0 < firstNewSymbol }
        let width = b.count + 1
        var lengths = [UInt16]()
        if hasAnchor {
            lengths = [UInt16](repeating: 0, count: (a.count + 1) * width)
            for i in a.indices.reversed() {
                try Task.checkCancellation()
                let row = i * width
                for j in b.indices.reversed() {
                    let k = row + j
                    lengths[k] = a[i] == b[j]
                        ? lengths[k + width + 1] + 1
                        : max(lengths[k + width], lengths[k + 1])
                }
            }
        }
        var edits = [Change]()
        var i = 0, j = 0, added = 0, removed = 0
        while i < a.count || j < b.count {
            try Task.checkCancellation()
            while i < a.count, j < b.count, a[i] == b[j] { i += 1; j += 1 }
            let old = i, new = j
            // Pair replacements between matching anchors in order. Surplus lines
            // are insertions/deletions. Moves have no implied semantic matching.
            if !hasAnchor { i = a.count; j = b.count }
            while i < a.count || j < b.count {
                if i < a.count, j < b.count, a[i] == b[j] { break }
                if j == b.count || (i < a.count && lengths[(i + 1) * width + j] >= lengths[i * width + j + 1]) {
                    i += 1
                } else {
                    j += 1
                }
            }
            for n in 0..<max(i - old, j - new) {
                let lhs = old + n < i ? before[start + old + n] : nil
                let rhs = new + n < j ? after[start + new + n] : nil
                if lhs == nil { added += 1 }
                if rhs == nil { removed += 1 }
                edits.append(Change(id: edits.count, before: lhs, after: rhs))
            }
        }
        return Result(changes: edits, added: added, removed: removed)
    }
}
