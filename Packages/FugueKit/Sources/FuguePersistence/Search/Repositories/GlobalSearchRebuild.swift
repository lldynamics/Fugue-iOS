import Darwin
import Foundation
import SQLite3

/// Only create a scratch database once the owner holds a live, named lease.
final class SearchRebuildScratchFile {
    private static var directory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("fugue-search-rebuild", isDirectory: true) }
    let url: URL
    private let lease: URL
    private let descriptor: Int32

    init() throws {
        let files = FileManager.default
        try files.createDirectory(at: Self.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Self.removeAbandonedFiles()
        (lease, descriptor) = try Self.acquireLease()
        url = lease.deletingPathExtension().appendingPathExtension("sqlite")
        try Data().write(to: url, options: .withoutOverwriting)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #if os(iOS)
        try files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }

    private static func acquireLease() throws -> (URL, Int32) {
        // A concurrent sweep can see the directory entry before open acquires O_EXLOCK.
        // If it wins, it either still holds the lock or has already unlinked the file.
        for _ in 0..<8 {
            let path = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("lock")
            let fd = Darwin.open(path.path, O_RDWR | O_CREAT | O_EXCL | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                if errno == EWOULDBLOCK { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                Darwin.close(fd)
                throw error
            }
            if info.st_nlink > 0 { return (path, fd) }
            Darwin.close(fd)
        }
        throw POSIXError(.EAGAIN)
    }

    deinit {
        guard descriptor >= 0 else { return }
        Self.removeFiles(for: lease)
        Darwin.close(descriptor)
    }

    static func removeAbandonedFiles() {
        let files = FileManager.default
        guard let paths = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for path in paths where path.pathExtension == "lock" && UUID(uuidString: path.deletingPathExtension().lastPathComponent) != nil {
            let fd = Darwin.open(path.path, O_RDWR | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            removeFiles(for: path)
            Darwin.close(fd)
        }
    }

    private static func removeFiles(for lease: URL) {
        let path = lease.deletingPathExtension().appendingPathExtension("sqlite").path
        for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        try? FileManager.default.removeItem(at: lease)
    }
}

/// Connection-private, file-backed staging. A row with NULL tokens retains the current
/// postings; changed rows carry only normalized tokens and the usual contentless metadata.
final class GlobalSearchRebuild {
    enum Conflict: Error { case externalWrite }

    let id = UUID()
    let force: Bool
    private let database: SQLiteSearchDatabase
    private let scratch: SearchRebuildScratchFile
    private let includeBooks: Bool
    private let scope: String
    private let dataVersion: Int32
    private static let columns = """
        doc_key, entity_type, parent_id, item_id, title, subtitle, folder_tag, is_bookmarked,
        is_other_branch, role, speaker, chapter_index, utf16_offset, created_at, updated_at, fingerprint
        """
    private var changedKeys = Set<String>()
    private var changedConversations = Set<UUID>()
    private var changedBooks = Set<UUID>()
    private var changedTypes = Set<FTSIndexEntityType>()
    var invalidated = false

    init(database: SQLiteSearchDatabase, conversations: Bool, books: Bool, force: Bool) throws {
        self.database = database
        self.force = force
        self.includeBooks = books
        self.scope = switch (conversations, books) {
        case (true, true): "1"
        case (true, false): "m.entity_type IN ('conversation', 'message')"
        case (false, true): "m.entity_type = 'book_chunk'"
        case (false, false): "0"
        }
        let handle = try database.ensureOpen()
        dataVersion = try database.requiredInt32(handle, sql: "PRAGMA main.data_version;")
        // Apple SQLite may keep even TEMP_STORE=FILE tables entirely in its page cache.
        // Attach a protected, named scratch file to bound memory on large libraries.
        scratch = try SearchRebuildScratchFile()
        let attach = try database.prepare(handle, "ATTACH DATABASE ? AS staging;")
        defer { sqlite3_finalize(attach) }
        database.bindText(attach, 1, scratch.url.path)
        try database.stepDone(handle, attach)
        try database.exec(handle, """
            PRAGMA staging.locking_mode = EXCLUSIVE;
            PRAGMA staging.journal_mode = OFF;
            PRAGMA staging.synchronous = OFF;
            PRAGMA staging.cache_size = -2048;
            CREATE TABLE staging.rebuild_docs AS SELECT \(Self.columns), CAST(NULL AS TEXT) AS title_tokens,
                CAST(NULL AS TEXT) AS body_tokens, CAST(NULL AS TEXT) AS aux_tokens FROM main.search_meta WHERE 0;
            CREATE UNIQUE INDEX staging.rebuild_doc_key ON rebuild_docs(doc_key);
            CREATE INDEX staging.rebuild_parent ON rebuild_docs(parent_id, entity_type);
            CREATE TABLE staging.rebuild_books(parent_id TEXT PRIMARY KEY, missing TEXT) WITHOUT ROWID;
            CREATE TABLE staging.rebuild_removed(rowid INTEGER PRIMARY KEY);
            """)
    }

    static func discard(in database: SQLiteSearchDatabase) {
        guard let handle = try? database.ensureOpen() else { return }
        try? database.exec(handle, "DETACH DATABASE staging;")
    }

    // Also protect removals for keys not yet in the live index. They create no SQLite row change.
    func preserve(documents: [FTSIndexedDocument], removing ids: Set<UUID>) {
        changedKeys.formUnion(documents.lazy.map(\.docKey))
        changedKeys.formUnion(ids.lazy.map { "msg:\($0.uuidString)" })
    }

    func preserve(conversation id: UUID) { changedConversations.insert(id) }
    func preserve(book id: UUID) { changedBooks.insert(id) }
    func preserve(type: FTSIndexEntityType) { changedTypes.insert(type) }

    func stage(_ documents: [FTSIndexedDocument]) throws {
        guard !documents.isEmpty else { return }
        let handle = try database.ensureOpen()
        try database.withTransaction(handle, deferred: true) {
            try autoreleasepool { try write(documents, handle: handle) }
        }
    }

    private func write(_ documents: [FTSIndexedDocument], handle: OpaquePointer) throws {
        let fingerprint = try database.prepare(handle, "SELECT fingerprint FROM search_meta WHERE doc_key = ?;")
        defer { sqlite3_finalize(fingerprint) }
        let retain = try database.prepare(handle, "INSERT OR REPLACE INTO staging.rebuild_docs(doc_key, entity_type, parent_id) VALUES (?, ?, ?);")
        defer { sqlite3_finalize(retain) }
        let insert = try database.prepare(handle, """
            INSERT OR REPLACE INTO staging.rebuild_docs(\(Self.columns), title_tokens, body_tokens, aux_tokens)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """)
        defer { sqlite3_finalize(insert) }
        for doc in documents {
            try Task.checkCancellation()
            if !force {
                sqlite3_reset(fingerprint)
                database.bindText(fingerprint, 1, doc.docKey)
                let rc = sqlite3_step(fingerprint)
                try database.checkStepTerminal(handle, rc)
                if rc == SQLITE_ROW && database.columnString(fingerprint, 0) == doc.fingerprint {
                    sqlite3_reset(retain)
                    database.bindText(retain, 1, doc.docKey)
                    database.bindText(retain, 2, doc.entityType.rawValue)
                    database.bindText(retain, 3, doc.parentID)
                    try database.stepDone(handle, retain)
                    continue
                }
            }
            sqlite3_reset(insert)
            database.bindDocument(doc, to: insert)
            database.bindText(insert, 17, SearchTokenizer.indexText(doc.title, maxCharacters: 4_000))
            database.bindText(insert, 18, SearchTokenizer.indexText(doc.rawBody, maxCharacters: 80_000))
            database.bindText(insert, 19, SearchTokenizer.indexText(doc.rawAux, maxCharacters: 40_000))
            try database.stepDone(handle, insert)
        }
    }

    /// A matching manifest fingerprint can retain a chapter without reading its blob.
    func retainChapterIfCurrent(key: String, fingerprint: String) throws -> Bool {
        let handle = try database.ensureOpen()
        let stmt = try database.prepare(handle, """
            INSERT OR REPLACE INTO staging.rebuild_docs(doc_key, entity_type, parent_id)
            SELECT doc_key, entity_type, parent_id FROM search_meta WHERE doc_key = ? AND fingerprint = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        database.bindText(stmt, 1, key)
        database.bindText(stmt, 2, fingerprint)
        try database.stepDone(handle, stmt)
        return sqlite3_changes(handle) != 0
    }

    func finishBook(_ id: UUID, missing: Set<String>) throws {
        let handle = try database.ensureOpen()
        let stmt = try database.prepare(handle, "INSERT OR REPLACE INTO staging.rebuild_books VALUES (?, ?);")
        defer { sqlite3_finalize(stmt) }
        database.bindText(stmt, 1, id.uuidString)
        database.bindOptionalText(stmt, 2, missing.isEmpty ? nil : missing.sorted().joined(separator: ","))
        try database.stepDone(handle, stmt)
    }

    func publish(readyKey: String?) throws {
        guard !invalidated else { throw CancellationError() }
        let handle = try database.ensureOpen()
        try database.withTransaction(handle) {
            // A second runtime/process can share the file. Re-read the source if it committed
            // while this connection was staging. BEGIN IMMEDIATE closes the check/commit race.
            guard try dataVersion == database.requiredInt32(handle, sql: "PRAGMA main.data_version;") else {
                throw Conflict.externalWrite
            }
            for key in changedKeys { try retainLiveRows(matching: "doc_key = ?", value: key, handle: handle) }
            for id in changedConversations {
                try retainLiveRows(matching: "entity_type != 'book_chunk' AND parent_id = ?", value: id.uuidString, handle: handle)
            }
            for id in changedBooks {
                try retainLiveRows(matching: "entity_type = 'book_chunk' AND parent_id = ?", value: id.uuidString, handle: handle)
                let stmt = try database.prepare(handle, """
                    INSERT OR REPLACE INTO staging.rebuild_books VALUES (?1, (SELECT value FROM index_state WHERE key = 'missing_book_chapters:' || ?1));
                    """)
                defer { sqlite3_finalize(stmt) }
                database.bindText(stmt, 1, id.uuidString)
                try database.stepDone(handle, stmt)
            }
            for type in changedTypes { try retainLiveRows(matching: "entity_type = ?", value: type.rawValue, handle: handle) }
            try Task.checkCancellation()
            if includeBooks && !changedTypes.contains(.bookChunk) {
                try database.exec(handle, """
                    CREATE TEMP VIEW rebuild_stale_books AS SELECT DISTINCT parent_id FROM search_meta
                        WHERE entity_type = 'book_chunk' AND parent_id NOT IN (SELECT parent_id FROM staging.rebuild_books);
                    DELETE FROM rag_chunks_fts WHERE rowid IN (SELECT rowid FROM rag_chunks WHERE volume_id IN rebuild_stale_books);
                    DELETE FROM rag_chunks WHERE volume_id IN rebuild_stale_books;
                    DELETE FROM rag_volumes WHERE volume_id IN rebuild_stale_books;
                    DROP VIEW temp.rebuild_stale_books;
                    DELETE FROM index_state WHERE key GLOB 'missing_book_chapters:*';
                    INSERT INTO index_state SELECT 'missing_book_chapters:' || parent_id, missing FROM staging.rebuild_books WHERE missing IS NOT NULL;
                    """)
            }
            try database.exec(handle, """
                INSERT INTO staging.rebuild_removed SELECT m.rowid FROM search_meta m
                    LEFT JOIN staging.rebuild_docs d ON d.doc_key = m.doc_key
                    WHERE (\(scope)) AND (d.doc_key IS NULL OR d.title_tokens IS NOT NULL);
                DELETE FROM search_docs WHERE rowid IN staging.rebuild_removed;
                DELETE FROM search_meta WHERE rowid IN staging.rebuild_removed;
                INSERT INTO search_meta(\(Self.columns)) SELECT \(Self.columns) FROM staging.rebuild_docs WHERE title_tokens IS NOT NULL;
                """)
            // A single virtual-table INSERT SELECT can buffer the whole library inside SQLite.
            // Limit each statement's postings while retaining one atomic publish transaction.
            let insert = try database.prepare(handle, """
                INSERT INTO search_docs(rowid, title_tokens, body_tokens, aux_tokens)
                SELECT m.rowid, d.title_tokens, d.body_tokens, d.aux_tokens FROM staging.rebuild_docs d
                JOIN search_meta m ON m.doc_key = d.doc_key WHERE d.rowid BETWEEN ? AND ? AND d.title_tokens IS NOT NULL;
                """)
            defer { sqlite3_finalize(insert) }
            let maxID = try database.prepare(handle, "SELECT max(rowid) FROM staging.rebuild_docs WHERE title_tokens IS NOT NULL;")
            defer { sqlite3_finalize(maxID) }
            let rc = sqlite3_step(maxID)
            try database.checkStepTerminal(handle, rc)
            let end = sqlite3_column_int64(maxID, 0)
            for start in stride(from: Int64(1), through: end, by: 256) {
                try Task.checkCancellation()
                sqlite3_reset(insert)
                sqlite3_bind_int64(insert, 1, start)
                sqlite3_bind_int64(insert, 2, start + 255)
                try database.stepDone(handle, insert)
            }
            if let readyKey { try database.writeState("1", key: readyKey, handle: handle) }
            try Task.checkCancellation()
        }
    }

    private func retainLiveRows(matching clause: String, value: String, handle: OpaquePointer) throws {
        for sql in [
            "DELETE FROM staging.rebuild_docs WHERE \(clause);",
            "INSERT OR REPLACE INTO staging.rebuild_docs(doc_key, entity_type, parent_id) SELECT doc_key, entity_type, parent_id FROM search_meta WHERE \(clause);"
        ] {
            let stmt = try database.prepare(handle, sql)
            defer { sqlite3_finalize(stmt) }
            database.bindText(stmt, 1, value)
            try database.stepDone(handle, stmt)
        }
    }
}
