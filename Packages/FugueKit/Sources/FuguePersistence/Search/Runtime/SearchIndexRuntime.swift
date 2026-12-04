import Foundation
import FugueCore

/// Serialized actor composition root for SQLite3 Contentless-Delete FTS5 + RAG Vector Metadata persistence.
///
/// Owns a single `SQLiteSearchDatabase` connection (`fugue-search-fts5.sqlite`, Schema v3) and
/// coordinates `GlobalFTSRepository` and `RAGIndexRepository` under strict Swift 6 actor isolation.
public actor SearchIndexRuntime {
    public static let shared = SearchIndexRuntime()

    private let database: SQLiteSearchDatabase
    private let globalFTS: GlobalFTSRepository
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

    public func indexedConversationSyncState() throws -> IndexedConversationSyncState {
        try globalFTS.indexedConversationSyncState()
    }

    public func removeBookVolume(volumeID: UUID) {
        try? removeIndexedBook(volumeID)
    }

    public func removeIndexedBook(_ volumeID: UUID) throws {
        try globalFTS.invalidateBookVolume(volumeID)
        try rag.removeRAGVolume(volumeID)
    }

    public func removeConversation(_ conversationID: UUID) {
        try? removeIndexedConversation(conversationID)
    }

    public func removeIndexedConversation(_ conversationID: UUID) throws {
        try globalFTS.removeIndexedConversation(conversationID)
    }

    public func invalidateBookVolume(_ volumeID: UUID) throws {
        try globalFTS.invalidateBookVolume(volumeID)
    }

    public func indexBookVolume(
        volumeID: UUID,
        title: String,
        importedAt: Date,
        chapters: [BookChapter]
    ) throws {
        try globalFTS.indexBookVolume(volumeID: volumeID, title: title, importedAt: importedAt, chapters: chapters)
    }

    public func indexBookVolume(
        volumeID: UUID,
        title: String,
        importedAt: Date,
        manifest: [BookChapterMeta],
        store: CASBlobStore = .shared
    ) throws {
        try globalFTS.indexBookVolume(volumeID: volumeID, title: title, importedAt: importedAt, manifest: manifest, store: store)
    }

    public func booksWithAvailableMissingChapters(in store: CASBlobStore = .shared) throws -> [UUID] {
        try globalFTS.booksWithAvailableMissingChapters(in: store)
    }

    public func updateConversationDocuments(_ documents: [FTSIndexedDocument], removingMessageIDs: Set<UUID>) throws {
        try globalFTS.updateConversationDocuments(documents, removingMessageIDs: removingMessageIDs)
    }

    public func indexedConversationUsesTree(_ id: UUID) throws -> Bool? {
        try globalFTS.indexedConversationUsesTree(id)
    }

    public func syncSingleConversation(conversationID: UUID, documents: [FTSIndexedDocument]) throws {
        try globalFTS.syncSingleConversation(conversationID: conversationID, documents: documents)
    }

    public func indexedBookVolumeSummaries() throws -> [String: IndexedBookVolumeSummary] {
        try globalFTS.indexedBookVolumeSummaries()
    }

    public func syncDocuments(entityType: FTSIndexEntityType, documents: [FTSIndexedDocument]) throws {
        try globalFTS.syncDocuments(entityType: entityType, documents: documents)
    }

    public func syncBookChunks(
        documents: [FTSIndexedDocument],
        retainingParentIDs unchangedParentIDs: Set<String>
    ) throws {
        try globalFTS.syncBookChunks(documents: documents, retainingParentIDs: unchangedParentIDs)
    }

    public func search(
        query: String,
        entityTypes: [FTSIndexEntityType],
        folderTag: String? = nil,
        bookmarkedChatsOnly: Bool = false,
        includeAux: Bool = true,
        limit: Int = 30
    ) throws -> [FTSHitRecord] {
        try globalFTS.search(
            query: query,
            entityTypes: entityTypes,
            folderTag: folderTag,
            bookmarkedChatsOnly: bookmarkedChatsOnly,
            includeAux: includeAux,
            limit: limit
        )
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
        try globalFTS.resetGlobalSearchTables()
    }

    public func resetAll() throws {
        try database.resetAll()
    }
}
