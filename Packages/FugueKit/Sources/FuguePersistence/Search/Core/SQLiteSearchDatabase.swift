import CryptoKit
import Foundation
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

/// Low-level SQLite3 connection manager owning lifecycle, WAL / file-protection / backup exclusion,
/// Schema v3 migrations, corruption self-healing, transactions, and statement binding helpers.
///
/// Not thread-safe on its own; callers serialize access through `SearchIndexRuntime`.
final class SQLiteSearchDatabase {
    static let schemaVersion: Int32 = 3
    static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    let databaseURL: URL?
    private var dbBox: SQLiteHandleBox?
    private var db: OpaquePointer? { dbBox?.pointer }
    private var walBackupExclusionApplied = false

    init(databaseURL: URL?) {
        self.databaseURL = databaseURL
    }

    static func defaultDatabaseURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("fugue-search-fts5.sqlite")
    }

    static func textHashHex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Lifecycle & Schema Migration

    func ensureOpen() throws -> OpaquePointer {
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
                removeDatabaseFiles(at: databaseURL)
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
                removeDatabaseFiles(at: databaseURL)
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

    private func removeDatabaseFiles(at url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(atPath: url.path + "-wal")
        try? FileManager.default.removeItem(atPath: url.path + "-shm")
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

    // MARK: - Introspection, Index State & Maintenance

    func columnNames(forTable table: String) throws -> [String] {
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

    func stateValue(forKey key: String) -> String? {
        guard let handle = try? ensureOpen(),
              let stmt = try? prepare(handle, "SELECT value FROM index_state WHERE key = ?;") else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnString(stmt, 0)
    }

    func setStateValue(_ value: String, forKey key: String) throws {
        let handle = try ensureOpen()
        try writeState(value, key: key, handle: handle)
    }

    func writeState(_ value: String?, key: String, handle: OpaquePointer) throws {
        let sql = value == nil
            ? "DELETE FROM index_state WHERE key = ?;"
            : "INSERT OR REPLACE INTO index_state(key, value) VALUES (?, ?);"
        let stmt = try prepare(handle, sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        if let value { bindText(stmt, 2, value) }
        try stepDone(handle, stmt)
    }

    func stats() -> FullTextIndexStats {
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

    func resetAll() throws {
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

    // MARK: - Transactions & Low-Level SQLite Helpers

    func withTransaction(_ handle: OpaquePointer, _ body: () throws -> Void) throws {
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

    func discardCorruptedDatabase(_ handle: OpaquePointer) {
        guard db == handle else { return }
        dbBox = nil
        walBackupExclusionApplied = false
        if let databaseURL {
            removeDatabaseFiles(at: databaseURL)
        }
    }

    private func isCorruptionCode(_ rc: Int32) -> Bool {
        let base = rc & 0xFF
        return base == SQLITE_CORRUPT || base == SQLITE_NOTADB
    }

    func checkStepTerminal(_ handle: OpaquePointer, _ rc: Int32) throws {
        guard rc != SQLITE_DONE && rc != SQLITE_ROW else { return }
        let message = lastErrorMessage(handle)
        if isCorruptionCode(rc) {
            discardCorruptedDatabase(handle)
        }
        throw FTSDatabaseError.executionFailed(message)
    }

    func exec(_ handle: OpaquePointer, _ sql: String) throws {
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

    func prepare(_ handle: OpaquePointer, _ sql: String) throws -> OpaquePointer {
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

    func stepDone(_ handle: OpaquePointer, _ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        try checkStepTerminal(handle, rc)
    }

    func querySingleInt32(_ handle: OpaquePointer, sql: String) -> Int32? {
        guard let stmt = try? prepare(handle, sql) else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int(stmt, 0)
    }

    func lastErrorMessage(_ handle: OpaquePointer) -> String {
        sqlite3_errmsg(handle).map { String(cString: $0) } ?? "SQLite error"
    }

    func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, Self.transientDestructor)
    }

    func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            bindText(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    func bindOptionalInt(_ stmt: OpaquePointer, _ index: Int32, _ value: Int?) {
        if let value {
            sqlite3_bind_int(stmt, index, Int32(value))
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: ptr)
    }

    func columnOptionalString(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    func columnOptionalInt(_ stmt: OpaquePointer, _ index: Int32) -> Int? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int(stmt, index))
    }
}
