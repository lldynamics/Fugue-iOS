import Foundation
import SQLite3

/// Repository responsible for persistent RAG chunk metadata, contentless-delete FTS5 lexical
/// indexing (`rag_volumes`, `rag_chunks`, `rag_chunks_fts`), and Float32 embedding BLOB caching.
///
/// Operates synchronously on a caller-owned `SQLiteSearchDatabase`; thread-safety is guaranteed by
/// `SearchIndexRuntime` actor serialization.
struct RAGIndexRepository {
    private let database: SQLiteSearchDatabase

    init(database: SQLiteSearchDatabase) {
        self.database = database
    }

    func isRAGVolumeUpToDate(volumeID: UUID, contentHash: String) throws -> Bool {
        let handle = try database.ensureOpen()
        let stmt = try database.prepare(handle, "SELECT content_hash FROM rag_volumes WHERE volume_id = ?;")
        defer { sqlite3_finalize(stmt) }
        database.bindText(stmt, 1, volumeID.uuidString)
        guard try database.stepRow(handle, stmt) else { return false }
        return database.columnString(stmt, 0) == contentHash
    }

    func hasRAGVolume(_ volumeID: UUID) throws -> Bool {
        let handle = try database.ensureOpen()
        let stmt = try database.prepare(handle, "SELECT 1 FROM rag_volumes WHERE volume_id = ?;")
        defer { sqlite3_finalize(stmt) }
        database.bindText(stmt, 1, volumeID.uuidString)
        return try database.stepRow(handle, stmt)
    }

    func storeRAGVolume(
        volumeID: UUID,
        title: String,
        contentHash: String,
        chunks: [RAGStoredChunk]
    ) throws {
        let handle = try database.ensureOpen()
        let volStr = volumeID.uuidString

        try database.withTransaction(handle) {
            try deleteRAGChunks(handle: handle, volumeIDString: volStr)

            let insChunk = try database.prepare(handle, """
            INSERT INTO rag_chunks(
                chunk_id, volume_id, document_title, section_index, section_title,
                utf16_offset, utf16_length, text_hash
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """)
            defer { sqlite3_finalize(insChunk) }

            let insFTS = try database.prepare(handle, """
            INSERT INTO rag_chunks_fts(rowid, title_tokens, body_tokens)
            VALUES (?, ?, ?);
            """)
            defer { sqlite3_finalize(insFTS) }

            var previousTitle: (document: String, section: String)?
            for chunk in chunks {
                sqlite3_reset(insChunk)
                database.bindText(insChunk, 1, chunk.chunkID)
                database.bindText(insChunk, 2, volStr)
                database.bindText(insChunk, 3, chunk.documentTitle)
                sqlite3_bind_int(insChunk, 4, Int32(clamping: chunk.sectionIndex))
                database.bindText(insChunk, 5, chunk.sectionTitle)
                sqlite3_bind_int(insChunk, 6, Int32(clamping: chunk.utf16Offset))
                sqlite3_bind_int(insChunk, 7, Int32(clamping: chunk.utf16Length))
                database.bindText(insChunk, 8, SQLiteSearchDatabase.textHashHex(chunk.rawText))
                try database.stepDone(handle, insChunk)

                let rowid = sqlite3_last_insert_rowid(handle)
                sqlite3_reset(insFTS)
                sqlite3_bind_int64(insFTS, 1, rowid)
                // sqlite3_reset retains bindings. Adjacent chunks normally share both titles.
                if previousTitle?.document.utf8.elementsEqual(chunk.documentTitle.utf8) != true ||
                    previousTitle?.section.utf8.elementsEqual(chunk.sectionTitle.utf8) != true {
                    let titleTokens = SearchTokenizer.indexText("\(chunk.documentTitle) \(chunk.sectionTitle)", maxCharacters: 2_000)
                    database.bindText(insFTS, 2, titleTokens)
                    previousTitle = (chunk.documentTitle, chunk.sectionTitle)
                }
                database.bindText(insFTS, 3, SearchTokenizer.indexText(chunk.rawText, maxCharacters: 8_000))
                try database.stepDone(handle, insFTS)
            }

            let upsertVol = try database.prepare(handle, """
            INSERT OR REPLACE INTO rag_volumes(
                volume_id, title, content_hash, chunk_count, embedding_model, embedded_count, updated_at
            ) VALUES (?, ?, ?, ?, '', 0, ?);
            """)
            defer { sqlite3_finalize(upsertVol) }
            database.bindText(upsertVol, 1, volStr)
            database.bindText(upsertVol, 2, title)
            database.bindText(upsertVol, 3, contentHash)
            sqlite3_bind_int(upsertVol, 4, Int32(clamping: chunks.count))
            sqlite3_bind_double(upsertVol, 5, Date().timeIntervalSince1970)
            try database.stepDone(handle, upsertVol)
        }
    }

    func removeRAGVolume(_ volumeID: UUID) throws {
        let handle = try database.ensureOpen()
        let volStr = volumeID.uuidString
        try database.withTransaction(handle) {
            try deleteRAGChunks(handle: handle, volumeIDString: volStr)
            let stmt = try database.prepare(handle, "DELETE FROM rag_volumes WHERE volume_id = ?;")
            defer { sqlite3_finalize(stmt) }
            database.bindText(stmt, 1, volStr)
            try database.stepDone(handle, stmt)
        }
    }

    func searchRAGLexical(
        volumeIDs: [UUID],
        query: String,
        chapterLimits: [UUID: Int] = [:],
        useOR: Bool = false,
        limit: Int = 60
    ) throws -> [RAGLexicalCandidate] {
        guard !volumeIDs.isEmpty else { return [] }
        let parsed = SearchTokenizer.parseQuery(query, useOR: useOR)
        guard !parsed.isEmpty else { return [] }
        let handle = try database.ensureOpen()

        let effectiveLimit = max(1, limit)
        let batchSize = 400
        var candidates: [RAGLexicalCandidate] = []
        var offset = 0
        while offset < volumeIDs.count {
            let batch = Array(volumeIDs[offset..<min(offset + batchSize, volumeIDs.count)])
            offset += batchSize
            let volumeClauses = batch.map { vid -> String in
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
            let stmt = try database.prepare(handle, sql)
            defer { sqlite3_finalize(stmt) }

            var idx: Int32 = 1
            database.bindText(stmt, idx, parsed.ftsMatchExpression)
            idx += 1
            for vid in batch {
                database.bindText(stmt, idx, vid.uuidString)
                idx += 1
                if let cap = chapterLimits[vid] {
                    sqlite3_bind_int(stmt, idx, Int32(clamping: cap))
                    idx += 1
                }
            }
            sqlite3_bind_int(stmt, idx, Int32(clamping: effectiveLimit))

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    guard let vid = UUID(uuidString: database.columnString(stmt, 1)) else { continue }
                    let secIdx = Int(sqlite3_column_int(stmt, 3))
                    if let cap = chapterLimits[vid], secIdx > cap { continue }
                    candidates.append(RAGLexicalCandidate(
                        chunkID: database.columnString(stmt, 0),
                        volumeID: vid,
                        documentTitle: database.columnString(stmt, 2),
                        sectionIndex: secIdx,
                        sectionTitle: database.columnString(stmt, 4),
                        utf16Offset: Int(sqlite3_column_int(stmt, 5)),
                        utf16Length: Int(sqlite3_column_int(stmt, 6)),
                        textHash: database.columnString(stmt, 7),
                        bm25Rank: sqlite3_column_double(stmt, 8)
                    ))
                } else {
                    try database.checkStepTerminal(handle, rc)
                    break
                }
            }
        }
        if volumeIDs.count > batchSize {
            candidates.sort { $0.bm25Rank < $1.bm25Rank }
        }
        return candidates.count > effectiveLimit ? Array(candidates.prefix(effectiveLimit)) : candidates
    }

    func passageVectors(ids: [String], model: String) throws -> [String: RAGStoredVector] {
        guard !ids.isEmpty else { return [:] }
        let handle = try database.ensureOpen()
        var values: [String: RAGStoredVector] = [:]
        values.reserveCapacity(ids.count)
        for start in stride(from: 0, to: ids.count, by: 500) {
            let slice = Array(ids[start..<min(start + 500, ids.count)])
            let placeholders = slice.map { _ in "?" }.joined(separator: ",")
            let stmt = try database.prepare(
                handle,
                "SELECT chunk_id, text_hash, embedding_blob FROM rag_chunks WHERE embedding_model = ? AND chunk_id IN (\(placeholders));"
            )
            defer { sqlite3_finalize(stmt) }
            database.bindText(stmt, 1, model)
            for (i, key) in slice.enumerated() {
                database.bindText(stmt, Int32(i + 2), key)
            }

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    let size = Int(sqlite3_column_bytes(stmt, 2))
                    guard size > 0, size <= 65536, size.isMultiple(of: 4),
                          let bytes = sqlite3_column_blob(stmt, 2) else { continue }
                    let count = size / 4
                    let floats = Array<Float>(unsafeUninitializedCapacity: count) { buffer, initializedCount in
                        UnsafeMutableRawBufferPointer(buffer).copyMemory(
                            from: UnsafeRawBufferPointer(start: bytes, count: size)
                        )
                        initializedCount = count
                    }
                    values[database.columnString(stmt, 0)] = RAGStoredVector(
                        textHash: database.columnString(stmt, 1),
                        values: floats
                    )
                } else {
                    try database.checkStepTerminal(handle, rc)
                    break
                }
            }
        }
        return values
    }

    func storePassageVectors(_ vectors: [String: RAGStoredVector], model: String) throws {
        guard !vectors.isEmpty else { return }
        let handle = try database.ensureOpen()
        try database.withTransaction(handle) {
            let stmt = try database.prepare(
                handle,
                "UPDATE rag_chunks SET embedding_model = ?, embedding_blob = ? WHERE chunk_id = ? AND text_hash = ?;"
            )
            defer { sqlite3_finalize(stmt) }
            for (id, row) in vectors {
                sqlite3_reset(stmt)
                database.bindText(stmt, 1, model)
                _ = row.values.withUnsafeBytes {
                    sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32($0.count), SQLiteSearchDatabase.transientDestructor)
                }
                database.bindText(stmt, 3, id)
                database.bindText(stmt, 4, row.textHash)
                try database.stepDone(handle, stmt)
            }
        }
    }

    func fetchRAGChunkMetadata(
        volumeIDs: [UUID],
        chapterLimits: [UUID: Int] = [:]
    ) throws -> [RAGLexicalCandidate] {
        guard !volumeIDs.isEmpty else { return [] }
        let handle = try database.ensureOpen()
        let batchSize = 400
        var result: [RAGLexicalCandidate] = []
        var offset = 0
        while offset < volumeIDs.count {
            let batch = Array(volumeIDs[offset..<min(offset + batchSize, volumeIDs.count)])
            offset += batchSize
            let placeholders = batch.map { _ in "?" }.joined(separator: ",")
            let sql = """
            SELECT
                chunk_id, volume_id, document_title, section_index, section_title,
                utf16_offset, utf16_length, text_hash
            FROM rag_chunks
            WHERE volume_id IN (\(placeholders))
            ORDER BY volume_id, section_index, utf16_offset;
            """
            let stmt = try database.prepare(handle, sql)
            defer { sqlite3_finalize(stmt) }

            var idx: Int32 = 1
            for vid in batch {
                database.bindText(stmt, idx, vid.uuidString)
                idx += 1
            }

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    guard let vid = UUID(uuidString: database.columnString(stmt, 1)) else { continue }
                    let secIdx = Int(sqlite3_column_int(stmt, 3))
                    if let cap = chapterLimits[vid], secIdx > cap { continue }
                    result.append(RAGLexicalCandidate(
                        chunkID: database.columnString(stmt, 0),
                        volumeID: vid,
                        documentTitle: database.columnString(stmt, 2),
                        sectionIndex: secIdx,
                        sectionTitle: database.columnString(stmt, 4),
                        utf16Offset: Int(sqlite3_column_int(stmt, 5)),
                        utf16Length: Int(sqlite3_column_int(stmt, 6)),
                        textHash: database.columnString(stmt, 7),
                        bm25Rank: 0
                    ))
                } else {
                    try database.checkStepTerminal(handle, rc)
                    break
                }
            }
        }
        if volumeIDs.count > batchSize {
            result.sort {
                if $0.volumeID.uuidString != $1.volumeID.uuidString { return $0.volumeID.uuidString < $1.volumeID.uuidString }
                if $0.sectionIndex != $1.sectionIndex { return $0.sectionIndex < $1.sectionIndex }
                return $0.utf16Offset < $1.utf16Offset
            }
        }
        return result
    }

    // MARK: - Internal Helpers

    private func deleteRAGChunks(handle: OpaquePointer, volumeIDString: String) throws {
        let findStmt = try database.prepare(handle, "SELECT rowid FROM rag_chunks WHERE volume_id = ?;")
        defer { sqlite3_finalize(findStmt) }
        database.bindText(findStmt, 1, volumeIDString)
        var rowIDs: [Int64] = []
        while try database.stepRow(handle, findStmt) {
            rowIDs.append(sqlite3_column_int64(findStmt, 0))
        }
        guard !rowIDs.isEmpty else { return }

        let delFTS = try database.prepare(handle, "DELETE FROM rag_chunks_fts WHERE rowid = ?;")
        defer { sqlite3_finalize(delFTS) }
        for rid in rowIDs {
            sqlite3_reset(delFTS)
            sqlite3_bind_int64(delFTS, 1, rid)
            try database.stepDone(handle, delFTS)
        }

        let delChunks = try database.prepare(handle, "DELETE FROM rag_chunks WHERE volume_id = ?;")
        defer { sqlite3_finalize(delChunks) }
        database.bindText(delChunks, 1, volumeIDString)
        try database.stepDone(handle, delChunks)
    }
}
