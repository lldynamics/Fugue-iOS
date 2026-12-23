import Foundation
import FugueCore
import SQLite3
import Testing
@testable import FuguePersistence

struct GlobalSearchRebuildTests {
    @Test func concurrentCleanupPreservesActiveScratchFiles() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<8 {
                        let scratch = try SearchRebuildScratchFile()
                        let lease = scratch.url.deletingPathExtension().appendingPathExtension("lock")
                        SearchRebuildScratchFile.removeAbandonedFiles()
                        withExtendedLifetime(scratch) {
                            #expect(FileManager.default.fileExists(atPath: lease.path))
                            #expect(FileManager.default.fileExists(atPath: scratch.url.path))
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    private func message(_ text: String, in chat: UUID, id: UUID = UUID()) -> FTSIndexedDocument {
        FTSIndexedDocument(docKey: "msg:\(id.uuidString)", entityType: .message, parentID: chat.uuidString, itemID: id.uuidString,
                           title: "", subtitle: "", rawBody: text, rawAux: "", folderTag: nil, isBookmarked: false,
                           isOtherBranch: false, role: nil, speaker: nil, chapterIndex: nil, utf16Offset: nil,
                           createdAt: .distantPast, updatedAt: .distantPast, fingerprint: text)
    }

    @Test func publishesWholeGenerationAndPreservesInterleavedWrites() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("search.sqlite")
        let index = SearchIndexRuntime(databaseURL: url)
        let otherReader = SearchIndexRuntime(databaseURL: url)
        let chat = UUID(), removedChat = UUID(), retained = UUID(), deleted = UUID()
        let removed = message("unpublished", in: removedChat)
        let edited = message("concurrent", in: chat, id: retained)
        let sibling = message("sibling", in: chat)
        try await index.updateConversationDocuments([message("previous", in: chat, id: retained), message("orphan", in: chat)], removingMessageIDs: [])
        try await index.rebuildGlobalIndex(conversations: true, books: false, readyKey: "ready") { generation in
            try await index.stageDocuments([message("staged", in: chat, id: retained), sibling], in: generation)
            #expect(try await index.search(query: "previous", entityTypes: [.message]).count == 1)
            #expect(try await otherReader.search(query: "sibling", entityTypes: [.message]).isEmpty)
            try await index.updateConversationDocuments([edited], removingMessageIDs: [deleted])
            try await index.removeIndexedConversation(removedChat)
            // These stale source rows arrive after their removal. Neither existed in the old index.
            try await index.stageDocuments([removed, message("unpublished", in: chat, id: deleted)], in: generation)
        }
        #expect(await otherReader.stateValue(forKey: "ready") == "1")
        #expect(try await otherReader.search(query: "orphan", entityTypes: [.message]).isEmpty)
        #expect(try await otherReader.search(query: "staged", entityTypes: [.message]).isEmpty)
        #expect(try await otherReader.search(query: "unpublished", entityTypes: [.message]).isEmpty)
        #expect(try await otherReader.search(query: "concurrent", entityTypes: [.message]).map(\.docKey) == [edited.docKey])
        #expect(try await otherReader.search(query: "sibling", entityTypes: [.message]).map(\.docKey) == [sibling.docKey])
        #expect(await otherReader.stats().messageCount == 2)
    }

    @Test func searchStillReadsPublishedSnapshotWhileWriterWaitsForCommitLock() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("search.sqlite")
        let index = SearchIndexRuntime(databaseURL: url)
        let chat = UUID()
        let old = message("legacy", in: chat), replacement = message("replacement", in: chat)
        try await index.updateConversationDocuments([old], removingMessageIDs: [])
        let blocker = SQLiteSearchDatabase(databaseURL: url)
        let lock = try blocker.ensureOpen()
        try blocker.exec(lock, "BEGIN IMMEDIATE;")
        var locked = true
        defer { if locked { try? blocker.exec(lock, "ROLLBACK;") } }
        let (staged, signal) = AsyncStream<Void>.makeStream()
        let writer = Task {
            defer { signal.finish() }
            try await index.rebuildGlobalIndex(conversations: true, books: false) { generation in
                try await index.stageDocuments([replacement], in: generation)
                signal.yield()
            }
        }
        for await _ in staged { break }
        // The writer signals only after staging. The external transaction prevents publication.
        try #require(index.hasPublishedSnapshotDuringRebuild)
        let result = try await index.historyHits(query: "legacy", folderTag: nil, bookmarkedChatsOnly: false,
                                                 includeReasoning: true, conversations: true, books: true)
        #expect(result.messages.map(\.docKey) == [old.docKey])
        #expect(index.hasPublishedSnapshotDuringRebuild)
        try blocker.exec(lock, "ROLLBACK;")
        locked = false
        try await writer.value
        #expect(try await index.search(query: "replacement", entityTypes: [.message]).count == 1)
    }

    @Test func forcedRebuildKeepsVerifiedMissingChapterAndRepairsItWhenRestored() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CASBlobStore(rootDirectory: dir.appendingPathComponent("cas"))
        let text = "amaranth chapter"
        let bytes = Data(text.utf8)
        let digest = CASBlobStore.sha256Hex(of: bytes)
        let missing = BookChapterMeta(index: 0, title: "Chapter", byteSize: bytes.count, utf16Length: text.utf16.count,
                                      blobDigest: digest, previewSnippet: "")
        let id = UUID(), imported = Date()
        let index = SearchIndexRuntime(databaseURL: dir.appendingPathComponent("index"))
        try await index.indexBookVolume(volumeID: id, title: "Book", importedAt: imported, chapters: [BookChapter(title: "Chapter", text: text)])
        try await index.rebuildGlobalIndex(conversations: false, books: true, force: true) { generation in
            let unavailable = try await index.stageBookChapters(volumeID: id, title: "Book", importedAt: imported,
                                                                chapters: [missing][...], store: store, in: generation)
            try await index.finishStagedBook(id, missing: unavailable, in: generation)
        }
        #expect(try await index.search(query: "amaranth", entityTypes: [.bookChunk]).count == 1)
        try store.restoreData(bytes, digest: digest)
        #expect(try await index.booksWithAvailableMissingChapters(in: store) == [id])
        try await index.indexBookVolume(volumeID: id, title: "Book", importedAt: imported, manifest: [missing], store: store)
        #expect(try await index.booksWithAvailableMissingChapters(in: store).isEmpty)
    }

    @Test func futureOrExclusivelyLockedDatabaseSurvivesFailedOpen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("index")
        let original = SQLiteSearchDatabase(databaseURL: url)
        let handle = try original.ensureOpen()
        try original.setStateValue("keep", forKey: "evidence")
        try original.exec(handle, "PRAGMA user_version=99;")
        #expect(throws: FTSDatabaseError.self) { try SQLiteSearchDatabase(databaseURL: url).ensureOpen() }
        try original.exec(handle, "PRAGMA user_version=3; PRAGMA journal_mode=DELETE; BEGIN EXCLUSIVE;")
        #expect(throws: FTSDatabaseError.self) { try SQLiteSearchDatabase(databaseURL: url).ensureOpen() }
        try original.exec(handle, "ROLLBACK;")
        #expect(SQLiteSearchDatabase(databaseURL: url).stateValue(forKey: "evidence") == "keep")
    }

    @Test func corruptionReportedByAttachedScratchLeavesHealthyDatabaseInPlace() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("index")
        let db = SQLiteSearchDatabase(databaseURL: url)
        try db.setStateValue("keep", forKey: "evidence")
        let scratch = try GlobalSearchRebuild(database: db, conversations: true, books: true, force: true)
        try withExtendedLifetime(scratch) {
            defer { GlobalSearchRebuild.discard(in: db) }
            let handle = try db.ensureOpen()
            #expect(throws: FTSDatabaseError.self) { try db.checkStepTerminal(handle, SQLITE_CORRUPT) }
        }
        #expect(SQLiteSearchDatabase(databaseURL: url).stateValue(forKey: "evidence") == "keep")
    }

    @Test func cancellationAndFailedPublicationLeaveRestartableIndex() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("search.sqlite")
        let index = SearchIndexRuntime(databaseURL: url)
        let chat = UUID()
        try await index.updateConversationDocuments([message("survivor", in: chat)], removingMessageIDs: [])
        try await index.setStateValue("previous", forKey: "ready")
        let update = message("replacement", in: chat)
        let cancelled = Task {
            try await index.rebuildGlobalIndex(conversations: true, books: false, readyKey: "ready") { generation in
                try await index.stageDocuments([update], in: generation)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }

        let trigger = SQLiteSearchDatabase(databaseURL: url)
        let handle = try trigger.ensureOpen()
        try trigger.exec(handle, "CREATE TRIGGER fail_publication BEFORE INSERT ON search_meta BEGIN SELECT RAISE(ABORT, 'fixture'); END;")
        await #expect(throws: FTSDatabaseError.self) {
            try await index.rebuildGlobalIndex(conversations: true, books: false, readyKey: "ready") { generation in
                try await index.stageDocuments([update], in: generation)
            }
        }
        let reopened = SearchIndexRuntime(databaseURL: url)
        #expect(try await reopened.search(query: "survivor", entityTypes: [.message]).count == 1)
        #expect(try await reopened.search(query: "replacement", entityTypes: [.message]).isEmpty)
        #expect(await reopened.stateValue(forKey: "ready") == "previous")
        try trigger.exec(handle, "DROP TRIGGER fail_publication;")
        try await reopened.rebuildGlobalIndex(conversations: true, books: false, readyKey: "ready") { generation in
            try await reopened.stageDocuments([update], in: generation)
        }
        #expect(try await index.search(query: "replacement", entityTypes: [.message]).count == 1)
        #expect(await index.stateValue(forKey: "ready") == "1")
    }
}
