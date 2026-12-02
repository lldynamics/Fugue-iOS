import CryptoKit
import Foundation
import FugueCore
import SQLite3

private final class SQLiteHandleBox: @unchecked Sendable {
    var pointer: OpaquePointer

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        sqlite3_close_v2(pointer)
    }
}

/// SQLite3 Contentless-Delete FTS5 + RAG Vector Metadata Store.
///
/// Both `search_docs` and `rag_chunks_fts` declare `content='', contentless_delete=1` and
/// synchronize integer `rowid`s with `search_meta` and `rag_chunks`. Neither stores `raw_body`,
/// `raw_aux`, or `raw_text`, shrinking index disk footprint by >= 70%.
public actor FullTextSearchIndex {
    public static let shared = FullTextSearchIndex()

    private static let pendingPDFPageDigest = CASBlobStore.sha256Hex(of: Data("\u{000C}".utf8))
    private static let missingChaptersPrefix = "missing_book_chapters:"
    private static let schemaVersion: Int32 = 3
    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let databaseURL: URL?
    private var dbBox: SQLiteHandleBox?
    private var db: OpaquePointer? { dbBox?.pointer }
    private var walBackupExclusionApplied = false

    public init(databaseURL: URL? = FullTextSearchIndex.defaultDatabaseURL()) {
        self.databaseURL = databaseURL
    }

    public static func defaultDatabaseURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("fugue-search-fts5.sqlite")
    }

    public static func textHashHex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Database Lifecycle

    private func ensureOpen() throws -> OpaquePointer {
        if let db { return db }
        let handle = try openAndInitialize()
        dbBox = SQLiteHandleBox(handle)
        return handle
    }

    private func openAndInitialize() throws -> OpaquePointer {
        let path: String
        if let databaseURL {
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            path = databaseURL.path
        } else {
            path = ":memory:"
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let openResult = sqlite3_open_v2(path, &handle, flags, nil)
        guard openResult == SQLITE_OK, let opened = handle else {
            if let handle { sqlite3_close_v2(handle) }
            if let databaseURL {
                try? FileManager.default.removeItem(at: databaseURL)
                try? FileManager.default.removeItem(atPath: databaseURL.path + "-wal")
                try? FileManager.default.removeItem(atPath: databaseURL.path + "-shm")
                var retryHandle: OpaquePointer?
                guard sqlite3_open_v2(path, &retryHandle, flags, nil) == SQLITE_OK, let retried = retryHandle else {
                    if let retryHandle { sqlite3_close_v2(retryHandle) }
                    throw FTSDatabaseError.openFailed
                }
                do {
                    try configureAndMigrate(retried)
                    applyFileProtectionIfNeeded()
                    return retried
                } catch {
                    sqlite3_close_v2(retried)
                    throw error
                }
            }
            throw FTSDatabaseError.openFailed
        }

        do {
            try configureAndMigrate(opened)
            applyFileProtectionIfNeeded()
            return opened
        } catch {
            sqlite3_close_v2(opened)
            if let databaseURL {
                try? FileManager.default.removeItem(at: databaseURL)
                try? FileManager.default.removeItem(atPath: databaseURL.path + "-wal")
                try? FileManager.default.removeItem(atPath: databaseURL.path + "-shm")
                var fresh: OpaquePointer?
                guard sqlite3_open_v2(path, &fresh, flags, nil) == SQLITE_OK, let freshOpened = fresh else {
                    if let fresh { sqlite3_close_v2(fresh) }
                    throw error
                }
                do {
                    try configureAndMigrate(freshOpened)
                    applyFileProtectionIfNeeded()
                    return freshOpened
                } catch {
                    sqlite3_close_v2(freshOpened)
                    throw error
                }
            }
            throw error
        }
    }

    private func applyFileProtectionIfNeeded() {
        guard let databaseURL else { return }
        var backupExclusion = URLResourceValues()
        backupExclusion.isExcludedFromBackup = true
        for candidate in [
            databaseURL,
            URL(fileURLWithPath: databaseURL.path + "-wal"),
            URL(fileURLWithPath: databaseURL.path + "-shm")
        ] where FileManager.default.fileExists(atPath: candidate.path) {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: candidate.path
            )
            var mutableURL = candidate
            try? mutableURL.setResourceValues(backupExclusion)
        }
    }

    private func configureAndMigrate(_ handle: OpaquePointer) throws {
        try exec(handle, "PRAGMA busy_timeout = 3000;")
        if databaseURL != nil {
            try exec(handle, "PRAGMA journal_mode = WAL;")
            try exec(handle, "PRAGMA synchronous = NORMAL;")
        }
        try exec(handle, "PRAGMA temp_store = MEMORY;")

        let currentVersion = querySingleInt32(handle, sql: "PRAGMA user_version;") ?? 0
        if currentVersion != Self.schemaVersion {
            try exec(handle, """
            DROP TABLE IF EXISTS search_docs;
            DROP TABLE IF EXISTS search_meta;
            DROP TABLE IF EXISTS rag_volumes;
            DROP TABLE IF EXISTS rag_chunks;
            DROP TABLE IF EXISTS rag_chunks_fts;
            DROP TABLE IF EXISTS index_state;
            """)
        }

        try exec(handle, """
        CREATE VIRTUAL TABLE IF NOT EXISTS search_docs USING fts5(
            title_tokens,
            body_tokens,
            aux_tokens,
            content='',
            contentless_delete=1,
            tokenize = 'unicode61 remove_diacritics 2'
        );

        CREATE TABLE IF NOT EXISTS search_meta (
            rowid INTEGER PRIMARY KEY,
            doc_key TEXT NOT NULL UNIQUE,
            entity_type TEXT NOT NULL,
            parent_id TEXT NOT NULL,
            item_id TEXT NOT NULL,
            title TEXT NOT NULL,
            subtitle TEXT NOT NULL,
            folder_tag TEXT,
            is_bookmarked INTEGER NOT NULL DEFAULT 0,
            is_other_branch INTEGER NOT NULL DEFAULT 0,
            role TEXT,
            speaker TEXT,
            chapter_index INTEGER,
            utf16_offset INTEGER,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            fingerprint TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_search_meta_entity ON search_meta(entity_type, parent_id);
        CREATE INDEX IF NOT EXISTS idx_search_meta_parent ON search_meta(parent_id);
        CREATE INDEX IF NOT EXISTS idx_search_bookmarked_parent ON search_meta(parent_id)
            WHERE entity_type = 'message' AND is_bookmarked = 1;

        CREATE TABLE IF NOT EXISTS rag_volumes (
            volume_id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            content_hash TEXT NOT NULL,
            chunk_count INTEGER NOT NULL,
            embedding_model TEXT NOT NULL DEFAULT '',
            embedded_count INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS rag_chunks (
            rowid INTEGER PRIMARY KEY,
            chunk_id TEXT NOT NULL UNIQUE,
            volume_id TEXT NOT NULL,
            document_title TEXT NOT NULL,
            section_index INTEGER NOT NULL,
            section_title TEXT NOT NULL,
            utf16_offset INTEGER NOT NULL,
            utf16_length INTEGER NOT NULL,
            text_hash TEXT NOT NULL DEFAULT '',
            embedding_model TEXT NOT NULL DEFAULT '',
            embedding_blob BLOB
        );
        CREATE INDEX IF NOT EXISTS idx_rag_chunks_volume ON rag_chunks(volume_id, section_index);

        CREATE VIRTUAL TABLE IF NOT EXISTS rag_chunks_fts USING fts5(
            title_tokens,
            body_tokens,
            content='',
            contentless_delete=1,
            tokenize = 'unicode61 remove_diacritics 2'
        );

        CREATE TABLE IF NOT EXISTS index_state (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """)

        if currentVersion != Self.schemaVersion {
            try exec(handle, "PRAGMA user_version = \(Self.schemaVersion);")
            if databaseURL != nil {
                try? exec(handle, "PRAGMA wal_checkpoint(TRUNCATE);")
            }
        }
    }

    // MARK: - Introspection & Index State

    public func columnNames(forTable table: String) throws -> [String] {
        let handle = try ensureOpen()
        let allowedTables: Set<String> = ["search_meta", "rag_chunks", "rag_volumes", "index_state"]
        guard allowedTables.contains(table) else { return [] }
        let stmt = try prepare(handle, "PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        var names: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            names.append(columnString(stmt, 1))
        }
        return names
    }

    public func stateValue(forKey key: String) -> String? {
        guard let handle = try? ensureOpen(),
              let stmt = try? prepare(handle, "SELECT value FROM index_state WHERE key = ?;") else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnString(stmt, 0)
    }

    public func setStateValue(_ value: String, forKey key: String) throws {
        let handle = try ensureOpen()
        try writeState(value, key: key, handle: handle)
    }

    private func writeState(_ value: String?, key: String, handle: OpaquePointer) throws {
        let sql = value == nil ? "DELETE FROM index_state WHERE key = ?;" : "INSERT OR REPLACE INTO index_state(key, value) VALUES (?, ?);"
        let stmt = try prepare(handle, sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        if let value { bindText(stmt, 2, value) }
        try stepDone(handle, stmt)
    }

    // MARK: - Global Full-Text Search Sync & Query

    public struct IndexedBookVolumeSummary: Equatable, Sendable {
        public let title: String
        public let chunkCount: Int
    }

    public struct IndexedConversationSyncState: Sendable {
        public let conversationEpochs: [String: Double]
        public struct AttachmentNames: Sendable {
            public let names: String
            public let sourceDigest: String
        }
        public let verifiedAttachmentNames: [String: AttachmentNames]
        public var messageAttachmentNames: [String: String] { verifiedAttachmentNames.mapValues(\.names) }
    }

    public func indexedConversationSyncState() throws -> IndexedConversationSyncState {
        let handle = try ensureOpen()
        var convEpochs: [String: Double] = [:]
        var msgTitles: [String: IndexedConversationSyncState.AttachmentNames] = [:]

        let convStmt = try prepare(handle, "SELECT doc_key, updated_at FROM search_meta WHERE entity_type = ?;")
        defer { sqlite3_finalize(convStmt) }
        bindText(convStmt, 1, FTSIndexEntityType.conversation.rawValue)
        while sqlite3_step(convStmt) == SQLITE_ROW {
            convEpochs[columnString(convStmt, 0)] = sqlite3_column_double(convStmt, 1)
        }

        let msgStmt = try prepare(handle, "SELECT doc_key, title, fingerprint FROM search_meta WHERE entity_type = ? AND title != '';")
        defer { sqlite3_finalize(msgStmt) }
        bindText(msgStmt, 1, FTSIndexEntityType.message.rawValue)
        while sqlite3_step(msgStmt) == SQLITE_ROW {
            let fingerprint = columnString(msgStmt, 2)
            guard let end = fingerprint.firstIndex(of: ":") else { continue } // Pre-digest index
            msgTitles[columnString(msgStmt, 0)] = .init(names: columnString(msgStmt, 1), sourceDigest: String(fingerprint[..<end]))
        }

        return IndexedConversationSyncState(
            conversationEpochs: convEpochs,
            verifiedAttachmentNames: msgTitles
        )
    }

    public func removeBookVolume(volumeID: UUID) {
        try? removeIndexedBook(volumeID)
    }

    public func removeIndexedBook(_ volumeID: UUID) throws {
        try invalidateBookVolume(volumeID)
        try removeRAGVolume(volumeID)
    }

    public func removeConversation(_ conversationID: UUID) {
        try? removeIndexedConversation(conversationID)
    }

    public func removeIndexedConversation(_ conversationID: UUID) throws {
        let handle = try ensureOpen()
        let parentKey = conversationID.uuidString
        try withTransaction(handle) {
            try deleteGlobalDocs(handle: handle, whereClause: "parent_id = ? AND entity_type != ?", bindParams: { stmt in
                self.bindText(stmt, 1, parentKey)
                self.bindText(stmt, 2, FTSIndexEntityType.bookChunk.rawValue)
            })
        }
    }

    public func invalidateBookVolume(_ volumeID: UUID) throws {
        let handle = try ensureOpen()
        let parentKey = volumeID.uuidString
        try withTransaction(handle) {
            try writeState(nil, key: Self.missingChaptersPrefix + parentKey, handle: handle)
            try deleteGlobalDocs(handle: handle, whereClause: "entity_type = ? AND parent_id = ?", bindParams: { stmt in
                self.bindText(stmt, 1, FTSIndexEntityType.bookChunk.rawValue)
                self.bindText(stmt, 2, parentKey)
            })
        }
    }

    public func indexBookVolume(
        volumeID: UUID,
        title: String,
        importedAt: Date,
        chapters: [BookChapter]
    ) throws {
        try indexBookVolume(volumeID: volumeID, title: title, importedAt: importedAt, count: chapters.count) { position in
            let chapter = chapters[position]
            return (chapter.title, CASBlobStore.sha256Hex(of: Data(chapter.text.utf8)))
        } loadText: { chapters[$0].text }
    }

    /// Diff the manifest before reading chapter files. Unchanged chapters never touch CAS.
    public func indexBookVolume(volumeID: UUID, title: String, importedAt: Date,
                                manifest: [BookChapterMeta], store: CASBlobStore = .shared) throws {
        try indexBookVolume(volumeID: volumeID, title: title, importedAt: importedAt, count: manifest.count, store: store) { position in
            let chapter = manifest[position]
            return (chapter.title, chapter.blobDigest)
        } loadText: { position in
            let chapter = manifest[position]
            guard chapter.byteSize >= 0, chapter.byteSize <= BookManuscript.maximumTextBytes,
                  let bytes = store.loadData(forDigest: chapter.blobDigest, maximumBytes: chapter.byteSize),
                  bytes.count == chapter.byteSize, CASBlobStore.sha256Hex(of: bytes) == chapter.blobDigest.lowercased() else { return nil }
            return String(data: bytes, encoding: .utf8)
        }
    }

    private func indexBookVolume(volumeID: UUID, title: String, importedAt: Date, count: Int, store: CASBlobStore? = nil,
                                 chapterMetadata: (Int) -> (title: String, digest: String),
                                 loadText: (Int) -> String?) throws {
        let handle = try ensureOpen()
        let volumeKey = volumeID.uuidString
        var existingFingerprints: [String: String] = [:]

        let selectStmt = try prepare(
            handle,
            "SELECT doc_key, fingerprint FROM search_meta WHERE entity_type = ? AND parent_id = ?;"
        )
        defer { sqlite3_finalize(selectStmt) }
        bindText(selectStmt, 1, FTSIndexEntityType.bookChunk.rawValue)
        bindText(selectStmt, 2, volumeKey)
        while sqlite3_step(selectStmt) == SQLITE_ROW {
            existingFingerprints[columnString(selectStmt, 0)] = columnString(selectStmt, 1)
        }

        var docs: [FTSIndexedDocument] = []
        var retained = Set<String>()
        var missing = Set<String>()
        for chapIdx in 0..<count {
            try Task.checkCancellation()
            let chapter = chapterMetadata(chapIdx)
            guard chapter.digest != Self.pendingPDFPageDigest else { continue }
            let docKey = "book:\(volumeKey):\(chapIdx)"
            let fp = "\(title.utf8.count):\(title)\(chapter.title.utf8.count):\(chapter.title)|\(chapter.digest)|\(importedAt.timeIntervalSinceReferenceDate)"
            if existingFingerprints[docKey] == fp {
                retained.insert(docKey)
                continue
            }
            guard let text = loadText(chapIdx) else {
                if let store {
                    let stamp = Self.fileStamp(for: chapter.digest, in: store) ?? ""
                    missing.insert("\(chapter.digest):\(stamp)")
                }
                continue
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            retained.insert(docKey)
            docs.append(FTSIndexedDocument(
                docKey: docKey,
                entityType: .bookChunk,
                parentID: volumeKey,
                itemID: "\(volumeKey):\(chapIdx)",
                title: title,
                subtitle: chapter.title,
                rawBody: text,
                rawAux: chapter.title,
                folderTag: nil,
                isBookmarked: false,
                isOtherBranch: false,
                role: nil,
                speaker: nil,
                chapterIndex: chapIdx,
                utf16Offset: 0,
                createdAt: importedAt,
                updatedAt: importedAt,
                fingerprint: fp
            ))
        }

        let deletedKeys = existingFingerprints.keys.filter { !retained.contains($0) }
        let key = Self.missingChaptersPrefix + volumeKey
        let value = missing.isEmpty ? nil : missing.sorted().joined(separator: ",")
        try applyDocumentChanges(handle: handle, deletedKeys: deletedKeys, changedDocs: docs,
                                 stateChange: stateValue(forKey: key) == value ? nil : (key, value))
    }

    private static func fileStamp(for digest: String, in store: CASBlobStore) -> String? {
        guard let url = try? store.fileURL(forDigest: digest),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let bytes = values.fileSize, let date = values.contentModificationDate else { return nil }
        return "\(bytes)/\(date.timeIntervalSinceReferenceDate.bitPattern)"
    }

    /// A missing chapter cannot make unrelated books or conversations unsearchable.
    /// Probe only previously unavailable files so a restore can repair their book without rebuilding the library.
    public func booksWithAvailableMissingChapters(in store: CASBlobStore = .shared) throws -> [UUID] {
        let handle = try ensureOpen()
        let stmt = try prepare(handle, "SELECT key, value FROM index_state WHERE key GLOB ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, Self.missingChaptersPrefix + "*")
        var ready: [UUID] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let key = columnString(stmt, 0)
            let missing = columnString(stmt, 1).split(separator: ",")
            if let id = UUID(uuidString: String(key.dropFirst(Self.missingChaptersPrefix.count))),
               missing.contains(where: { item in
                   guard let separator = item.firstIndex(of: ":"),
                         let stamp = Self.fileStamp(for: String(item[..<separator]), in: store) else { return false }
                   return stamp != item[item.index(after: separator)...]
               }) {
                ready.append(id)
            }
        }
        return ready
    }

    public func updateConversationDocuments(_ documents: [FTSIndexedDocument], removingMessageIDs: Set<UUID>) throws {
        try applyDocumentChanges(handle: ensureOpen(), deletedKeys: removingMessageIDs.map { "msg:\($0.uuidString)" },
                                 changedDocs: documents)
    }

    /// Only fingerprints produced by a tree-aware reconciliation certify a linear history.
    public func indexedConversationUsesTree(_ id: UUID) throws -> Bool? {
        let handle = try ensureOpen()
        let stmt = try prepare(handle, "SELECT fingerprint FROM search_meta WHERE doc_key = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, "chat:\(id.uuidString)")
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let fingerprint = columnString(stmt, 0)
        if fingerprint.hasPrefix("tree:") { return true }
        if fingerprint.hasPrefix("linear:") { return false }
        return nil
    }

    public func syncSingleConversation(
        conversationID: UUID,
        documents: [FTSIndexedDocument]
    ) throws {
        let handle = try ensureOpen()
        let parentKey = conversationID.uuidString
        var existingFingerprints: [String: String] = [:]

        let selectStmt = try prepare(handle, "SELECT doc_key, fingerprint FROM search_meta WHERE parent_id = ? AND entity_type != ?;")
        defer { sqlite3_finalize(selectStmt) }
        bindText(selectStmt, 1, parentKey)
        bindText(selectStmt, 2, FTSIndexEntityType.bookChunk.rawValue)
        while sqlite3_step(selectStmt) == SQLITE_ROW {
            existingFingerprints[columnString(selectStmt, 0)] = columnString(selectStmt, 1)
        }

        let incomingKeys = Set(documents.map(\.docKey))
        let deletedKeys = existingFingerprints.keys.filter { !incomingKeys.contains($0) }
        let changedDocs = documents.filter { existingFingerprints[$0.docKey] != $0.fingerprint }
        try applyDocumentChanges(handle: handle, deletedKeys: deletedKeys, changedDocs: changedDocs)
    }

    public func indexedBookVolumeSummaries() throws -> [String: IndexedBookVolumeSummary] {
        let handle = try ensureOpen()
        let sql = """
        SELECT parent_id, title, COUNT(*)
        FROM search_meta
        WHERE entity_type = ?
        GROUP BY parent_id, title;
        """
        let stmt = try prepare(handle, sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, FTSIndexEntityType.bookChunk.rawValue)
        var result: [String: IndexedBookVolumeSummary] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let parentID = columnString(stmt, 0)
            let title = columnString(stmt, 1)
            let count = Int(sqlite3_column_int(stmt, 2))
            result[parentID] = IndexedBookVolumeSummary(title: title, chunkCount: count)
        }
        return result
    }

    public func syncDocuments(entityType: FTSIndexEntityType, documents: [FTSIndexedDocument]) throws {
        let handle = try ensureOpen()
        var existingFingerprints: [String: String] = [:]

        let selectSQL = "SELECT doc_key, fingerprint FROM search_meta WHERE entity_type = ?;"
        let sStmt = try prepare(handle, selectSQL)
        defer { sqlite3_finalize(sStmt) }
        bindText(sStmt, 1, entityType.rawValue)
        while sqlite3_step(sStmt) == SQLITE_ROW {
            let key = columnString(sStmt, 0)
            let fp = columnString(sStmt, 1)
            existingFingerprints[key] = fp
        }

        let incomingKeys = Set(documents.map(\.docKey))
        let deletedKeys = existingFingerprints.keys.filter { !incomingKeys.contains($0) }
        let changedDocs = documents.filter { existingFingerprints[$0.docKey] != $0.fingerprint }

        try applyDocumentChanges(handle: handle, deletedKeys: deletedKeys, changedDocs: changedDocs)
    }

    public func syncBookChunks(
        documents: [FTSIndexedDocument],
        retainingParentIDs unchangedParentIDs: Set<String>
    ) throws {
        let handle = try ensureOpen()
        var existingEntries: [(docKey: String, parentID: String, fingerprint: String)] = []

        let selectSQL = "SELECT doc_key, parent_id, fingerprint FROM search_meta WHERE entity_type = ?;"
        let sStmt = try prepare(handle, selectSQL)
        defer { sqlite3_finalize(sStmt) }
        bindText(sStmt, 1, FTSIndexEntityType.bookChunk.rawValue)
        while sqlite3_step(sStmt) == SQLITE_ROW {
            existingEntries.append((
                docKey: columnString(sStmt, 0),
                parentID: columnString(sStmt, 1),
                fingerprint: columnString(sStmt, 2)
            ))
        }

        var existingFingerprints: [String: String] = [:]
        existingFingerprints.reserveCapacity(existingEntries.count)
        let incomingKeys = Set(documents.map(\.docKey))
        var deletedKeys: [String] = []
        for entry in existingEntries {
            existingFingerprints[entry.docKey] = entry.fingerprint
            if !unchangedParentIDs.contains(entry.parentID) && !incomingKeys.contains(entry.docKey) {
                deletedKeys.append(entry.docKey)
            }
        }
        let changedDocs = documents.filter { existingFingerprints[$0.docKey] != $0.fingerprint }
        try applyDocumentChanges(handle: handle, deletedKeys: deletedKeys, changedDocs: changedDocs)
    }

    private func deleteGlobalDocs(
        handle: OpaquePointer,
        whereClause: String,
        bindParams: (OpaquePointer) -> Void
    ) throws {
        let findStmt = try prepare(handle, "SELECT rowid FROM search_meta WHERE \(whereClause);")
        defer { sqlite3_finalize(findStmt) }
        bindParams(findStmt)

        var rowIDs: [Int64] = []
        while sqlite3_step(findStmt) == SQLITE_ROW {
            rowIDs.append(sqlite3_column_int64(findStmt, 0))
        }
        guard !rowIDs.isEmpty else { return }

        let delFTS = try prepare(handle, "DELETE FROM search_docs WHERE rowid = ?;")
        defer { sqlite3_finalize(delFTS) }
        for rid in rowIDs {
            sqlite3_reset(delFTS)
            sqlite3_bind_int64(delFTS, 1, rid)
            try stepDone(handle, delFTS)
        }

        let delMeta = try prepare(handle, "DELETE FROM search_meta WHERE \(whereClause);")
        defer { sqlite3_finalize(delMeta) }
        bindParams(delMeta)
        try stepDone(handle, delMeta)
    }

    private func applyDocumentChanges(
        handle: OpaquePointer,
        deletedKeys: [String],
        changedDocs: [FTSIndexedDocument],
        stateChange: (key: String, value: String?)? = nil
    ) throws {
        guard !deletedKeys.isEmpty || !changedDocs.isEmpty || stateChange != nil else { return }

        try withTransaction(handle) {
            if let stateChange { try writeState(stateChange.value, key: stateChange.key, handle: handle) }
            if !deletedKeys.isEmpty {
                let findRowID = try prepare(handle, "SELECT rowid FROM search_meta WHERE doc_key = ?;")
                defer { sqlite3_finalize(findRowID) }
                let delFTS = try prepare(handle, "DELETE FROM search_docs WHERE rowid = ?;")
                defer { sqlite3_finalize(delFTS) }
                let delMeta = try prepare(handle, "DELETE FROM search_meta WHERE rowid = ?;")
                defer { sqlite3_finalize(delMeta) }

                for key in deletedKeys {
                    sqlite3_reset(findRowID)
                    bindText(findRowID, 1, key)
                    guard sqlite3_step(findRowID) == SQLITE_ROW else { continue }
                    let rid = sqlite3_column_int64(findRowID, 0)

                    sqlite3_reset(delFTS)
                    sqlite3_bind_int64(delFTS, 1, rid)
                    try stepDone(handle, delFTS)

                    sqlite3_reset(delMeta)
                    sqlite3_bind_int64(delMeta, 1, rid)
                    try stepDone(handle, delMeta)
                }
            }

            if !changedDocs.isEmpty {
                let findRowID = try prepare(handle, "SELECT rowid FROM search_meta WHERE doc_key = ?;")
                defer { sqlite3_finalize(findRowID) }
                let delFTS = try prepare(handle, "DELETE FROM search_docs WHERE rowid = ?;")
                defer { sqlite3_finalize(delFTS) }
                let insFTS = try prepare(handle, """
                INSERT INTO search_docs(rowid, title_tokens, body_tokens, aux_tokens)
                VALUES (?, ?, ?, ?);
                """)
                defer { sqlite3_finalize(insFTS) }
                let insMeta = try prepare(handle, """
                INSERT INTO search_meta(
                    doc_key, entity_type, parent_id, item_id, title, subtitle,
                    folder_tag, is_bookmarked, is_other_branch,
                    role, speaker, chapter_index, utf16_offset, created_at, updated_at, fingerprint
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """)
                defer { sqlite3_finalize(insMeta) }
                let updMeta = try prepare(handle, """
                UPDATE search_meta SET
                    entity_type = ?, parent_id = ?, item_id = ?, title = ?, subtitle = ?,
                    folder_tag = ?, is_bookmarked = ?, is_other_branch = ?,
                    role = ?, speaker = ?, chapter_index = ?, utf16_offset = ?,
                    created_at = ?, updated_at = ?, fingerprint = ?
                WHERE rowid = ?;
                """)
                defer { sqlite3_finalize(updMeta) }

                for doc in changedDocs {
                    sqlite3_reset(findRowID)
                    bindText(findRowID, 1, doc.docKey)
                    let existingRowID: Int64? = sqlite3_step(findRowID) == SQLITE_ROW ? sqlite3_column_int64(findRowID, 0) : nil

                    let targetRowID: Int64
                    if let existingRowID {
                        sqlite3_reset(delFTS)
                        sqlite3_bind_int64(delFTS, 1, existingRowID)
                        try stepDone(handle, delFTS)

                        sqlite3_reset(updMeta)
                        bindText(updMeta, 1, doc.entityType.rawValue)
                        bindText(updMeta, 2, doc.parentID)
                        bindText(updMeta, 3, doc.itemID)
                        bindText(updMeta, 4, doc.title)
                        bindText(updMeta, 5, doc.subtitle)
                        bindOptionalText(updMeta, 6, doc.folderTag)
                        sqlite3_bind_int(updMeta, 7, doc.isBookmarked ? 1 : 0)
                        sqlite3_bind_int(updMeta, 8, doc.isOtherBranch ? 1 : 0)
                        bindOptionalText(updMeta, 9, doc.role)
                        bindOptionalText(updMeta, 10, doc.speaker)
                        bindOptionalInt(updMeta, 11, doc.chapterIndex)
                        bindOptionalInt(updMeta, 12, doc.utf16Offset)
                        sqlite3_bind_double(updMeta, 13, doc.createdAt.timeIntervalSince1970)
                        sqlite3_bind_double(updMeta, 14, doc.updatedAt.timeIntervalSince1970)
                        bindText(updMeta, 15, doc.fingerprint)
                        sqlite3_bind_int64(updMeta, 16, existingRowID)
                        try stepDone(handle, updMeta)
                        targetRowID = existingRowID
                    } else {
                        sqlite3_reset(insMeta)
                        bindText(insMeta, 1, doc.docKey)
                        bindText(insMeta, 2, doc.entityType.rawValue)
                        bindText(insMeta, 3, doc.parentID)
                        bindText(insMeta, 4, doc.itemID)
                        bindText(insMeta, 5, doc.title)
                        bindText(insMeta, 6, doc.subtitle)
                        bindOptionalText(insMeta, 7, doc.folderTag)
                        sqlite3_bind_int(insMeta, 8, doc.isBookmarked ? 1 : 0)
                        sqlite3_bind_int(insMeta, 9, doc.isOtherBranch ? 1 : 0)
                        bindOptionalText(insMeta, 10, doc.role)
                        bindOptionalText(insMeta, 11, doc.speaker)
                        bindOptionalInt(insMeta, 12, doc.chapterIndex)
                        bindOptionalInt(insMeta, 13, doc.utf16Offset)
                        sqlite3_bind_double(insMeta, 14, doc.createdAt.timeIntervalSince1970)
                        sqlite3_bind_double(insMeta, 15, doc.updatedAt.timeIntervalSince1970)
                        bindText(insMeta, 16, doc.fingerprint)
                        try stepDone(handle, insMeta)
                        targetRowID = sqlite3_last_insert_rowid(handle)
                    }

                    let titleTokens = SearchTokenizer.indexText(doc.title, maxCharacters: 4_000)
                    let bodyTokens = SearchTokenizer.indexText(doc.rawBody, maxCharacters: 80_000)
                    let auxTokens = SearchTokenizer.indexText(doc.rawAux, maxCharacters: 40_000)

                    sqlite3_reset(insFTS)
                    sqlite3_bind_int64(insFTS, 1, targetRowID)
                    bindText(insFTS, 2, titleTokens)
                    bindText(insFTS, 3, bodyTokens)
                    bindText(insFTS, 4, auxTokens)
                    try stepDone(handle, insFTS)
                }
            }
        }
    }

    public func search(
        query: String,
        entityTypes: [FTSIndexEntityType],
        folderTag: String? = nil,
        bookmarkedChatsOnly: Bool = false,
        includeAux: Bool = true,
        limit: Int = 30
    ) throws -> [FTSHitRecord] {
        let parsed = SearchTokenizer.parseQuery(query)
        guard !parsed.isEmpty, !entityTypes.isEmpty else { return [] }
        let handle = try ensureOpen()

        let typePlaceholders = entityTypes.map { _ in "?" }.joined(separator: ",")
        let matchExpr = includeAux
            ? parsed.ftsMatchExpression
            : "{title_tokens body_tokens} : (\(parsed.ftsMatchExpression))"

        var sql = """
        SELECT
            m.doc_key, m.entity_type, m.parent_id, m.item_id, m.title, m.subtitle,
            m.folder_tag, m.is_bookmarked, m.is_other_branch,
            m.role, m.speaker, m.chapter_index, m.utf16_offset, m.created_at, m.updated_at,
            bm25(search_docs, 3.0, 1.0, 0.8) AS rank_score
        FROM search_docs
        JOIN search_meta m ON m.rowid = search_docs.rowid
        WHERE search_docs MATCH ?
          AND m.entity_type IN (\(typePlaceholders))
        """
        if folderTag != nil {
            sql += " AND m.folder_tag = ?"
        }
        if bookmarkedChatsOnly {
            sql += " AND m.parent_id IN (SELECT parent_id FROM search_meta WHERE entity_type = 'message' AND is_bookmarked = 1)"
        }
        sql += " ORDER BY rank_score ASC, m.updated_at DESC, m.doc_key ASC LIMIT ?;"

        let stmt = try prepare(handle, sql)
        defer { sqlite3_finalize(stmt) }

        var paramIdx: Int32 = 1
        bindText(stmt, paramIdx, matchExpr)
        paramIdx += 1
        for type in entityTypes {
            bindText(stmt, paramIdx, type.rawValue)
            paramIdx += 1
        }
        if let folderTag {
            bindText(stmt, paramIdx, folderTag)
            paramIdx += 1
        }
        sqlite3_bind_int(stmt, paramIdx, Int32(max(1, limit)))

        var hits: [FTSHitRecord] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let entityType = FTSIndexEntityType(rawValue: columnString(stmt, 1)) else { continue }
                hits.append(FTSHitRecord(
                    docKey: columnString(stmt, 0),
                    entityType: entityType,
                    parentID: columnString(stmt, 2),
                    itemID: columnString(stmt, 3),
                    title: columnString(stmt, 4),
                    subtitle: columnString(stmt, 5),
                    folderTag: columnOptionalString(stmt, 6),
                    isBookmarked: sqlite3_column_int(stmt, 7) != 0,
                    isOtherBranch: sqlite3_column_int(stmt, 8) != 0,
                    role: columnOptionalString(stmt, 9),
                    speaker: columnOptionalString(stmt, 10),
                    chapterIndex: columnOptionalInt(stmt, 11),
                    utf16Offset: columnOptionalInt(stmt, 12),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 13)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 14)),
                    bm25Score: sqlite3_column_double(stmt, 15)
                ))
            } else {
                try checkStepTerminal(handle, rc)
                break
            }
        }
        return hits
    }

    // MARK: - Persistent RAG Chunk & Embedding Metadata Engine

    public func isRAGVolumeUpToDate(volumeID: UUID, contentHash: String) throws -> Bool {
        let handle = try ensureOpen()
        let stmt = try prepare(handle, "SELECT content_hash FROM rag_volumes WHERE volume_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, volumeID.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
        return columnString(stmt, 0) == contentHash
    }

    public func hasRAGVolume(_ volumeID: UUID) throws -> Bool {
        let handle = try ensureOpen()
        let stmt = try prepare(handle, "SELECT 1 FROM rag_volumes WHERE volume_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, volumeID.uuidString)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    public func storeRAGVolume(
        volumeID: UUID,
        title: String,
        contentHash: String,
        chunks: [RAGStoredChunk]
    ) throws {
        let handle = try ensureOpen()
        let volStr = volumeID.uuidString

        try withTransaction(handle) {
            try deleteRAGChunks(handle: handle, volumeIDString: volStr)

            let insChunk = try prepare(handle, """
            INSERT INTO rag_chunks(
                chunk_id, volume_id, document_title, section_index, section_title,
                utf16_offset, utf16_length, text_hash
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """)
            defer { sqlite3_finalize(insChunk) }

            let insFTS = try prepare(handle, """
            INSERT INTO rag_chunks_fts(rowid, title_tokens, body_tokens)
            VALUES (?, ?, ?);
            """)
            defer { sqlite3_finalize(insFTS) }

            for chunk in chunks {
                sqlite3_reset(insChunk)
                bindText(insChunk, 1, chunk.chunkID)
                bindText(insChunk, 2, volStr)
                bindText(insChunk, 3, chunk.documentTitle)
                sqlite3_bind_int(insChunk, 4, Int32(chunk.sectionIndex))
                bindText(insChunk, 5, chunk.sectionTitle)
                sqlite3_bind_int(insChunk, 6, Int32(chunk.utf16Offset))
                sqlite3_bind_int(insChunk, 7, Int32(chunk.utf16Length))
                bindText(insChunk, 8, Self.textHashHex(chunk.rawText))
                try stepDone(handle, insChunk)

                let rowid = sqlite3_last_insert_rowid(handle)
                sqlite3_reset(insFTS)
                sqlite3_bind_int64(insFTS, 1, rowid)
                bindText(insFTS, 2, SearchTokenizer.indexText("\(chunk.documentTitle) \(chunk.sectionTitle)", maxCharacters: 2_000))
                bindText(insFTS, 3, SearchTokenizer.indexText(chunk.rawText, maxCharacters: 8_000))
                try stepDone(handle, insFTS)
            }

            let upsertVol = try prepare(handle, """
            INSERT OR REPLACE INTO rag_volumes(
                volume_id, title, content_hash, chunk_count, embedding_model, embedded_count, updated_at
            ) VALUES (?, ?, ?, ?, '', 0, ?);
            """)
            defer { sqlite3_finalize(upsertVol) }
            bindText(upsertVol, 1, volStr)
            bindText(upsertVol, 2, title)
            bindText(upsertVol, 3, contentHash)
            sqlite3_bind_int(upsertVol, 4, Int32(chunks.count))
            sqlite3_bind_double(upsertVol, 5, Date().timeIntervalSince1970)
            try stepDone(handle, upsertVol)
        }
    }

    public func removeRAGVolume(_ volumeID: UUID) throws {
        let handle = try ensureOpen()
        let volStr = volumeID.uuidString
        try withTransaction(handle) {
            try deleteRAGChunks(handle: handle, volumeIDString: volStr)
            let stmt = try prepare(handle, "DELETE FROM rag_volumes WHERE volume_id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, volStr)
            try stepDone(handle, stmt)
        }
    }

    private func deleteRAGChunks(handle: OpaquePointer, volumeIDString: String) throws {
        let findStmt = try prepare(handle, "SELECT rowid FROM rag_chunks WHERE volume_id = ?;")
        defer { sqlite3_finalize(findStmt) }
        bindText(findStmt, 1, volumeIDString)
        var rowIDs: [Int64] = []
        while sqlite3_step(findStmt) == SQLITE_ROW {
            rowIDs.append(sqlite3_column_int64(findStmt, 0))
        }
        guard !rowIDs.isEmpty else { return }

        let delFTS = try prepare(handle, "DELETE FROM rag_chunks_fts WHERE rowid = ?;")
        defer { sqlite3_finalize(delFTS) }
        for rid in rowIDs {
            sqlite3_reset(delFTS)
            sqlite3_bind_int64(delFTS, 1, rid)
            try stepDone(handle, delFTS)
        }

        let delChunks = try prepare(handle, "DELETE FROM rag_chunks WHERE volume_id = ?;")
        defer { sqlite3_finalize(delChunks) }
        bindText(delChunks, 1, volumeIDString)
        try stepDone(handle, delChunks)
    }

    public func searchRAGLexical(
        volumeIDs: [UUID],
        query: String,
        chapterLimits: [UUID: Int] = [:],
        useOR: Bool = false,
        limit: Int = 60
    ) throws -> [RAGLexicalCandidate] {
        guard !volumeIDs.isEmpty else { return [] }
        let parsed = SearchTokenizer.parseQuery(query, useOR: useOR)
        guard !parsed.isEmpty else { return [] }
        let handle = try ensureOpen()

        let volumeClauses = volumeIDs.map { vid -> String in
            chapterLimits[vid] != nil ? "(c.volume_id = ? AND c.section_index <= ?)" : "(c.volume_id = ?)"
        }.joined(separator: " OR ")
        let sql = """
        SELECT
            c.chunk_id, c.volume_id, c.document_title, c.section_index, c.section_title,
            c.utf16_offset, c.utf16_length, c.text_hash,
            bm25(rag_chunks_fts, 2.5, 1.0) AS rank_score
        FROM rag_chunks_fts
        JOIN rag_chunks c ON c.rowid = rag_chunks_fts.rowid
        WHERE rag_chunks_fts MATCH ?
          AND (\(volumeClauses))
        ORDER BY rank_score ASC
        LIMIT ?;
        """
        let stmt = try prepare(handle, sql)
        defer { sqlite3_finalize(stmt) }

        var idx: Int32 = 1
        bindText(stmt, idx, parsed.ftsMatchExpression)
        idx += 1
        for vid in volumeIDs {
            bindText(stmt, idx, vid.uuidString)
            idx += 1
            if let cap = chapterLimits[vid] {
                sqlite3_bind_int(stmt, idx, Int32(cap))
                idx += 1
            }
        }
        sqlite3_bind_int(stmt, idx, Int32(max(1, limit)))

        var candidates: [RAGLexicalCandidate] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let vid = UUID(uuidString: columnString(stmt, 1)) else { continue }
                let secIdx = Int(sqlite3_column_int(stmt, 3))
                if let cap = chapterLimits[vid], secIdx > cap { continue }
                candidates.append(RAGLexicalCandidate(
                    chunkID: columnString(stmt, 0),
                    volumeID: vid,
                    documentTitle: columnString(stmt, 2),
                    sectionIndex: secIdx,
                    sectionTitle: columnString(stmt, 4),
                    utf16Offset: Int(sqlite3_column_int(stmt, 5)),
                    utf16Length: Int(sqlite3_column_int(stmt, 6)),
                    textHash: columnString(stmt, 7),
                    bm25Rank: sqlite3_column_double(stmt, 8)
                ))
                if candidates.count >= limit { break }
            } else {
                try checkStepTerminal(handle, rc)
                break
            }
        }
        return candidates
    }

    public struct StoredVector: Sendable {
        public let textHash: String
        public let values: [Float]

        public init(textHash: String, values: [Float]) {
            self.textHash = textHash
            self.values = values
        }
    }

    public func passageVectors(ids: [String], model: String) throws -> [String: StoredVector] {
        guard !ids.isEmpty else { return [:] }
        let db = try ensureOpen()
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let stmt = try prepare(db, "SELECT chunk_id, text_hash, embedding_blob FROM rag_chunks WHERE embedding_model = ? AND chunk_id IN (\(placeholders));")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, model)
        for (i, key) in ids.enumerated() { bindText(stmt, Int32(i + 2), key) }
        var values: [String: StoredVector] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                let size = Int(sqlite3_column_bytes(stmt, 2))
                guard size > 0, size <= 65536, size.isMultiple(of: 4), let bytes = sqlite3_column_blob(stmt, 2) else { continue }
                let floats = (0..<size / 4).map { bytes.loadUnaligned(fromByteOffset: 4 * $0, as: Float.self) }
                values[columnString(stmt, 0)] = StoredVector(textHash: columnString(stmt, 1), values: floats)
            } else {
                try checkStepTerminal(db, rc)
                break
            }
        }
        return values
    }

    public func storePassageVectors(_ vectors: [String: StoredVector], model: String) throws {
        guard !vectors.isEmpty else { return }
        let db = try ensureOpen()
        try withTransaction(db) {
            let stmt = try prepare(db, "UPDATE rag_chunks SET embedding_model = ?, embedding_blob = ? WHERE chunk_id = ? AND text_hash = ?;")
            defer { sqlite3_finalize(stmt) }
            for (id, row) in vectors {
                sqlite3_reset(stmt)
                bindText(stmt, 1, model)
                _ = row.values.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32($0.count), Self.transientDestructor) }
                bindText(stmt, 3, id)
                bindText(stmt, 4, row.textHash)
                try stepDone(db, stmt)
            }
        }
    }

    public func fetchRAGChunkMetadata(
        volumeIDs: [UUID],
        chapterLimits: [UUID: Int] = [:]
    ) throws -> [RAGLexicalCandidate] {
        guard !volumeIDs.isEmpty else { return [] }
        let handle = try ensureOpen()
        let placeholders = volumeIDs.map { _ in "?" }.joined(separator: ",")
        let sql = """
        SELECT
            chunk_id, volume_id, document_title, section_index, section_title,
            utf16_offset, utf16_length, text_hash
        FROM rag_chunks
        WHERE volume_id IN (\(placeholders))
        ORDER BY volume_id, section_index, utf16_offset;
        """
        let stmt = try prepare(handle, sql)
        defer { sqlite3_finalize(stmt) }

        var idx: Int32 = 1
        for vid in volumeIDs {
            bindText(stmt, idx, vid.uuidString)
            idx += 1
        }

        var result: [RAGLexicalCandidate] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let vid = UUID(uuidString: columnString(stmt, 1)) else { continue }
                let secIdx = Int(sqlite3_column_int(stmt, 3))
                if let cap = chapterLimits[vid], secIdx > cap { continue }
                result.append(RAGLexicalCandidate(
                    chunkID: columnString(stmt, 0),
                    volumeID: vid,
                    documentTitle: columnString(stmt, 2),
                    sectionIndex: secIdx,
                    sectionTitle: columnString(stmt, 4),
                    utf16Offset: Int(sqlite3_column_int(stmt, 5)),
                    utf16Length: Int(sqlite3_column_int(stmt, 6)),
                    textHash: columnString(stmt, 7),
                    bm25Rank: 0
                ))
            } else {
                try checkStepTerminal(handle, rc)
                break
            }
        }
        return result
    }

    // MARK: - Diagnostics & Maintenance

    public func stats() -> FullTextIndexStats {
        guard let handle = try? ensureOpen() else { return FullTextIndexStats() }
        var out = FullTextIndexStats()
        out.conversationCount = Int(querySingleInt32(handle, sql: "SELECT COUNT(*) FROM search_meta WHERE entity_type = 'conversation';") ?? 0)
        out.messageCount = Int(querySingleInt32(handle, sql: "SELECT COUNT(*) FROM search_meta WHERE entity_type = 'message';") ?? 0)
        out.bookChunkCount = Int(querySingleInt32(handle, sql: "SELECT COUNT(*) FROM search_meta WHERE entity_type = 'book_chunk';") ?? 0)
        out.ragVolumeCount = Int(querySingleInt32(handle, sql: "SELECT COUNT(*) FROM rag_volumes;") ?? 0)
        out.ragChunkCount = Int(querySingleInt32(handle, sql: "SELECT COUNT(*) FROM rag_chunks;") ?? 0)
        if let databaseURL,
           let values = try? databaseURL.resourceValues(forKeys: [.fileSizeKey]),
           let size = values.fileSize {
            out.databaseBytes = Int64(size)
        }
        return out
    }

    public func resetGlobalSearchTables() throws {
        let handle = try ensureOpen()
        try withTransaction(handle) {
            try exec(handle, "DELETE FROM search_docs;")
            try exec(handle, "DELETE FROM search_meta;")
            try exec(handle, "DELETE FROM index_state;")
        }
    }

    public func resetAll() throws {
        let handle = try ensureOpen()
        try withTransaction(handle) {
            try exec(handle, "DELETE FROM search_docs;")
            try exec(handle, "DELETE FROM search_meta;")
            try exec(handle, "DELETE FROM rag_volumes;")
            try exec(handle, "DELETE FROM rag_chunks;")
            try exec(handle, "DELETE FROM rag_chunks_fts;")
            try exec(handle, "DELETE FROM index_state;")
        }
    }

    // MARK: - Low-level SQLite Helpers

    private func withTransaction(_ handle: OpaquePointer, _ body: () throws -> Void) throws {
        try exec(handle, "BEGIN IMMEDIATE;")
        do {
            try body()
            try exec(handle, "COMMIT;")
            if !walBackupExclusionApplied {
                walBackupExclusionApplied = true
                applyFileProtectionIfNeeded()
            }
        } catch {
            if db == handle {
                try? exec(handle, "ROLLBACK;")
            }
            throw error
        }
    }

    private func discardCorruptedDatabase(_ handle: OpaquePointer) {
        guard db == handle else { return }
        dbBox = nil
        walBackupExclusionApplied = false
        if let databaseURL {
            try? FileManager.default.removeItem(at: databaseURL)
            try? FileManager.default.removeItem(atPath: databaseURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: databaseURL.path + "-shm")
        }
    }

    private func isCorruptionCode(_ rc: Int32) -> Bool {
        let base = rc & 0xFF
        return base == SQLITE_CORRUPT || base == SQLITE_NOTADB
    }

    private func checkStepTerminal(_ handle: OpaquePointer, _ rc: Int32) throws {
        guard rc != SQLITE_DONE && rc != SQLITE_ROW else { return }
        let message = lastErrorMessage(handle)
        if isCorruptionCode(rc) {
            discardCorruptedDatabase(handle)
        }
        throw FTSDatabaseError.executionFailed(message)
    }

    private func exec(_ handle: OpaquePointer, _ sql: String) throws {
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? lastErrorMessage(handle)
            sqlite3_free(errPtr)
            if isCorruptionCode(rc) {
                discardCorruptedDatabase(handle)
            }
            throw FTSDatabaseError.executionFailed(msg)
        }
    }

    private func prepare(_ handle: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            let msg = lastErrorMessage(handle)
            if let stmt { sqlite3_finalize(stmt) }
            if isCorruptionCode(rc) {
                discardCorruptedDatabase(handle)
            }
            throw FTSDatabaseError.statementFailed(msg)
        }
        return prepared
    }

    private func stepDone(_ handle: OpaquePointer, _ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        try checkStepTerminal(handle, rc)
    }

    private func querySingleInt32(_ handle: OpaquePointer, sql: String) -> Int32? {
        guard let stmt = try? prepare(handle, sql) else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int(stmt, 0)
    }

    private func lastErrorMessage(_ handle: OpaquePointer) -> String {
        sqlite3_errmsg(handle).map { String(cString: $0) } ?? "SQLite error"
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, Self.transientDestructor)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            bindText(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer, _ index: Int32, _ value: Int?) {
        if let value {
            sqlite3_bind_int(stmt, index, Int32(value))
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: ptr)
    }

    private func columnOptionalString(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    private func columnOptionalInt(_ stmt: OpaquePointer, _ index: Int32) -> Int? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int(stmt, 0 + index))
    }
}
