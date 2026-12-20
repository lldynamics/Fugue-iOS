import Foundation
import FugueCore
import SQLite3

/// Repository responsible for global contentless-delete FTS5 search tables (`search_docs`, `search_meta`,
/// and missing-chapter repair tracking in `index_state`).
///
/// Operates synchronously on a caller-owned `SQLiteSearchDatabase`; thread-safety is guaranteed by
/// `SearchIndexRuntime` actor serialization.
struct GlobalFTSRepository {
    private static let pendingPDFPageDigest = CASBlobStore.sha256Hex(of: Data("\u{000C}".utf8))
    private static let missingChaptersPrefix = "missing_book_chapters:"

    private let database: SQLiteSearchDatabase

    init(database: SQLiteSearchDatabase) {
        self.database = database
    }

    func indexedConversationSyncState() throws -> IndexedConversationSyncState {
        let handle = try database.ensureOpen()
        var convEpochs: [String: Double] = [:]

        let convStmt = try database.prepare(handle, "SELECT doc_key, updated_at FROM search_meta WHERE entity_type = ?;")
        defer { sqlite3_finalize(convStmt) }
        database.bindText(convStmt, 1, FTSIndexEntityType.conversation.rawValue)
        while try database.stepRow(handle, convStmt) {
            convEpochs[database.columnString(convStmt, 0)] = sqlite3_column_double(convStmt, 1)
        }

        return IndexedConversationSyncState(
            conversationEpochs: convEpochs,
            verifiedAttachmentNames: try indexedAttachmentNames(for: nil)
        )
    }

    func indexedAttachmentNames(for keys: [String]?) throws -> [String: IndexedConversationSyncState.AttachmentNames] {
        if let keys, keys.isEmpty { return [:] }
        let handle = try database.ensureOpen()
        var names: [String: IndexedConversationSyncState.AttachmentNames] = [:]
        let batches: [[String]] = if let keys {
            stride(from: 0, to: keys.count, by: 500).map { Array(keys[$0..<min($0 + 500, keys.count)]) }
        } else {
            [[]]
        }
        for batch in batches {
            var sql = "SELECT doc_key, title, fingerprint FROM search_meta WHERE entity_type = 'message' AND title != ''"
            if !batch.isEmpty { sql += " AND doc_key IN (" + batch.map { _ in "?" }.joined(separator: ",") + ")" }
            let stmt = try database.prepare(handle, sql)
            defer { sqlite3_finalize(stmt) }
            for (offset, key) in batch.enumerated() { database.bindText(stmt, Int32(offset + 1), key) }
            while true {
                let rc = sqlite3_step(stmt)
                try database.checkStepTerminal(handle, rc)
                guard rc == SQLITE_ROW else { break }
                let fingerprint = database.columnString(stmt, 2)
                guard let end = fingerprint.firstIndex(of: ":") else { continue }
                names[database.columnString(stmt, 0)] = .init(names: database.columnString(stmt, 1), sourceDigest: String(fingerprint[..<end]))
            }
        }
        return names
    }

    func removeIndexedConversation(_ conversationID: UUID) throws {
        let handle = try database.ensureOpen()
        let parentKey = conversationID.uuidString
        try database.withTransaction(handle) {
            try deleteGlobalDocs(handle: handle, whereClause: "parent_id = ? AND entity_type != ?") { stmt in
                database.bindText(stmt, 1, parentKey)
                database.bindText(stmt, 2, FTSIndexEntityType.bookChunk.rawValue)
            }
        }
    }

    func invalidateBookVolume(_ volumeID: UUID) throws {
        let handle = try database.ensureOpen()
        let parentKey = volumeID.uuidString
        try database.withTransaction(handle) {
            try database.writeState(nil, key: Self.missingChaptersPrefix + parentKey, handle: handle)
            try deleteGlobalDocs(handle: handle, whereClause: "entity_type = ? AND parent_id = ?") { stmt in
                database.bindText(stmt, 1, FTSIndexEntityType.bookChunk.rawValue)
                database.bindText(stmt, 2, parentKey)
            }
        }
    }

    func indexBookVolume(
        volumeID: UUID,
        title: String,
        importedAt: Date,
        chapters: [BookChapter]
    ) throws {
        try indexBookVolume(volumeID: volumeID, title: title, importedAt: importedAt, positions: chapters.indices) { position in
            let chapter = chapters[position]
            return (chapter.title, CASBlobStore.sha256Hex(of: Data(chapter.text.utf8)))
        } loadText: { chapters[$0].text }
    }

    /// Diff the manifest before reading chapter files. Unchanged chapters never touch CAS.
    func indexBookVolume(
        volumeID: UUID,
        title: String,
        importedAt: Date,
        manifest: [BookChapterMeta],
        store: CASBlobStore = .shared
    ) throws {
        _ = try indexManifest(volumeID: volumeID, title: title, importedAt: importedAt, chapters: manifest[...], store: store)
    }

    func stageBookChapters(
        volumeID: UUID, title: String, importedAt: Date, chapters: ArraySlice<BookChapterMeta>,
        store: CASBlobStore, rebuild: GlobalSearchRebuild
    ) throws -> Set<String> {
        try indexManifest(volumeID: volumeID, title: title, importedAt: importedAt, chapters: chapters, store: store, rebuild: rebuild)
    }

    private func indexManifest(
        volumeID: UUID, title: String, importedAt: Date, chapters: ArraySlice<BookChapterMeta>,
        store: CASBlobStore, rebuild: GlobalSearchRebuild? = nil
    ) throws -> Set<String> {
        try indexBookVolume(volumeID: volumeID, title: title, importedAt: importedAt, positions: chapters.indices,
                            store: store, rebuild: rebuild) { position in
            let chapter = chapters[position]
            return (chapter.title, chapter.blobDigest)
        } loadText: { position in
            let chapter = chapters[position]
            guard chapter.byteSize >= 0, chapter.byteSize <= BookManuscript.maximumTextBytes,
                  let bytes = store.loadData(forDigest: chapter.blobDigest, maximumBytes: chapter.byteSize),
                  bytes.count == chapter.byteSize,
                  CASBlobStore.sha256Hex(of: bytes) == chapter.blobDigest.lowercased() else { return nil }
            return String(data: bytes, encoding: .utf8)
        }
    }

    @discardableResult
    private func indexBookVolume(
        volumeID: UUID,
        title: String,
        importedAt: Date,
        positions: Range<Int>,
        store: CASBlobStore? = nil,
        rebuild: GlobalSearchRebuild? = nil,
        chapterMetadata: (Int) -> (title: String, digest: String),
        loadText: (Int) -> String?
    ) throws -> Set<String> {
        let handle = try database.ensureOpen()
        let volumeKey = volumeID.uuidString
        let key = Self.missingChaptersPrefix + volumeKey
        let previousMissing = Set((database.stateValue(forKey: key) ?? "").split(separator: ",").compactMap {
            $0.split(separator: ":", maxSplits: 1).first.map(String.init)
        })
        var existingFingerprints: [String: String] = [:]

        if rebuild == nil {
            let selectStmt = try database.prepare(
                handle,
                "SELECT doc_key, fingerprint FROM search_meta WHERE entity_type = ? AND parent_id = ?;"
            )
            defer { sqlite3_finalize(selectStmt) }
            database.bindText(selectStmt, 1, FTSIndexEntityType.bookChunk.rawValue)
            database.bindText(selectStmt, 2, volumeKey)
            while try database.stepRow(handle, selectStmt) {
                existingFingerprints[database.columnString(selectStmt, 0)] = database.columnString(selectStmt, 1)
            }
        }

        var docs: [FTSIndexedDocument] = []
        var retained = Set<String>()
        var missing = Set<String>()
        for chapIdx in positions {
            try Task.checkCancellation()
            let chapter = chapterMetadata(chapIdx)
            guard chapter.digest != Self.pendingPDFPageDigest else { continue }
            let docKey = "book:\(volumeKey):\(chapIdx)"
            let fp = "\(title.utf8.count):\(title)\(chapter.title.utf8.count):\(chapter.title)|\(chapter.digest)|\(importedAt.timeIntervalSinceReferenceDate)"
            if !previousMissing.contains(chapter.digest) {
                if let rebuild, !rebuild.force, try rebuild.retainChapterIfCurrent(key: docKey, fingerprint: fp) { continue }
                if existingFingerprints[docKey] == fp {
                    retained.insert(docKey)
                    continue
                }
            }
            guard let text = loadText(chapIdx) else {
                if let rebuild {
                    _ = try rebuild.retainChapterIfCurrent(key: docKey, fingerprint: fp)
                } else if existingFingerprints[docKey] == fp {
                    retained.insert(docKey)
                }
                if let store {
                    let stamp = Self.fileStamp(for: chapter.digest, in: store) ?? ""
                    missing.insert("\(chapter.digest):\(stamp)")
                }
                continue
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let document = FTSIndexedDocument(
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
            )
            if rebuild == nil {
                retained.insert(docKey)
            }
            docs.append(document)
        }
        if let rebuild {
            if !docs.isEmpty { try rebuild.stage(docs) }
            return missing
        }

        let deletedKeys = existingFingerprints.keys.filter { !retained.contains($0) }
        let value = missing.isEmpty ? nil : missing.sorted().joined(separator: ",")
        try applyDocumentChanges(
            handle: handle,
            deletedKeys: deletedKeys,
            changedDocs: docs,
            stateChange: database.stateValue(forKey: key) == value ? nil : (key, value)
        )
        return missing
    }

    private static func fileStamp(for digest: String, in store: CASBlobStore) -> String? {
        guard let url = try? store.fileURL(forDigest: digest),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let bytes = values.fileSize, let date = values.contentModificationDate else { return nil }
        return "\(bytes)/\(date.timeIntervalSinceReferenceDate.bitPattern)"
    }

    /// Probe only previously unavailable chapter blobs so a restore can repair their book without rebuilding the library.
    func booksWithAvailableMissingChapters(in store: CASBlobStore = .shared) throws -> [UUID] {
        let handle = try database.ensureOpen()
        let stmt = try database.prepare(handle, "SELECT key, value FROM index_state WHERE key GLOB ?;")
        defer { sqlite3_finalize(stmt) }
        database.bindText(stmt, 1, Self.missingChaptersPrefix + "*")
        var ready: [UUID] = []
        while try database.stepRow(handle, stmt) {
            let key = database.columnString(stmt, 0)
            let missing = database.columnString(stmt, 1).split(separator: ",")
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

    func updateConversationDocuments(_ documents: [FTSIndexedDocument], removingMessageIDs: Set<UUID>) throws {
        try applyDocumentChanges(
            handle: database.ensureOpen(),
            deletedKeys: removingMessageIDs.map { "msg:\($0.uuidString)" },
            changedDocs: documents
        )
    }

    /// Only fingerprints produced by a tree-aware reconciliation certify a linear history.
    func indexedConversationUsesTree(_ id: UUID) throws -> Bool? {
        let handle = try database.ensureOpen()
        let stmt = try database.prepare(handle, "SELECT fingerprint FROM search_meta WHERE doc_key = ?;")
        defer { sqlite3_finalize(stmt) }
        database.bindText(stmt, 1, "chat:\(id.uuidString)")
        guard try database.stepRow(handle, stmt) else { return nil }
        let fingerprint = database.columnString(stmt, 0)
        if fingerprint.hasPrefix("tree:") { return true }
        if fingerprint.hasPrefix("linear:") { return false }
        return nil
    }

    func syncSingleConversation(conversationID: UUID, documents: [FTSIndexedDocument]) throws {
        let handle = try database.ensureOpen()
        let parentKey = conversationID.uuidString
        var existingFingerprints: [String: String] = [:]

        let selectStmt = try database.prepare(
            handle,
            "SELECT doc_key, fingerprint FROM search_meta WHERE parent_id = ? AND entity_type != ?;"
        )
        defer { sqlite3_finalize(selectStmt) }
        database.bindText(selectStmt, 1, parentKey)
        database.bindText(selectStmt, 2, FTSIndexEntityType.bookChunk.rawValue)
        while try database.stepRow(handle, selectStmt) {
            existingFingerprints[database.columnString(selectStmt, 0)] = database.columnString(selectStmt, 1)
        }

        let incomingKeys = Set(documents.map(\.docKey))
        let deletedKeys = existingFingerprints.keys.filter { !incomingKeys.contains($0) }
        let changedDocs = documents.filter { existingFingerprints[$0.docKey] != $0.fingerprint }
        try applyDocumentChanges(handle: handle, deletedKeys: deletedKeys, changedDocs: changedDocs)
    }

    func indexedBookVolumeSummaries() throws -> [String: IndexedBookVolumeSummary] {
        let handle = try database.ensureOpen()
        let sql = """
        SELECT parent_id, title, COUNT(*)
        FROM search_meta
        WHERE entity_type = ?
        GROUP BY parent_id, title;
        """
        let stmt = try database.prepare(handle, sql)
        defer { sqlite3_finalize(stmt) }
        database.bindText(stmt, 1, FTSIndexEntityType.bookChunk.rawValue)
        var result: [String: IndexedBookVolumeSummary] = [:]
        while try database.stepRow(handle, stmt) {
            let parentID = database.columnString(stmt, 0)
            let title = database.columnString(stmt, 1)
            let count = Int(sqlite3_column_int(stmt, 2))
            result[parentID] = IndexedBookVolumeSummary(title: title, chunkCount: count)
        }
        return result
    }

    func syncDocuments(entityType: FTSIndexEntityType, documents: [FTSIndexedDocument]) throws {
        let handle = try database.ensureOpen()
        var existingFingerprints: [String: String] = [:]

        let sStmt = try database.prepare(handle, "SELECT doc_key, fingerprint FROM search_meta WHERE entity_type = ?;")
        defer { sqlite3_finalize(sStmt) }
        database.bindText(sStmt, 1, entityType.rawValue)
        while try database.stepRow(handle, sStmt) {
            existingFingerprints[database.columnString(sStmt, 0)] = database.columnString(sStmt, 1)
        }

        let incomingKeys = Set(documents.map(\.docKey))
        let deletedKeys = existingFingerprints.keys.filter { !incomingKeys.contains($0) }
        let changedDocs = documents.filter { existingFingerprints[$0.docKey] != $0.fingerprint }
        try applyDocumentChanges(handle: handle, deletedKeys: deletedKeys, changedDocs: changedDocs)
    }

    func syncBookChunks(
        documents: [FTSIndexedDocument],
        retainingParentIDs unchangedParentIDs: Set<String>
    ) throws {
        let handle = try database.ensureOpen()
        var existingEntries: [(docKey: String, parentID: String, fingerprint: String)] = []

        let sStmt = try database.prepare(handle, "SELECT doc_key, parent_id, fingerprint FROM search_meta WHERE entity_type = ?;")
        defer { sqlite3_finalize(sStmt) }
        database.bindText(sStmt, 1, FTSIndexEntityType.bookChunk.rawValue)
        while try database.stepRow(handle, sStmt) {
            existingEntries.append((
                docKey: database.columnString(sStmt, 0),
                parentID: database.columnString(sStmt, 1),
                fingerprint: database.columnString(sStmt, 2)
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

    func historyHits(
        query: String, folderTag: String?, bookmarkedChatsOnly: Bool, includeReasoning: Bool, conversations: Bool, books: Bool,
        conversationIDs: Set<UUID>? = nil, bookIDs: Set<UUID>? = nil
    ) throws -> (conversations: [FTSHitRecord], messages: [FTSHitRecord], books: [FTSHitRecord]) {
        let handle = try database.ensureOpen()
        var titles: [FTSHitRecord] = [], messages: [FTSHitRecord] = [], chapters: [FTSHitRecord] = []
        try database.withTransaction(handle, deferred: true) {
            if conversations {
                titles = try search(query: query, entityTypes: [.conversation], folderTag: folderTag,
                                    bookmarkedChatsOnly: bookmarkedChatsOnly, parentIDs: conversationIDs, limit: 120)
                messages = try search(query: query, entityTypes: [.message], folderTag: folderTag,
                                      bookmarkedChatsOnly: bookmarkedChatsOnly, includeAux: includeReasoning, parentIDs: conversationIDs, limit: 120)
            }
            if books { chapters = try search(query: query, entityTypes: [.bookChunk], parentIDs: bookIDs, limit: 30) }
        }
        return (titles, messages, chapters)
    }

    func search(
        query: String,
        entityTypes: [FTSIndexEntityType],
        folderTag: String? = nil,
        bookmarkedChatsOnly: Bool = false,
        includeAux: Bool = true,
        parentIDs: Set<UUID>? = nil,
        limit: Int = 30
    ) throws -> [FTSHitRecord] {
        let parsed = SearchTokenizer.parseQuery(query)
        guard !parsed.isEmpty, !entityTypes.isEmpty, parentIDs?.isEmpty != true else { return [] }
        let handle = try database.ensureOpen()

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
        if parentIDs != nil {
            // One bound value also covers projects larger than the SQLite host parameter limit.
            sql += " AND m.parent_id IN (SELECT value FROM json_each(?))"
        }
        sql += " ORDER BY rank_score ASC, m.updated_at DESC, m.doc_key ASC LIMIT ?;"

        let stmt = try database.prepare(handle, sql)
        defer { sqlite3_finalize(stmt) }

        var paramIdx: Int32 = 1
        database.bindText(stmt, paramIdx, matchExpr)
        paramIdx += 1
        for type in entityTypes {
            database.bindText(stmt, paramIdx, type.rawValue)
            paramIdx += 1
        }
        if let folderTag {
            database.bindText(stmt, paramIdx, folderTag)
            paramIdx += 1
        }
        if let parentIDs {
            let encoded = try JSONEncoder().encode(parentIDs.map(\.uuidString))
            database.bindText(stmt, paramIdx, String(decoding: encoded, as: UTF8.self))
            paramIdx += 1
        }
        sqlite3_bind_int(stmt, paramIdx, Int32(clamping: max(1, limit)))

        var hits: [FTSHitRecord] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let entityType = FTSIndexEntityType(rawValue: database.columnString(stmt, 1)) else { continue }
                hits.append(FTSHitRecord(
                    docKey: database.columnString(stmt, 0),
                    entityType: entityType,
                    parentID: database.columnString(stmt, 2),
                    itemID: database.columnString(stmt, 3),
                    title: database.columnString(stmt, 4),
                    subtitle: database.columnString(stmt, 5),
                    folderTag: database.columnOptionalString(stmt, 6),
                    isBookmarked: sqlite3_column_int(stmt, 7) != 0,
                    isOtherBranch: sqlite3_column_int(stmt, 8) != 0,
                    role: database.columnOptionalString(stmt, 9),
                    speaker: database.columnOptionalString(stmt, 10),
                    chapterIndex: database.columnOptionalInt(stmt, 11),
                    utf16Offset: database.columnOptionalInt(stmt, 12),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 13)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 14)),
                    bm25Score: sqlite3_column_double(stmt, 15)
                ))
            } else {
                try database.checkStepTerminal(handle, rc)
                break
            }
        }
        return hits
    }

    func resetGlobalSearchTables() throws {
        let handle = try database.ensureOpen()
        try database.withTransaction(handle) {
            try database.exec(handle, "DELETE FROM search_docs;")
            try database.exec(handle, "DELETE FROM search_meta;")
            try database.exec(handle, "DELETE FROM index_state;")
        }
    }

    // MARK: - Internal Document Mutation Helpers

    private func deleteGlobalDocs(
        handle: OpaquePointer,
        whereClause: String,
        bindParams: (OpaquePointer) -> Void
    ) throws {
        let findStmt = try database.prepare(handle, "SELECT rowid FROM search_meta WHERE \(whereClause);")
        defer { sqlite3_finalize(findStmt) }
        bindParams(findStmt)

        var rowIDs: [Int64] = []
        while try database.stepRow(handle, findStmt) {
            rowIDs.append(sqlite3_column_int64(findStmt, 0))
        }
        guard !rowIDs.isEmpty else { return }

        let delFTS = try database.prepare(handle, "DELETE FROM search_docs WHERE rowid = ?;")
        defer { sqlite3_finalize(delFTS) }
        for rid in rowIDs {
            sqlite3_reset(delFTS)
            sqlite3_bind_int64(delFTS, 1, rid)
            try database.stepDone(handle, delFTS)
        }

        let delMeta = try database.prepare(handle, "DELETE FROM search_meta WHERE \(whereClause);")
        defer { sqlite3_finalize(delMeta) }
        bindParams(delMeta)
        try database.stepDone(handle, delMeta)
    }

    private func applyDocumentChanges(
        handle: OpaquePointer,
        deletedKeys: [String],
        changedDocs: [FTSIndexedDocument],
        stateChange: (key: String, value: String?)? = nil
    ) throws {
        guard !deletedKeys.isEmpty || !changedDocs.isEmpty || stateChange != nil else { return }

        try database.withTransaction(handle) {
            if let stateChange {
                try database.writeState(stateChange.value, key: stateChange.key, handle: handle)
            }
            if !deletedKeys.isEmpty {
                let findRowID = try database.prepare(handle, "SELECT rowid FROM search_meta WHERE doc_key = ?;")
                defer { sqlite3_finalize(findRowID) }
                let delFTS = try database.prepare(handle, "DELETE FROM search_docs WHERE rowid = ?;")
                defer { sqlite3_finalize(delFTS) }
                let delMeta = try database.prepare(handle, "DELETE FROM search_meta WHERE rowid = ?;")
                defer { sqlite3_finalize(delMeta) }

                for key in deletedKeys {
                    sqlite3_reset(findRowID)
                    database.bindText(findRowID, 1, key)
                    guard try database.stepRow(handle, findRowID) else { continue }
                    let rid = sqlite3_column_int64(findRowID, 0)

                    sqlite3_reset(delFTS)
                    sqlite3_bind_int64(delFTS, 1, rid)
                    try database.stepDone(handle, delFTS)

                    sqlite3_reset(delMeta)
                    sqlite3_bind_int64(delMeta, 1, rid)
                    try database.stepDone(handle, delMeta)
                }
            }

            if !changedDocs.isEmpty {
                let findRowID = try database.prepare(handle, "SELECT rowid FROM search_meta WHERE doc_key = ?;")
                defer { sqlite3_finalize(findRowID) }
                let delFTS = try database.prepare(handle, "DELETE FROM search_docs WHERE rowid = ?;")
                defer { sqlite3_finalize(delFTS) }
                let insFTS = try database.prepare(handle, """
                INSERT INTO search_docs(rowid, title_tokens, body_tokens, aux_tokens)
                VALUES (?, ?, ?, ?);
                """)
                defer { sqlite3_finalize(insFTS) }
                let insMeta = try database.prepare(handle, """
                INSERT INTO search_meta(
                    doc_key, entity_type, parent_id, item_id, title, subtitle,
                    folder_tag, is_bookmarked, is_other_branch,
                    role, speaker, chapter_index, utf16_offset, created_at, updated_at, fingerprint
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """)
                defer { sqlite3_finalize(insMeta) }
                let updMeta = try database.prepare(handle, """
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
                    database.bindText(findRowID, 1, doc.docKey)
                    let existingRowID: Int64? = try database.stepRow(handle, findRowID) ? sqlite3_column_int64(findRowID, 0) : nil

                    let targetRowID: Int64
                    if let existingRowID {
                        sqlite3_reset(delFTS)
                        sqlite3_bind_int64(delFTS, 1, existingRowID)
                        try database.stepDone(handle, delFTS)

                        sqlite3_reset(updMeta)
                        database.bindText(updMeta, 1, doc.entityType.rawValue)
                        database.bindText(updMeta, 2, doc.parentID)
                        database.bindText(updMeta, 3, doc.itemID)
                        database.bindText(updMeta, 4, doc.title)
                        database.bindText(updMeta, 5, doc.subtitle)
                        database.bindOptionalText(updMeta, 6, doc.folderTag)
                        sqlite3_bind_int(updMeta, 7, doc.isBookmarked ? 1 : 0)
                        sqlite3_bind_int(updMeta, 8, doc.isOtherBranch ? 1 : 0)
                        database.bindOptionalText(updMeta, 9, doc.role)
                        database.bindOptionalText(updMeta, 10, doc.speaker)
                        database.bindOptionalInt(updMeta, 11, doc.chapterIndex)
                        database.bindOptionalInt(updMeta, 12, doc.utf16Offset)
                        sqlite3_bind_double(updMeta, 13, doc.createdAt.timeIntervalSince1970)
                        sqlite3_bind_double(updMeta, 14, doc.updatedAt.timeIntervalSince1970)
                        database.bindText(updMeta, 15, doc.fingerprint)
                        sqlite3_bind_int64(updMeta, 16, existingRowID)
                        try database.stepDone(handle, updMeta)
                        targetRowID = existingRowID
                    } else {
                        sqlite3_reset(insMeta)
                        database.bindDocument(doc, to: insMeta)
                        try database.stepDone(handle, insMeta)
                        targetRowID = sqlite3_last_insert_rowid(handle)
                    }

                    let titleTokens = SearchTokenizer.indexText(doc.title, maxCharacters: 4_000)
                    let bodyTokens = SearchTokenizer.indexText(doc.rawBody, maxCharacters: 80_000)
                    let auxTokens = SearchTokenizer.indexText(doc.rawAux, maxCharacters: 40_000)

                    sqlite3_reset(insFTS)
                    sqlite3_bind_int64(insFTS, 1, targetRowID)
                    database.bindText(insFTS, 2, titleTokens)
                    database.bindText(insFTS, 3, bodyTokens)
                    database.bindText(insFTS, 4, auxTokens)
                    try database.stepDone(handle, insFTS)
                }
            }
        }
    }
}
