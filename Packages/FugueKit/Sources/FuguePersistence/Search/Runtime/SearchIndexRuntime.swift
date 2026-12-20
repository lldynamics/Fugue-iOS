import Foundation
import FugueCore
import os

/// WAL readers keep querying the published generation even during the writer's final transaction.
private actor PublishedSearchReader {
    private let repository: GlobalFTSRepository
    init(url: URL) { repository = GlobalFTSRepository(database: SQLiteSearchDatabase(databaseURL: url, readOnly: true)) }

    func read<T: Sendable>(_ query: @Sendable (GlobalFTSRepository) throws -> T) rethrows -> T {
        try query(repository)
    }
}

/// Serialized actor composition root for SQLite3 Contentless-Delete FTS5 + RAG Vector Metadata persistence.
///
/// Owns a single `SQLiteSearchDatabase` connection (`fugue-search-fts5.sqlite`, Schema v3) and
/// coordinates `GlobalFTSRepository` and `RAGIndexRepository` under strict Swift 6 actor isolation.
public actor SearchIndexRuntime {
    public static let shared = SearchIndexRuntime()

    private let database: SQLiteSearchDatabase
    private let globalFTS: GlobalFTSRepository
    private struct PublishedSnapshot: Sendable { let reader: PublishedSearchReader? }
    private nonisolated let snapshot = OSAllocatedUnfairLock<PublishedSnapshot?>(initialState: nil)
    private var rebuild: GlobalSearchRebuild?
    private var rebuildWaiters: [CheckedContinuation<Void, Never>] = []
    private let rag: RAGIndexRepository

    public init(databaseURL: URL? = SearchIndexRuntime.defaultDatabaseURL()) {
        let db = SQLiteSearchDatabase(databaseURL: databaseURL)
        self.database = db
        self.globalFTS = GlobalFTSRepository(database: db)
        self.rag = RAGIndexRepository(database: db)
    }

    public static func defaultDatabaseURL() -> URL? {
        SQLiteSearchDatabase.defaultDatabaseURL()
    }

    public static func textHashHex(_ text: String) -> String {
        SQLiteSearchDatabase.textHashHex(text)
    }

    // MARK: - Introspection & Index State

    public func columnNames(forTable table: String) throws -> [String] {
        try database.columnNames(forTable: table)
    }

    public func stateValue(forKey key: String) -> String? {
        database.stateValue(forKey: key)
    }

    public func setStateValue(_ value: String, forKey key: String) throws {
        try database.setStateValue(value, forKey: key)
    }

    // MARK: - Global Full-Text Search Sync & Query

    /// Stages batches between actor hops, then publishes metadata, postings, and readiness together.
    public func rebuildGlobalIndex(
        conversations: Bool, books: Bool, force: Bool = false, readyKey: String? = nil,
        populate: @Sendable (UUID) async throws -> Void
    ) async throws {
        let waitedForAnotherPass = rebuild != nil
        while rebuild != nil {
            await withCheckedContinuation { rebuildWaiters.append($0) }
        }
        try Task.checkCancellation()
        if waitedForAnotherPass, !force, let readyKey, database.stateValue(forKey: readyKey) == "1" { return }
        defer {
            snapshot.withLock { $0 = nil }
            GlobalSearchRebuild.discard(in: database)
            rebuild = nil
            let waiters = rebuildWaiters
            rebuildWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        let maxAttempts = 6
        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            let work = try GlobalSearchRebuild(database: database, conversations: conversations, books: books, force: force)
            rebuild = work
            if try hasIndexedDocuments() || readyKey.flatMap(database.stateValue(forKey:)) == "1" {
                let published = PublishedSnapshot(reader: database.databaseURL.map(PublishedSearchReader.init(url:)))
                snapshot.withLock { $0 = published }
            }
            try await populate(work.id)
            try Task.checkCancellation()
            do {
                try work.publish(readyKey: readyKey)
                return
            } catch GlobalSearchRebuild.Conflict.externalWrite {
                GlobalSearchRebuild.discard(in: database)
                if attempt == maxAttempts {
                    throw GlobalSearchRebuild.Conflict.externalWrite
                }
            }
        }
    }

    public nonisolated var hasPublishedSnapshotDuringRebuild: Bool { snapshot.withLock { $0 != nil } }

    public func hasIndexedDocuments() throws -> Bool {
        let handle = try database.ensureOpen()
        return database.querySingleInt32(handle, sql: "SELECT EXISTS(SELECT 1 FROM search_meta);") == 1
    }

    public func stageDocuments(_ documents: [FTSIndexedDocument], in generation: UUID) throws {
        guard let rebuild, rebuild.id == generation else { throw CancellationError() }
        try rebuild.stage(documents)
    }

    public func stageBookChapters(
        volumeID: UUID, title: String, importedAt: Date, chapters: ArraySlice<BookChapterMeta>,
        store: CASBlobStore, in generation: UUID
    ) throws -> Set<String> {
        guard let rebuild, rebuild.id == generation else { throw CancellationError() }
        return try globalFTS.stageBookChapters(volumeID: volumeID, title: title, importedAt: importedAt,
                                               chapters: chapters, store: store, rebuild: rebuild)
    }

    public func finishStagedBook(_ id: UUID, missing: Set<String>, in generation: UUID) throws {
        guard let rebuild, rebuild.id == generation else { throw CancellationError() }
        try rebuild.finishBook(id, missing: missing)
    }

    public func indexedAttachmentNames(for keys: [String]) throws -> [String: IndexedConversationSyncState.AttachmentNames] {
        try globalFTS.indexedAttachmentNames(for: keys)
    }

    public func indexedConversationSyncState() throws -> IndexedConversationSyncState {
        try globalFTS.indexedConversationSyncState()
    }

    public func removeBookVolume(volumeID: UUID) {
        try? removeIndexedBook(volumeID)
    }

    public func removeIndexedBook(_ volumeID: UUID) throws {
        try globalFTS.invalidateBookVolume(volumeID)
        rebuild?.preserve(book: volumeID)
        try rag.removeRAGVolume(volumeID)
    }

    public func removeConversation(_ conversationID: UUID) {
        try? removeIndexedConversation(conversationID)
    }

    public func removeIndexedConversation(_ conversationID: UUID) throws {
        try globalFTS.removeIndexedConversation(conversationID)
        rebuild?.preserve(conversation: conversationID)
    }

    public func invalidateBookVolume(_ volumeID: UUID) throws {
        try globalFTS.invalidateBookVolume(volumeID)
        rebuild?.preserve(book: volumeID)
    }

    public func indexBookVolume(
        volumeID: UUID,
        title: String,
        importedAt: Date,
        chapters: [BookChapter]
    ) throws {
        try globalFTS.indexBookVolume(volumeID: volumeID, title: title, importedAt: importedAt, chapters: chapters)
        rebuild?.preserve(book: volumeID)
    }

    public func indexBookVolume(
        volumeID: UUID,
        title: String,
        importedAt: Date,
        manifest: [BookChapterMeta],
        store: CASBlobStore = .shared
    ) throws {
        try globalFTS.indexBookVolume(volumeID: volumeID, title: title, importedAt: importedAt, manifest: manifest, store: store)
        rebuild?.preserve(book: volumeID)
    }

    public func booksWithAvailableMissingChapters(in store: CASBlobStore = .shared) throws -> [UUID] {
        try globalFTS.booksWithAvailableMissingChapters(in: store)
    }

    public func updateConversationDocuments(_ documents: [FTSIndexedDocument], removingMessageIDs: Set<UUID>) throws {
        try globalFTS.updateConversationDocuments(documents, removingMessageIDs: removingMessageIDs)
        rebuild?.preserve(documents: documents, removing: removingMessageIDs)
    }

    public func indexedConversationUsesTree(_ id: UUID) throws -> Bool? {
        try globalFTS.indexedConversationUsesTree(id)
    }

    public func syncSingleConversation(conversationID: UUID, documents: [FTSIndexedDocument]) throws {
        try globalFTS.syncSingleConversation(conversationID: conversationID, documents: documents)
        rebuild?.preserve(conversation: conversationID)
    }

    public func indexedBookVolumeSummaries() throws -> [String: IndexedBookVolumeSummary] {
        try globalFTS.indexedBookVolumeSummaries()
    }

    public func syncDocuments(entityType: FTSIndexEntityType, documents: [FTSIndexedDocument]) throws {
        try globalFTS.syncDocuments(entityType: entityType, documents: documents)
        rebuild?.preserve(type: entityType)
    }

    public func syncBookChunks(
        documents: [FTSIndexedDocument],
        retainingParentIDs unchangedParentIDs: Set<String>
    ) throws {
        try globalFTS.syncBookChunks(documents: documents, retainingParentIDs: unchangedParentIDs)
        rebuild?.preserve(type: .bookChunk)
    }

    public nonisolated func search(
        query: String,
        entityTypes: [FTSIndexEntityType],
        folderTag: String? = nil,
        bookmarkedChatsOnly: Bool = false,
        includeAux: Bool = true,
        limit: Int = 30
    ) async throws -> [FTSHitRecord] {
        try await readPublished { repository in
            try repository.search(
                query: query, entityTypes: entityTypes, folderTag: folderTag,
                bookmarkedChatsOnly: bookmarkedChatsOnly, includeAux: includeAux, limit: limit
            )
        }
    }

    /// A UI search reads all requested scopes in one SQLite snapshot, including across publication.
    public nonisolated func historyHits(
        query: String, folderTag: String?, bookmarkedChatsOnly: Bool, includeReasoning: Bool, conversations: Bool, books: Bool,
        conversationIDs: Set<UUID>? = nil, bookIDs: Set<UUID>? = nil
    ) async throws -> (conversations: [FTSHitRecord], messages: [FTSHitRecord], books: [FTSHitRecord]) {
        try await readPublished { repository in
            try repository.historyHits(query: query, folderTag: folderTag, bookmarkedChatsOnly: bookmarkedChatsOnly,
                                       includeReasoning: includeReasoning, conversations: conversations, books: books,
                                       conversationIDs: conversationIDs, bookIDs: bookIDs)
        }
    }

    private nonisolated func readPublished<T: Sendable>(_ lookup: @Sendable (GlobalFTSRepository) throws -> T) async rethrows -> T {
        if let reader = snapshot.withLock({ $0?.reader }) { return try await reader.read(lookup) }
        return try await read(lookup)
    }

    private func read<T: Sendable>(_ query: @Sendable (GlobalFTSRepository) throws -> T) rethrows -> T {
        try query(globalFTS)
    }

    // MARK: - Persistent RAG Chunk & Embedding Metadata Engine

    public func isRAGVolumeUpToDate(volumeID: UUID, contentHash: String) throws -> Bool {
        try rag.isRAGVolumeUpToDate(volumeID: volumeID, contentHash: contentHash)
    }

    public func hasRAGVolume(_ volumeID: UUID) throws -> Bool {
        try rag.hasRAGVolume(volumeID)
    }

    public func storeRAGVolume(
        volumeID: UUID,
        title: String,
        contentHash: String,
        chunks: [RAGStoredChunk]
    ) throws {
        try rag.storeRAGVolume(volumeID: volumeID, title: title, contentHash: contentHash, chunks: chunks)
    }

    public func removeRAGVolume(_ volumeID: UUID) throws {
        try rag.removeRAGVolume(volumeID)
    }

    public func searchRAGLexical(
        volumeIDs: [UUID],
        query: String,
        chapterLimits: [UUID: Int] = [:],
        useOR: Bool = false,
        limit: Int = 60
    ) throws -> [RAGLexicalCandidate] {
        try rag.searchRAGLexical(
            volumeIDs: volumeIDs,
            query: query,
            chapterLimits: chapterLimits,
            useOR: useOR,
            limit: limit
        )
    }

    public func passageVectors(ids: [String], model: String) throws -> [String: RAGStoredVector] {
        try rag.passageVectors(ids: ids, model: model)
    }

    public func storePassageVectors(_ vectors: [String: RAGStoredVector], model: String) throws {
        try rag.storePassageVectors(vectors, model: model)
    }

    public func fetchRAGChunkMetadata(
        volumeIDs: [UUID],
        chapterLimits: [UUID: Int] = [:]
    ) throws -> [RAGLexicalCandidate] {
        try rag.fetchRAGChunkMetadata(volumeIDs: volumeIDs, chapterLimits: chapterLimits)
    }

    // MARK: - Diagnostics & Maintenance

    public func stats() -> FullTextIndexStats {
        database.stats()
    }

    public func resetGlobalSearchTables() throws {
        snapshot.withLock { $0 = nil }
        try globalFTS.resetGlobalSearchTables()
        rebuild?.invalidated = true
    }

    public func resetAll() throws {
        snapshot.withLock { $0 = nil }
        try database.resetAll()
        rebuild?.invalidated = true
    }
}
