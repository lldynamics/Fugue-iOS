import Foundation
import FuguePersistence

/// Value snapshots also key the search task. Editing a reply, swapping branches
/// or changing a bookmark invalidates results even if the last ID is unchanged.
struct MessageSearchText: Equatable, Sendable {
    struct Match: Identifiable, Sendable {
        let id: UUID
        let index: Int
        let excerpt: SearchExcerpt?
    }

    /// Observe in pages. A streaming checkpoint only rereads the changed page
    /// from SwiftData. Identity checks also catch reordered or replaced objects.
    @MainActor
    final class Snapshot {
        private var source: [ChatMessage] = []
        private var pages: [ObservedCacheValidity] = []
        private var rows: [MessageSearchText] = []

        func read(_ messages: [ChatMessage]) -> [MessageSearchText] {
            if !source.elementsEqual(messages, by: ===) {
                source = messages
                pages.removeAll(keepingCapacity: true)
                rows.removeAll(keepingCapacity: true)
                rows.reserveCapacity(messages.count)
            }
            for (page, start) in stride(from: 0, to: messages.count, by: 64).enumerated() {
                if page < pages.count, pages[page].isValid { continue }
                let signal = ObservedCacheValidity()
                let end = min(start + 64, messages.count)
                let values = signal.tracking { messages[start..<end].map(MessageSearchText.init) }
                if page == pages.count {
                    pages.append(signal)
                    rows.append(contentsOf: values)
                } else {
                    pages[page] = signal
                    rows.replaceSubrange(start..<end, with: values)
                }
                _ = signal.isValid
            }
            return rows
        }
    }

    private struct LegacyFlags: Decodable {
        let isContextDivider: Bool?
        let isBookmarked: Bool?
    }

    let id: UUID
    private let content: String
    private let reasoning: String
    private let attachments: Data
    private let metadata: Data?
    private let divider: Bool
    private let bookmarked: Bool

    init(_ message: ChatMessage) {
        id = message.id
        content = message.content
        reasoning = message.reasoningContent
        attachments = message.attachmentsData
        metadata = message.assistanceMetadataData
        divider = message.isContextDivider
        bookmarked = message.isBookmarked
    }

    @concurrent
    static func matches(in messages: [Self], query: String, bookmarksOnly: Bool) async throws -> [Match] {
        let search = SearchExcerpt.Query(query)
        let decoder = JSONDecoder()
        var results: [Match] = []
        for (index, row) in messages.enumerated() {
            try Task.checkCancellation()
            guard !row.divider else { continue }
            let flags = row.metadata.flatMap { try? decoder.decode(LegacyFlags.self, from: $0) }
            guard flags?.isContextDivider != true, !bookmarksOnly || row.bookmarked || flags?.isBookmarked == true else { continue }
            if search.text.isEmpty {
                if bookmarksOnly { results.append(Match(id: row.id, index: index, excerpt: nil)) }
            } else if let excerpt = row.excerpt(for: search) {
                results.append(Match(id: row.id, index: index, excerpt: excerpt))
            }
        }
        return results
    }

    private func excerpt(for query: SearchExcerpt.Query) -> SearchExcerpt? {
        if let match = SearchExcerpt(in: content, query: query) ?? SearchExcerpt(in: reasoning, query: query) { return match }
        let names = AttachmentSearchMetadataCache.shared.joinedFileNames(for: id, data: attachments)
        if let match = SearchExcerpt(in: names, query: query) { return match }
        // A plain single term has already been checked in every field.
        guard query.terms != [query.text] else { return nil }
        let fields = [content, reasoning, names].filter { !$0.isEmpty }
        guard query.terms.allSatisfy({ term in fields.contains { $0.localizedStandardContains(term) } }),
              let preview = fields.first else { return nil }
        return SearchExcerpt.fallbackSnippet(in: preview, query: query.text)
    }
}
