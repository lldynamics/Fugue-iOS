import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import SwiftData

// MARK: - FTS5-Backed Global & Conversation History Search (Read-Only + Top-K Hydration)

actor ConversationHistorySearch {
    private let suppliedIndex: FullTextSearchIndex?
    private let bookStore: CASBlobStore
    private lazy var ephemeralIndex = FullTextSearchIndex(databaseURL: nil)

    init(index: FullTextSearchIndex? = nil, bookStore: CASBlobStore = .shared) {
        self.suppliedIndex = index
        self.bookStore = bookStore
    }

    func resolveIndex(for container: ModelContainer) -> FullTextSearchIndex {
        if let suppliedIndex { return suppliedIndex }
        let isInMemory = container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        return isInMemory ? ephemeralIndex : FullTextSearchIndex.shared
    }

    func results(for request: HistorySearchQuery, in container: ModelContainer) async throws -> [ConversationSearchResult] {
        let all = try await searchAll(for: request, in: container)
        return all.conversations
    }

    func rebuildIndex(in container: ModelContainer) async throws -> FullTextIndexStats {
        let index = resolveIndex(for: container)
        try await index.resetGlobalSearchTables()
        let driver = SearchModelDriver(modelContainer: container)
        try await driver.fullSync(into: index, includeConversations: true, includeBooks: true, bookStore: bookStore)
        if !container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            try await index.setStateValue("1", forKey: SearchIndexer.bootstrapStateKey)
        }
        return await index.stats()
    }

    func searchAll(
        for request: HistorySearchQuery,
        in container: ModelContainer
    ) async throws -> GlobalSearchResults {
        try Task.checkCancellation()
        let trimmedQuery = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return GlobalSearchResults() }

        let index = resolveIndex(for: container)
        if suppliedIndex == nil && !container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            try await SearchIndexer.shared.ensureReadyForSearch(in: container, index: index)
        } else if container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            let driver = SearchModelDriver(modelContainer: container)
            try await driver.fullSync(into: index, includeConversations: true, includeBooks: true, bookStore: bookStore)
        } else if await index.stateValue(forKey: SearchIndexer.bootstrapStateKey) != "1" {
            let driver = SearchModelDriver(modelContainer: container)
            try await driver.fullSync(into: index, includeConversations: true, includeBooks: true, bookStore: bookStore)
            try await index.setStateValue("1", forKey: SearchIndexer.bootstrapStateKey)
        }
        try Task.checkCancellation()

        let hasConversations = container.schema.entities.contains { $0.name == "Conversation" }
        let hasBooks = container.schema.entities.contains { $0.name == "BookVolume" }
        let wantConversations = hasConversations && (request.scope == .all || request.scope == .conversations)
        let wantBooks = hasBooks && (request.scope == .books || (request.scope == .all && request.tag == nil && !request.bookmarkedChatsOnly))
        if wantBooks {
            let repaired = try await index.booksWithAvailableMissingChapters(in: bookStore)
            if !repaired.isEmpty {
                let driver = SearchModelDriver(modelContainer: container)
                for id in repaired {
                    try Task.checkCancellation()
                    try await driver.extractAndIndexBook(id: id, into: index, store: bookStore)
                }
            }
        }

        let cleanTag = request.tag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeTag = (cleanTag?.isEmpty == false) ? cleanTag : nil

        let convHits: [FTSHitRecord] = wantConversations
            ? try await index.search(
                query: trimmedQuery,
                entityTypes: [.conversation],
                folderTag: activeTag,
                bookmarkedChatsOnly: request.bookmarkedChatsOnly,
                includeAux: true,
                limit: 120
            )
            : []

        let msgHits: [FTSHitRecord] = wantConversations
            ? try await index.search(
                query: trimmedQuery,
                entityTypes: [.message],
                folderTag: activeTag,
                bookmarkedChatsOnly: request.bookmarkedChatsOnly,
                includeAux: request.includeReasoning,
                limit: 120
            )
            : []

        let rawBookHits: [FTSHitRecord] = wantBooks
            ? try await index.search(
                query: trimmedQuery,
                entityTypes: [.bookChunk],
                folderTag: nil,
                includeAux: true,
                limit: 30
            )
            : []

        try Task.checkCancellation()

        let hitConvIDs = Set(convHits.compactMap { UUID(uuidString: $0.parentID) } + msgHits.compactMap { UUID(uuidString: $0.parentID) })
        let hitMsgIDs = msgHits.compactMap { UUID(uuidString: $0.itemID) }
        let hitBookPairs: [(UUID, Int)] = rawBookHits.compactMap { hit in
            guard let vid = UUID(uuidString: hit.parentID), let chapIdx = hit.chapterIndex else { return nil }
            return (vid, chapIdx)
        }

        let driver = SearchModelDriver(modelContainer: container)
        let hydrated = try await driver.hydrateTopHits(
            conversationIDs: Array(hitConvIDs),
            messageIDs: hitMsgIDs,
            bookChapters: hitBookPairs,
            bookStore: bookStore
        )

        var output = GlobalSearchResults()

        if wantConversations {
            var detailMatchedIDs = Set<UUID>()
            var bestRankByConv: [UUID: Double] = [:]

            for hit in convHits {
                guard let cid = UUID(uuidString: hit.parentID) else { continue }
                detailMatchedIDs.insert(cid)
                bestRankByConv[cid] = min(bestRankByConv[cid] ?? .infinity, hit.bm25Score)
            }

            var messageHitsByConv: [UUID: [ConversationSearchResult.Hit]] = [:]
            for hit in msgHits {
                guard let cid = UUID(uuidString: hit.parentID),
                      let mid = UUID(uuidString: hit.itemID),
                      let msgPayload = hydrated.messagesByID[mid] else { continue }

                let (excerpt, field) = Self.resolveMessageExcerpt(
                    body: msgPayload.content,
                    reasoning: msgPayload.reasoningContent,
                    attachmentNames: msgPayload.attachmentNames,
                    query: trimmedQuery,
                    includeReasoning: request.includeReasoning
                )
                guard let excerpt else { continue }
                bestRankByConv[cid] = min(bestRankByConv[cid] ?? .infinity, hit.bm25Score)
                messageHitsByConv[cid, default: []].append(ConversationSearchResult.Hit(
                    id: mid,
                    createdAt: hit.createdAt,
                    groupID: msgPayload.comparisonGroupID,
                    excerpt: excerpt,
                    speaker: hit.speaker ?? String(localized: "回答"),
                    isOtherBranch: hit.isOtherBranch,
                    matchedField: field
                ))
            }

            let matchedConvIDs = detailMatchedIDs.union(messageHitsByConv.keys)
            var convResults: [ConversationSearchResult] = []
            for cid in matchedConvIDs {
                let sortedHits = (messageHitsByConv[cid] ?? []).sorted { lhs, rhs in
                    if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                    return lhs.id.uuidString < rhs.id.uuidString
                }
                convResults.append(ConversationSearchResult(
                    id: cid,
                    matchesDetails: detailMatchedIDs.contains(cid),
                    hits: sortedHits
                ))
            }

            convResults.sort { lhs, rhs in
                let lRank = bestRankByConv[lhs.id] ?? 0
                let rRank = bestRankByConv[rhs.id] ?? 0
                let lDate = hydrated.conversationUpdatedAt[lhs.id] ?? .distantPast
                let rDate = hydrated.conversationUpdatedAt[rhs.id] ?? .distantPast
                return Self.precedes(rank: lRank, date: lDate, id: lhs.id,
                                     otherRank: rRank, otherDate: rDate, otherID: rhs.id)
            }
            output.conversations = convResults
        }

        if wantBooks {
            var seenChapters = Set<String>()
            for hit in rawBookHits {
                guard let vid = UUID(uuidString: hit.parentID),
                      let chapIdx = hit.chapterIndex,
                      seenChapters.insert(hit.docKey).inserted else { continue }
                guard let chapterText = hydrated.bookChapterTexts["\(vid.uuidString):\(chapIdx)"] else { continue }
                let excerpt = SearchExcerpt.fallbackSnippet(in: chapterText, query: trimmedQuery)
                    ?? SearchExcerpt.fallbackSnippet(in: hit.subtitle, query: trimmedQuery)
                guard let excerpt else { continue }
                let citation = excerpt.sourceRange.flatMap { span -> ReadingCitation? in
                    guard let range = Range(span, in: chapterText) else { return nil }
                    return ReadingCitation(KnowledgePassage(
                        id: 1, volumeID: vid, documentTitle: hit.title, sectionTitle: hit.subtitle,
                        excerpt: String(chapterText[range]), chapterIndex: chapIdx, utf16Offset: span.location
                    ))
                }
                output.books.append(BookSearchHit(
                    id: hit.docKey,
                    volumeID: vid,
                    bookTitle: hit.title,
                    sectionTitle: hit.subtitle,
                    chapterIndex: chapIdx,
                    citation: citation,
                    excerpt: excerpt
                ))
            }
        }

        return output
    }

    static func precedes(rank: Double, date: Date, id: UUID, otherRank: Double, otherDate: Date, otherID: UUID) -> Bool {
        // A fixed band preserves recency for close matches without pair-dependent comparisons.
        let band = floor(rank * 4), otherBand = floor(otherRank * 4)
        if band != otherBand { return band < otherBand }
        if date != otherDate { return date > otherDate }
        if rank != otherRank { return rank < otherRank }
        return id.uuidString < otherID.uuidString
    }

    static func resolveMessageExcerpt(
        body: String,
        reasoning: String,
        attachmentNames: String,
        query: String,
        includeReasoning: Bool
    ) -> (SearchExcerpt?, ConversationSearchResult.MatchedField) {
        if let excerpt = SearchExcerpt(in: body, query: query) {
            return (excerpt, .content)
        }
        if includeReasoning, !reasoning.isEmpty, let excerpt = SearchExcerpt(in: reasoning, query: query) {
            return (excerpt, .reasoning)
        }
        if !attachmentNames.isEmpty, let excerpt = SearchExcerpt(in: attachmentNames, query: query) {
            return (excerpt, .attachment)
        }
        if !body.isEmpty, let excerpt = SearchExcerpt.fallbackSnippet(in: body, query: query) {
            return (excerpt, .content)
        }
        if includeReasoning, !reasoning.isEmpty, let excerpt = SearchExcerpt.fallbackSnippet(in: reasoning, query: query) {
            return (excerpt, .reasoning)
        }
        if !attachmentNames.isEmpty, let excerpt = SearchExcerpt.fallbackSnippet(in: attachmentNames, query: query) {
            return (excerpt, .attachment)
        }
        return (nil, .content)
    }
}

// MARK: - Observable Session for UI

@MainActor @Observable
final class HistorySearchSession {
    private let search = ConversationHistorySearch()
    private var generation = 0
    private(set) var completed: HistorySearchQuery?
    private(set) var results: [ConversationSearchResult] = []
    private(set) var bookHits: [BookSearchHit] = []
    private(set) var error: String?

    var hasAnyResults: Bool {
        !results.isEmpty || !bookHits.isEmpty
    }

    func update(
        _ query: HistorySearchQuery,
        in container: ModelContainer,
        delay: Duration = .milliseconds(160)
    ) async {
        generation += 1
        let current = generation
        guard !query.text.isEmpty else {
            completed = nil
            results = []
            bookHits = []
            error = nil
            return
        }
        do {
            try await Task.sleep(for: delay)
            let matched = try await search.searchAll(for: query, in: container)
            try Task.checkCancellation()
            guard generation == current else { return }
            results = matched.conversations
            bookHits = matched.books
            error = nil
        } catch {
            guard !Task.isCancelled, generation == current else { return }
            self.error = error.localizedDescription
            results = []
            bookHits = []
        }
        completed = query
    }
}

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
