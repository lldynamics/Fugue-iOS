import Foundation
import FuguePersistence

// MARK: - In-Conversation Message Search (Multi-Term Enhanced)

struct MessageSearchText: Sendable {
    struct Match: Identifiable, Sendable {
        let id: UUID
        let excerpt: SearchExcerpt?
    }

    let id: UUID
    let content: String
    let reasoning: String
    let attachmentNames: [String]
    let metadata: Data?
    let isContextDividerFlag: Bool
    let isBookmarkedFlag: Bool

    init(_ message: ChatMessage) {
        id = message.id
        content = message.content
        reasoning = message.reasoningContent
        attachmentNames = AttachmentSearchMetadataCache.shared.fileNames(
            for: message.id,
            data: message.attachmentsData
        )
        metadata = message.assistanceMetadataData
        isContextDividerFlag = message.isContextDivider
        isBookmarkedFlag = message.isBookmarked
    }

    nonisolated static func matches(in messages: [Self], query: String, bookmarksOnly: Bool) async throws -> [Match] {
        let decoder = JSONDecoder()
        var results: [Match] = []
        for row in messages {
            try Task.checkCancellation()
            let needsDecode = (!row.isContextDividerFlag && !row.isBookmarkedFlag) ? nil : true
            let meta = needsDecode == nil && row.metadata != nil
                ? (try? decoder.decode(AssistanceMetadata.self, from: row.metadata!))
                : nil
            let isDivider = row.isContextDividerFlag || (meta?.isContextDivider == true)
            let isBookmarked = row.isBookmarkedFlag || (meta?.isBookmarked == true)
            guard !isDivider, !bookmarksOnly || isBookmarked else { continue }
            if query.isEmpty {
                if bookmarksOnly { results.append(Match(id: row.id, excerpt: nil)) }
                continue
            }
            let attachmentNames = row.attachmentNames
            let excerpt = SearchExcerpt(in: row.content, query: query)
                ?? SearchExcerpt(in: row.reasoning, query: query)
                ?? attachmentNames.lazy.compactMap { SearchExcerpt(in: $0, query: query) }.first
                ?? {
                    let combined = ([row.content, row.reasoning] + attachmentNames).joined(separator: "\n")
                    guard SearchTokenizer.matchesAllTerms(in: combined, query: query) else { return nil }
                    return SearchExcerpt.fallbackSnippet(in: row.content.isEmpty ? row.reasoning : row.content, query: query)
                }()
            if let excerpt { results.append(Match(id: row.id, excerpt: excerpt)) }
        }
        return results
    }
}
