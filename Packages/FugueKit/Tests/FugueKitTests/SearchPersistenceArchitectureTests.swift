import Foundation
import FugueCore
import SQLite3
import Testing
@testable import FuguePersistence

@Suite("Search & RAG Persistence Layered Architecture")
struct SearchPersistenceArchitectureTests {
    @Test("SQLiteSearchDatabase initializes Schema v3, manages index_state, and self-heals corruption")
    func sqliteDatabaseLifecycleAndRecovery() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-search-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("fugue-search-fts5.sqlite")
        try Data("not-a-valid-sqlite-header-bytes".utf8).write(to: dbURL)

        let database = SQLiteSearchDatabase(databaseURL: dbURL)
        let metaColumns = try database.columnNames(forTable: "search_meta")
        #expect(metaColumns.contains("doc_key"))
        #expect(!metaColumns.contains("raw_body"))
        #expect(!metaColumns.contains("raw_aux"))
        #expect(try database.columnNames(forTable: "disallowed_table").isEmpty)

        try database.setStateValue("ready", forKey: "bootstrapped_v4")
        #expect(database.stateValue(forKey: "bootstrapped_v4") == "ready")
    }

    @Test("SQLiteSearchDatabase sets backup exclusion on volumes that support it")
    func sqliteBackupExclusionOnSupportedVolume() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-search-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var probeURL = dir.appendingPathComponent("attribute-probe")
        try Data().write(to: probeURL)
        var requested = URLResourceValues()
        requested.isExcludedFromBackup = true
        do {
            try probeURL.setResourceValues(requested)
        } catch {
            // Some sandboxes and volumes reject this extended attribute. Probe a
            // separate file so an implementation regression cannot skip itself.
            let error = error as NSError
            let underlying = (error.userInfo[NSUnderlyingErrorKey] as? NSError) ?? error
            let deniedPOSIX: Set<Int> = [
                Int(POSIXErrorCode.EPERM.rawValue), Int(POSIXErrorCode.EACCES.rawValue),
                Int(POSIXErrorCode.ENOTSUP.rawValue), Int(POSIXErrorCode.EROFS.rawValue)
            ]
            if (underlying.domain == NSPOSIXErrorDomain && deniedPOSIX.contains(underlying.code))
                || (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileWriteNoPermission.rawValue) {
                return
            }
            throw error
        }
        let probeReadback = try URL(fileURLWithPath: probeURL.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        guard probeReadback.isExcludedFromBackup == true else { return }

        let dbURL = dir.appendingPathComponent("index.sqlite")
        let database = SQLiteSearchDatabase(databaseURL: dbURL)
        _ = try database.ensureOpen()
        #expect(try dbURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test("An interrupted index lookup reports an error and can be retried")
    func interruptedLookup() throws {
        let database = SQLiteSearchDatabase(databaseURL: nil)
        let repo = RAGIndexRepository(database: database)
        let volume = UUID()
        try repo.storeRAGVolume(volumeID: volume, title: "Book", contentHash: "h", chunks: [])
        let handle = try database.ensureOpen()
        sqlite3_progress_handler(handle, 1, { _ in 1 }, nil)
        #expect(throws: FTSDatabaseError.self) { try repo.hasRAGVolume(volume) }
        sqlite3_progress_handler(handle, 0, nil, nil)
        #expect(try repo.hasRAGVolume(volume))
    }

    @Test("GlobalFTSRepository handles tag/bookmark/aux filters and CAS missing-chapter repair tracking")
    func globalFTSRepositoryFilteringAndMissingChapters() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-fts-repo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = CASBlobStore(rootDirectory: dir.appendingPathComponent("cas"))
        let database = SQLiteSearchDatabase(databaseURL: nil)
        let repo = GlobalFTSRepository(database: database)

        let convA = UUID()
        let convB = UUID()
        let msgA = UUID()
        let msgB = UUID()
        let now = Date()

        try repo.syncSingleConversation(conversationID: convA, documents: [
            FTSIndexedDocument(
                docKey: "chat:\(convA.uuidString)",
                entityType: .conversation,
                parentID: convA.uuidString,
                itemID: convA.uuidString,
                title: "分布式共识",
                subtitle: "工程",
                rawBody: "分布式共识",
                rawAux: "工程",
                folderTag: "工程",
                isBookmarked: false,
                isOtherBranch: false,
                role: nil,
                speaker: nil,
                chapterIndex: nil,
                utf16Offset: nil,
                createdAt: now,
                updatedAt: now,
                fingerprint: "linear:fpA"
            ),
            FTSIndexedDocument(
                docKey: "msg:\(msgA.uuidString)",
                entityType: .message,
                parentID: convA.uuidString,
                itemID: msgA.uuidString,
                title: "",
                subtitle: "Assistant",
                rawBody: "Raft 日志复制保证一致性",
                rawAux: "秘密推理线索",
                folderTag: "工程",
                isBookmarked: true,
                isOtherBranch: false,
                role: "assistant",
                speaker: "Assistant",
                chapterIndex: nil,
                utf16Offset: nil,
                createdAt: now,
                updatedAt: now,
                fingerprint: "-:msgA"
            )
        ])

        try repo.syncSingleConversation(conversationID: convB, documents: [
            FTSIndexedDocument(
                docKey: "msg:\(msgB.uuidString)",
                entityType: .message,
                parentID: convB.uuidString,
                itemID: msgB.uuidString,
                title: "",
                subtitle: "Assistant",
                rawBody: "Raft 选举超时讨论",
                rawAux: "",
                folderTag: "随笔",
                isBookmarked: false,
                isOtherBranch: false,
                role: "assistant",
                speaker: "Assistant",
                chapterIndex: nil,
                utf16Offset: nil,
                createdAt: now,
                updatedAt: now,
                fingerprint: "-:msgB"
            )
        ])

        #expect(try repo.indexedConversationUsesTree(convA) == false)

        let auxIncluded = try repo.search(query: "秘密推理", entityTypes: [.message], includeAux: true)
        #expect(auxIncluded.map(\.itemID) == [msgA.uuidString])
        let auxExcluded = try repo.search(query: "秘密推理", entityTypes: [.message], includeAux: false)
        #expect(auxExcluded.isEmpty)

        let tagged = try repo.search(query: "Raft", entityTypes: [.message], folderTag: "工程")
        #expect(tagged.map(\.itemID) == [msgA.uuidString])

        let bookmarkedOnly = try repo.search(query: "Raft", entityTypes: [.message], bookmarkedChatsOnly: true)
        #expect(bookmarkedOnly.map(\.itemID) == [msgA.uuidString])

        // Missing CAS chapter tracking and repair detection
        let bookID = UUID()
        let presentMeta = try BookChapterCASHelper.shardChapters([BookChapter(title: "一", text: "稳定章节内容")], into: store)
        let missingText = "恢复后的深空信标记录"
        let missingBytes = Data(missingText.utf8)
        let missingMeta = BookChapterMeta(
            index: 1,
            title: "二",
            byteSize: missingBytes.count,
            utf16Length: missingText.utf16.count,
            blobDigest: CASBlobStore.sha256Hex(of: missingBytes),
            previewSnippet: ""
        )
        try repo.indexBookVolume(volumeID: bookID, title: "航海日志", importedAt: now, manifest: presentMeta + [missingMeta], store: store)
        #expect(try repo.booksWithAvailableMissingChapters(in: store).isEmpty)

        try store.restoreData(missingBytes, digest: missingMeta.blobDigest)
        #expect(try repo.booksWithAvailableMissingChapters(in: store) == [bookID])

        try repo.indexBookVolume(volumeID: bookID, title: "航海日志", importedAt: now, manifest: presentMeta + [missingMeta], store: store)
        #expect(try repo.booksWithAvailableMissingChapters(in: store).isEmpty)
        let bookHits = try repo.search(query: "深空信标", entityTypes: [.bookChunk])
        #expect(bookHits.first?.chapterIndex == 1)
    }

    @Test("Each chunk retains its own searchable document and section title")
    func chunkTitleSearchAcrossRuns() throws {
        let repo = RAGIndexRepository(database: SQLiteSearchDatabase(databaseURL: nil))
        let volume = UUID()
        let titles = [("Atlas", "North"), ("Atlas", "North"), ("Atlas", "South"),
                      ("Manual", "South"), ("Atlas", "North")]
        let chunks = titles.enumerated().map { index, title in
            RAGStoredChunk(chunkID: "c\(index)", volumeID: volume, documentTitle: title.0,
                           sectionIndex: 0, sectionTitle: title.1, utf16Offset: index, rawText: "sample")
        }
        try repo.storeRAGVolume(volumeID: volume, title: "fixture", contentHash: "h", chunks: chunks)
        func matches(_ query: String) throws -> Set<String> {
            Set(try repo.searchRAGLexical(volumeIDs: [volume], query: query).map(\.chunkID))
        }
        #expect(try matches("Atlas North") == ["c0", "c1", "c4"])
        #expect(try matches("Atlas South") == ["c2"])
        #expect(try matches("Manual South") == ["c3"])
    }

    @Test("RAGIndexRepository persists chunks, enforces spoiler chapter limits, and guards Float32 vectors by textHash")
    func ragIndexRepositoryLexicalAndVectors() throws {
        let database = SQLiteSearchDatabase(databaseURL: nil)
        let repo = RAGIndexRepository(database: database)
        let volID = UUID()

        let chunks = [
            RAGStoredChunk(chunkID: "\(volID):0:0", volumeID: volID, documentTitle: "手册", sectionIndex: 0, sectionTitle: "序章", utf16Offset: 0, rawText: "量子航标用于基础定位校准。"),
            RAGStoredChunk(chunkID: "\(volID):1:0", volumeID: volID, documentTitle: "手册", sectionIndex: 1, sectionTitle: "终章", utf16Offset: 0, rawText: "量子航标的最终隐藏坐标在北极。")
        ]
        try repo.storeRAGVolume(volumeID: volID, title: "手册", contentHash: "hash-v1", chunks: chunks)
        #expect(try repo.hasRAGVolume(volID))
        #expect(try repo.isRAGVolumeUpToDate(volumeID: volID, contentHash: "hash-v1"))
        #expect(try !repo.isRAGVolumeUpToDate(volumeID: volID, contentHash: "hash-v2"))

        let spoilerScoped = try repo.searchRAGLexical(volumeIDs: [volID], query: "量子航标", chapterLimits: [volID: 0])
        #expect(spoilerScoped.map(\.sectionIndex) == [0])

        let validHash = SQLiteSearchDatabase.textHashHex(chunks[0].rawText)
        let vec: [Float] = [0.25, -0.5, 0.75, 1.0]
        try repo.storePassageVectors([
            chunks[0].chunkID: RAGStoredVector(textHash: validHash, values: vec),
            chunks[1].chunkID: RAGStoredVector(textHash: "mismatched-hash", values: [9.0, 9.0, 9.0, 9.0])
        ], model: "byok.test")

        let loaded = try repo.passageVectors(ids: [chunks[0].chunkID, chunks[1].chunkID], model: "byok.test")
        #expect(loaded[chunks[0].chunkID] == RAGStoredVector(textHash: validHash, values: vec))
        #expect(loaded[chunks[1].chunkID] == nil)

        try repo.removeRAGVolume(volID)
        #expect(try !repo.hasRAGVolume(volID))
        #expect(try repo.fetchRAGChunkMetadata(volumeIDs: [volID]).isEmpty)
    }

    @Test("SearchIndexRuntime isolates global FTS reset from RAG storage while removeIndexedBook clears both")
    func searchIndexRuntimeCoordinatedResetAndRemoval() async throws {
        let runtime = SearchIndexRuntime(databaseURL: nil)
        let volID = UUID()
        let now = Date()

        try await runtime.indexBookVolume(
            volumeID: volID,
            title: "双层索引书",
            importedAt: now,
            chapters: [BookChapter(title: "第一章", text: "双层索引一致性测试")]
        )
        try await runtime.storeRAGVolume(
            volumeID: volID,
            title: "双层索引书",
            contentHash: "h1",
            chunks: [RAGStoredChunk(chunkID: "\(volID):0:0", volumeID: volID, documentTitle: "双层索引书", sectionIndex: 0, sectionTitle: "第一章", utf16Offset: 0, rawText: "双层索引一致性测试")]
        )

        // Global reset clears FTS tables without touching RAG tables.
        try await runtime.resetGlobalSearchTables()
        let afterGlobalReset = await runtime.stats()
        #expect(afterGlobalReset.bookChunkCount == 0)
        #expect(afterGlobalReset.ragVolumeCount == 1)

        // Re-index global book and verify removeIndexedBook cleans both global FTS and RAG.
        try await runtime.indexBookVolume(
            volumeID: volID,
            title: "双层索引书",
            importedAt: now,
            chapters: [BookChapter(title: "第一章", text: "双层索引一致性测试")]
        )
        try await runtime.removeIndexedBook(volID)
        let afterRemoval = await runtime.stats()
        #expect(afterRemoval.bookChunkCount == 0)
        #expect(afterRemoval.ragVolumeCount == 0)
        #expect(afterRemoval.ragChunkCount == 0)
    }

    @Test("Deletions queued before attaching a search handler survive an early flush")
    func retainsPendingRemovals() async {
        let coalescer = SearchIndexerCoalescer()
        let chat = UUID(), book = UUID()
        await coalescer.markConversationRemoved(chat)
        await coalescer.markBookRemoved(book)
        await coalescer.flushNow()
        let recorder = BatchRecorder()
        await coalescer.setHandler { await recorder.record($0) }
        await coalescer.flushNow()
        let batches = await recorder.batches
        #expect(batches.count == 1)
        #expect(batches.first?.removedConversations == [chat])
        #expect(batches.first?.removedBooks == [book])
    }

    @Test("Text limits count graphemes and snippets preserve localized UTF-16 positions")
    func queryAndIndexBoundaries() throws {
        let text = "👩🏽‍💻中e\u{301}文"
        for limit in [Int.min, -1, 0, 1, 2, 3, 4, Int.max] {
            let expected = String(text.prefix(max(0, limit)))
            #expect(SearchTokenizer.indexText(text, maxCharacters: limit) == SearchTokenizer.indexText(expected))
        }
        let source = "起点🇨🇳 " + String(repeating: "甲", count: 40) + "Café 与 分区" + String(repeating: "乙", count: 120)
        let query = SearchExcerpt.Query(" 分区 cafe CAFE ")
        let hit = try #require(SearchExcerpt(in: source, query: query))
        #expect(hit.match == "Café")
        #expect(hit.highlightTerms == ["分区", "cafe"])
        let span = try #require(hit.sourceRange)
        #expect((source as NSString).substring(with: span) == String(hit.fullSnippet.dropFirst().dropLast()))
        #expect(SearchExcerpt(in: source, query: SearchExcerpt.Query("  ")) == nil)
        #expect(SearchExcerpt(in: source, query: SearchExcerpt.Query("cafe missing")) == nil)
    }

    @Test("SearchTokenizer, SearchExcerpt, and SearchIndexerCoalescer enforce query and batch invariants")
    func tokenizerExcerptAndCoalescer() async throws {
        let parsed = SearchTokenizer.parseQuery("量子 纠缠 Swift6")
        #expect(parsed.highlightTerms == ["量子", "纠缠", "Swift6"])
        #expect(parsed.ftsMatchExpression.contains("\"量子\""))
        #expect(parsed.ftsMatchExpression.contains("\"swift6\"*"))

        let text = "前置说明文字。在分布式系统里，一致性协议需要处理网络分区与超时恢复。"
        let excerpt = SearchExcerpt(in: text, query: "一致性 网络分区")
        #expect(excerpt != nil)
        #expect(excerpt?.highlightTerms == ["一致性", "网络分区"])

        let actorBox = BatchRecorder()
        let coalescer = SearchIndexerCoalescer(debounceDuration: .milliseconds(50)) { batch in
            await actorBox.record(batch)
        }
        let convA = UUID()
        let convB = UUID()
        await coalescer.markMessagesChanged([UUID()], conversationID: convA)
        await coalescer.markConversationDirty(convA) // supersedes changedMessages
        await coalescer.markConversationDirty(convB)
        await coalescer.markConversationRemoved(convB) // supersedes dirtyConversations
        await coalescer.flushNow()

        let batches = await actorBox.batches
        #expect(batches.count == 1)
        #expect(batches[0].dirtyConversations == [convA])
        #expect(batches[0].changedMessages.isEmpty)
        #expect(batches[0].removedConversations == [convB])

        // Locale-independent tokenization & >1000-ID RAG vector lookup chunking
        #expect(SearchTokenizer.indexText("Swift6 测试文本") == "swift6 测 试 文 本 测试 试文 文本")
        let memDB = SQLiteSearchDatabase(databaseURL: nil)
        let ragRepo = RAGIndexRepository(database: memDB)
        let vol = UUID()
        let manyChunks = (0..<1_050).map { idx in
            RAGStoredChunk(chunkID: "\(vol):0:\(idx)", volumeID: vol, documentTitle: "T", sectionIndex: 0, sectionTitle: "S", utf16Offset: idx, rawText: "text \(idx)")
        }
        try ragRepo.storeRAGVolume(volumeID: vol, title: "T", contentHash: "h", chunks: manyChunks)
        let vectorUpdates = Dictionary(uniqueKeysWithValues: manyChunks.map { ($0.chunkID, RAGStoredVector(textHash: SQLiteSearchDatabase.textHashHex($0.rawText), values: [1.0, 2.0])) })
        try ragRepo.storePassageVectors(vectorUpdates, model: "m")
        let fetchedVectors = try ragRepo.passageVectors(ids: manyChunks.map(\.chunkID), model: "m")
        #expect(fetchedVectors.count == 1_050)
        #expect(fetchedVectors[manyChunks[0].chunkID]?.values == [1.0, 2.0])
    }
}

private actor BatchRecorder {
    private(set) var batches: [SearchIndexerBatch] = []

    func record(_ batch: SearchIndexerBatch) {
        batches.append(batch)
    }
}
