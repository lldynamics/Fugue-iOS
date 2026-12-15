import Foundation
import FugueCore
import FuguePersistence

/// Composition root uniting full-text SQLite persistence (`SearchIndexRuntime`), write-behind
/// incremental indexing (`SearchIndexer`), read-only FTS5 history queries (`ConversationHistorySearch`),
/// and attachment metadata caching.
final class SearchRuntime: Sendable {
    static let shared = SearchRuntime()

    let index: SearchIndexRuntime
    let indexer: SearchIndexer
    let historySearch: ConversationHistorySearch
    let attachmentCache: AttachmentSearchMetadataCache

    init(
        index: SearchIndexRuntime? = nil,
        indexer: SearchIndexer? = nil,
        bookStore: CASBlobStore = .shared,
        attachmentCache: AttachmentSearchMetadataCache = .shared
    ) {
        let resolvedIndex = index ?? .shared
        let resolvedIndexer = indexer ?? (index == nil ? SearchIndexer.shared : SearchIndexer(index: resolvedIndex))
        self.index = resolvedIndex
        self.indexer = resolvedIndexer
        self.historySearch = ConversationHistorySearch(
            index: index,
            indexer: resolvedIndexer,
            bookStore: bookStore
        )
        self.attachmentCache = attachmentCache
    }

    func indexStats() async -> FullTextIndexStats {
        await index.stats()
    }
}
