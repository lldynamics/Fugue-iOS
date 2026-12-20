import Foundation
import FugueCore
import PDFKit
import os
import SwiftData
import UIKit
import XCTest
@testable import iOSBox
import FuguePersistence

@MainActor
final class DataLifecycleRegressionTests: XCTestCase {
    private func container() throws -> ModelContainer {
        try ModelContainer(
            for: Schema(versionedSchema: CurrentSchema.self),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    func testOCRCancellationDrainsOnlyTheOwningContainer() async throws {
        let first = try container(), second = try container()
        var entered = false
        var finished = false
        let queue = BackgroundPDFOCRQueue {
            entered = true
            try? await Task.sleep(for: .seconds(5))
            finished = true
        }
        let id = UUID()
        queue.enqueue(bookID: id, bookTitle: "Scan", pdfData: Data(), remainingPageIndices: [0],
                      totalPDFPages: 1, modelContext: first.mainContext)
        let deadline = ContinuousClock.now + .seconds(3)
        while !entered, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(entered)
        await queue.cancelAndWait(bookID: id, in: second)
        XCTAssertEqual(queue.activeJobs[id]?.status, .running)
        await queue.cancelAndWait(bookID: id, in: first)
        XCTAssertTrue(finished)
        XCTAssertNil(queue.activeJobs[id])
        queue.retry(bookID: id)
        XCTAssertNil(queue.activeJobs[id])
    }

    func testOCRFailureRetainsUncommittedPagesAndRetryFillsOriginalBook() async throws {
        let db = try container()
        let queue = BackgroundPDFOCRQueue()
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 520, height: 200)).pdfData { renderer in
            renderer.beginPage()
            renderer.beginPage()
            ("Reading practice" as NSString).draw(at: CGPoint(x: 24, y: 35), withAttributes: [.font: UIFont.systemFont(ofSize: 32)])
        }
        let id = UUID(contentOf: data)
        func waitForStop() async throws -> PDFOCRJobProgress {
            let deadline = ContinuousClock.now + .seconds(90)
            while queue.activeJobs[id]?.status == .running, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            let job = try XCTUnwrap(queue.activeJobs[id], "The OCR job disappeared before its result was observed")
            XCTAssertNotEqual(job.status, .running, "OCR was still running after 90 seconds at page \(job.completedPages) of \(job.totalPages)")
            return job
        }

        queue.enqueue(bookID: id, bookTitle: "Scan", pdfData: data, remainingPageIndices: [0, 1],
                      totalPDFPages: 2, modelContext: db.mainContext, batchSize: 1)
        let failed = try await waitForStop()
        guard case .failed(_, let remaining, let canRetry) = failed.status else { return XCTFail("Expected a failed write") }
        XCTAssertEqual(failed.completedPages, 1)
        XCTAssertEqual(remaining, [1])
        XCTAssertTrue(canRetry)

        let pending = BookChapter(title: "Page 2", text: BackgroundPDFOCRQueue.pendingPageText)
        let existingPage = BookChapter(title: "Page 1", text: UUID().uuidString)
        let book = try BookLibrary.store(PreparedBook(BookManuscript(title: "Scan", chapters: [existingPage, pending]), sourcePDFID: id),
                                         in: db.mainContext)
        let unchangedBlob = try CASBlobStore.shared.fileURL(forDigest: book.chapterManifest[0].blobDigest)
        let modificationDate = try unchangedBlob.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        queue.retry(bookID: id)
        let finished = try await waitForStop()
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(finished.completedPages, 2)
        XCTAssertEqual(finished.recognizedNewPages, 1)
        let reader = ModelContext(db)
        let stored = try XCTUnwrap(BookLibrary.find(book.id, in: reader))
        let chapters = try stored.loadChapters()
        XCTAssertEqual(chapters.map(\.title), [existingPage.title, pending.title])
        XCTAssertEqual(chapters.first, existingPage)
        let recognized = try XCTUnwrap(chapters.last?.text)
        XCTAssertTrue(recognized.localizedCaseInsensitiveContains("practice"), recognized)
        XCTAssertEqual(try unchangedBlob.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modificationDate)
        queue.dismissFinished(bookID: id)
        let result = BookImporter.ProgressiveImportResult(prepared: try PreparedBook(BookManuscript(title: "Scan", chapters: [pending])),
            pdfDataForContinuation: data, remainingPDFPageIndices: [1], totalPDFPages: 2)
        try await queue.continueImport(result, book: stored, context: db.mainContext)
        XCTAssertNil(queue.activeJobs[id])
    }

    func testBoundedBlankOCRRetainsFailedPagesAndReportsNoReadableText() async throws {
        let db = try container(), queue = BackgroundPDFOCRQueue()
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 40, height: 40)).pdfData { renderer in
            for _ in 0..<8 { renderer.beginPage() }
        }
        var attempts = 0
        let result = try BookImporter.parseProgressive(data, filename: "Blank.pdf", initialOCRPageLimit: 2) { _ in
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileReadUnknown) }
            return ""
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(result.remainingPDFPageIndices, [0, 2, 3, 4, 5, 6, 7])
        let book = try BookLibrary.store(result.prepared, in: db.mainContext)
        try await queue.continueImport(result, book: book, context: db.mainContext)
        func waitForCompletion() async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while queue.activeJobs[book.id]?.status == .running, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await waitForCompletion()
        XCTAssertEqual(queue.activeJobs[book.id]?.status, .noReadableText)
        queue.retry(bookID: book.id)
        XCTAssertEqual(queue.activeJobs[book.id]?.status, .running)
        try await waitForCompletion()
        XCTAssertEqual(queue.activeJobs[book.id]?.status, .noReadableText)
        XCTAssertEqual(try XCTUnwrap(BookLibrary.find(book.id, in: db.mainContext)).chapterTitles.count, 8)
        queue.dismissFinished(bookID: book.id)
        XCTAssertNil(queue.activeJobs[book.id])
    }

    func testReimportEnrichesInitialOCRSlotsWithoutShiftingLegacyReferences() async throws {
        let db = try container(), queue = BackgroundPDFOCRQueue()
        let pages = (1...4).map { BookChapter(title: "Page \($0)", text: "Recovered \($0)") }
        let id = UUID()
        let original = [BookChapter(title: "Page 1", text: BackgroundPDFOCRQueue.pendingPageText),
                        BookChapter(title: "Page 3", text: "Saved reference")]
        let book = try BookLibrary.store(PreparedBook(BookManuscript(title: "Scan", chapters: original), sourcePDFID: id),
                                         in: db.mainContext)
        let enriched = try PreparedBook(BookManuscript(title: "Scan", chapters: pages), sourcePDFID: id)
        let result = BookImporter.ProgressiveImportResult(prepared: enriched, pdfDataForContinuation: nil,
                                                           remainingPDFPageIndices: [], totalPDFPages: 4)
        try await queue.continueImport(result, book: book, context: db.mainContext)
        let read = ModelContext(db)
        let saved = try XCTUnwrap(BookLibrary.find(id, in: read)).loadChapters()
        XCTAssertEqual(saved, [pages[0], original[1], pages[3]])
        XCTAssertEqual(queue.activeJobs[id]?.omittedLegacyPages, [2])
    }

    func testCancellingReimportAtMergeCommitDoesNotQueueMorePages() async throws {
        let db = try container(), queue = BackgroundPDFOCRQueue()
        let data = Data("PDF reimport cancellation".utf8)
        let id = UUID(contentOf: data)
        let blank = BackgroundPDFOCRQueue.pendingPageText
        let original = [BookChapter(title: "Page 1", text: blank), BookChapter(title: "Page 2", text: blank)]
        let book = try BookLibrary.store(PreparedBook(BookManuscript(title: "Scan", chapters: original), sourcePDFID: id),
                                         in: db.mainContext)
        let updated = [BookChapter(title: "Page 1", text: "Recognized"), original[1]]
        let prepared = try PreparedBook(BookManuscript(title: "Scan", chapters: updated), sourcePDFID: id)
        let result = BookImporter.ProgressiveImportResult(prepared: prepared, pdfDataForContinuation: data,
                                                           remainingPDFPageIndices: [1], totalPDFPages: 2)
        let caller = OSAllocatedUnfairLock(initialState: Optional<Task<Void, Error>>.none)
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { @Sendable note in
            guard (note.object as? ModelContext)?.container === db else { return }
            caller.withLock { $0?.cancel() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let task = Task { try await queue.continueImport(result, book: book, context: db.mainContext) }
        caller.withLock { $0 = task }
        do {
            try await task.value
            XCTFail("Expected reimport cancellation after the merge commit")
        } catch is CancellationError {}
        XCTAssertNil(queue.activeJobs[id])
        let saved = try XCTUnwrap(BookLibrary.find(id, in: ModelContext(db))).loadChapters()
        XCTAssertEqual(saved, updated)
    }

    func testOrganizationEditsPreserveUnreadableStorage() {
        let chat = Conversation(title: "Original")
        for blob in [Data([0xff]), Data(#"{"groupMembers":[123]}"#.utf8), Data(#"{"backupState":true}"#.utf8)] {
            chat.assistanceSettingsData = blob
            chat.setPinned(!chat.isPinned)
            XCTAssertEqual(chat.assistanceSettingsData, blob)
        }
        let message = ChatMessage(role: .user, content: "Test", sortIndex: 0)
        let invalid = Data([0xff])
        message.assistanceMetadataData = invalid
        message.assistanceMetadata.isBookmarked = true
        XCTAssertEqual(message.assistanceMetadataData, invalid)
        message.attachmentsData = invalid
        message.attachments = []
        XCTAssertEqual(message.attachmentsData, invalid)
    }

    func testOCRSyncKeepsStableBookAcrossReplayAndSkipsDeletedMissingManuscript() throws {
        let source = try container()
        let peer = try container()
        let original = Data("%PDF-1.7 fixture".utf8)
        let stable = UUID(contentOf: original)
        let first = BookChapter(title: "Page 1", text: "first")
        let next = BookChapter(title: "Page 2", text: "next")
        let prepared = try PreparedBook(BookManuscript(title: "PDF", chapters: [first]), sourcePDFID: stable)
        let book = try BookLibrary.store(prepared, in: source.mainContext)
        let start = book.importedAt
        let store = SyncTombstoneStore(fileURL: nil)
        let knowledge = PresetKnowledgeStore(fileURL: nil)
        func archive(_ book: BookVolume.Snapshot) -> BackupArchive {
            BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: Date(), appVersion: "",
                          providers: [], presets: [], conversations: [], books: [book])
        }
        func sync(_ value: BackupArchive) throws {
            _ = try BackupService.apply(.full(value), to: peer.mainContext, knowledgeStore: knowledge,
                                        tombstonePolicy: .enforce(store))
        }
        let before = archive(try book.snapshot())
        try sync(before)
        let added = try PreparedBook(BookManuscript(title: "PDF", chapters: [next]))
        let change = try BackgroundPDFOCRQueue.mergeIntoStoredBook(bookID: stable, additions: added.chapterManifest, container: source)
        XCTAssertTrue(change.changed)
        let refreshed = ModelContext(source)
        let fresh = try XCTUnwrap(BookLibrary.find(stable, in: refreshed))
        XCTAssertGreaterThan(fresh.importedAt, start)
        let after = archive(try fresh.snapshot())
        try sync(after)
        try sync(before)
        try sync(after)
        let check = ModelContext(peer)
        XCTAssertEqual(try check.fetchCount(FetchDescriptor<BookVolume>()), 1)
        XCTAssertEqual(try BookLibrary.find(stable, in: check)?.loadChapters(), [first, next])
        try store.recordDeletion(kind: .book, id: stable, at: fresh.importedAt.addingTimeInterval(3))
        var deleted = after
        deleted.books?[0].chapters = []
        deleted.books?[0].chapterManifest = nil
        try sync(deleted)
        XCTAssertEqual(try ModelContext(peer).fetchCount(FetchDescriptor<BookVolume>()), 0)
    }

    func testOCRPageEnrichmentRoundTripsForCurrentAndLegacyBackups() throws {
        let source = try container()
        let control = try container()
        let target = try container()
        let bindings = PresetKnowledgeStore(fileURL: nil)
        let initial = [BookChapter(title: "Page 1", text: "Previously recognized text")]
        let prepared = try PreparedBook(BookManuscript(title: "Scanned book", chapters: initial))
        let book = try BookLibrary.store(prepared, in: source.mainContext)
        let chat = Conversation(title: "Independent conversation")
        source.mainContext.insert(chat)
        try source.mainContext.save()

        func encodedSourceBackup() throws -> Data {
            try BackupService.encode(BackupService.makeArchive(context: source.mainContext, knowledgeStore: bindings))
        }
        let before = try BackupService.decode(encodedSourceBackup())
        let baseline = try BackupService.apply(before, to: control.mainContext, knowledgeStore: bindings)
        XCTAssertEqual(baseline.books, 1)
        XCTAssertEqual(baseline.conversations, 1)

        // Supply deterministic text in lieu of Vision. The page-order merge and manuscript
        // encoding are production code. These three field assignments mirror the queue's
        // private mergeIntoStoredBook writeback, including retaining the original book ID.
        let afterOCR = BackgroundPDFOCRQueue.mergeChaptersInPageOrder(
            existing: initial,
            additions: [BookChapter(title: "Page 2", text: "Text recognized later")]
        )
        book.manuscript = try BookManuscript(title: book.title, chapters: afterOCR).encoded()
        book.chapterTitles = afterOCR.map(\.title)
        book.manuscriptByteCount = book.manuscript.count
        try source.mainContext.save()

        let after = try BackupService.decode(encodedSourceBackup())
        guard case .full(let archive) = after else { return XCTFail("Expected a full archive") }
        let snapshot = try XCTUnwrap(archive.books?.first)
        XCTAssertEqual(snapshot.id, prepared.id)
        XCTAssertEqual(snapshot.chapters, afterOCR)
        XCTAssertNotEqual(try PreparedBook(BookManuscript(title: snapshot.title, chapters: snapshot.chapters)).id, snapshot.id)
        _ = try BackupService.apply(after, to: target.mainContext, knowledgeStore: bindings)
        XCTAssertEqual(try target.mainContext.fetchCount(FetchDescriptor<Conversation>()), 1)
        let restored = try XCTUnwrap(BookLibrary.find(book.id, in: target.mainContext))
        XCTAssertEqual(try restored.snapshot().chapters, afterOCR)
        var legacy = archive
        legacy.formatVersion = 7
        legacy.books?[0].manuscriptID = nil
        _ = try BackupService.apply(.full(legacy), to: control.mainContext, knowledgeStore: bindings)
        let enriched = try XCTUnwrap(BookLibrary.find(book.id, in: control.mainContext))
        XCTAssertEqual(try enriched.snapshot().chapters, initial)
        let separateID = try PreparedBook(BookManuscript(title: snapshot.title, chapters: afterOCR)).id
        let separate = try XCTUnwrap(BookLibrary.find(separateID, in: control.mainContext))
        XCTAssertEqual(try separate.snapshot().chapters, afterOCR)
        var corrupted = archive
        corrupted.books?[0].manuscriptID = UUID()
        XCTAssertThrowsError(try BackupService.apply(.full(corrupted), to: target.mainContext, knowledgeStore: bindings))
    }

    func testSyncKeepsClearedMessagesDeletedUntilExplicitRestore() throws {
        let device = try container()
        let context = device.mainContext
        let bindings = PresetKnowledgeStore(fileURL: nil)
        let deletions = SyncTombstoneStore(fileURL: nil)
        let chat = Conversation(title: "History to clear")
        let message = ChatMessage(role: .user, content: "Old synchronized text", sortIndex: 0)
        let oldMessageID = message.id
        context.insert(chat)
        message.conversation = chat
        context.insert(message)
        try context.save()

        // This is the archive content that the WebDAV coordinator normally obtains by
        // decrypting a previous upload. No server, credentials or device storage are used.
        let oldCloudData = try BackupService.encode(BackupService.makeArchive(
            context: context, knowledgeStore: bindings, tombstoneStore: deletions
        ))
        let undo = try BackupService.clearMessages(in: chat, context: context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ChatMessage>()), 0)
        let summary = try BackupService.apply(
            BackupService.decode(oldCloudData),
            to: context,
            knowledgeStore: bindings,
            tombstonePolicy: .enforce(deletions)
        )
        XCTAssertEqual(summary.messages, 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ChatMessage>()), 0)
        let oldDevice = try container()
        _ = try BackupService.apply(BackupService.decode(oldCloudData), to: oldDevice.mainContext, knowledgeStore: bindings)
        let clearSnapshot = try BackupService.makeArchive(context: context, knowledgeStore: bindings)
        _ = try BackupService.apply(.full(clearSnapshot), to: oldDevice.mainContext, knowledgeStore: bindings,
                                    tombstonePolicy: .enforce(SyncTombstoneStore(fileURL: nil)))
        XCTAssertEqual(try oldDevice.mainContext.fetchCount(FetchDescriptor<ChatMessage>()), 0)

        try BackupService.undoClear(undo, in: context)
        _ = try BackupService.apply(.full(clearSnapshot), to: context, knowledgeStore: bindings,
                                    tombstonePolicy: .enforce(deletions))
        let restored = try XCTUnwrap(context.fetch(FetchDescriptor<ChatMessage>()).first)
        XCTAssertEqual(restored.id, oldMessageID)
        let restoredSnapshot = try BackupService.makeArchive(context: context, knowledgeStore: bindings)
        _ = try BackupService.apply(.full(restoredSnapshot), to: oldDevice.mainContext, knowledgeStore: bindings,
                                    tombstonePolicy: .enforce(SyncTombstoneStore(fileURL: nil)))
        XCTAssertEqual(try oldDevice.mainContext.fetch(FetchDescriptor<ChatMessage>()).first?.id, oldMessageID)
    }

    func testLatestReadingMemoryAndBookmarkEditsPropagateInBothDirections() throws {
        let source = try container()
        let destination = try container()
        let bindings = PresetKnowledgeStore(fileURL: nil)
        func snapshot(_ container: ModelContainer) throws -> BackupService.DecodedBackup {
            try BackupService.decode(BackupService.encode(BackupService.makeArchive(context: container.mainContext, knowledgeStore: bindings)))
        }
        func sync(_ archive: BackupService.DecodedBackup, to device: ModelContainer) throws {
            try BackupService.apply(archive, to: device.mainContext, knowledgeStore: bindings,
                                    tombstonePolicy: .enforce(SyncTombstoneStore(fileURL: nil)))
        }
        let book = try BookLibrary.store(PreparedBook(BookManuscript(title: "Book", chapters: [
            BookChapter(title: "One", text: "First"), BookChapter(title: "Two", text: "Second")
        ])), in: source.mainContext)
        let position = ShelfReadingState(bookID: book.id)
        position.chapter = 1
        position.updatedTimestamp = 20
        let memory = PersonalMemory(content: "Earlier preference")
        memory.updatedTimestamp = 20
        let chat = Conversation(title: "Bookmarked message")
        let msg = ChatMessage(role: .assistant, content: "Answer")
        msg.conversation = chat
        var meta = msg.assistanceMetadata
        meta.isBookmarked = true
        meta.bookmarkUpdatedTimestamp = 20
        msg.assistanceMetadata = meta
        source.mainContext.insert(position)
        source.mainContext.insert(memory)
        source.mainContext.insert(chat)
        source.mainContext.insert(msg)
        try source.mainContext.save()
        let original = try snapshot(source)
        try sync(original, to: destination)
        let remotePos = try XCTUnwrap(ShelfReadingState.find(book.id, in: destination.mainContext))
        let remoteMem = try XCTUnwrap(destination.mainContext.fetch(FetchDescriptor<PersonalMemory>()).first)
        let remoteMsg = try XCTUnwrap(destination.mainContext.fetch(FetchDescriptor<ChatMessage>()).first)
        remotePos.setPosition(chapter: 0, paragraph: 4)
        remoteMem.content = "Edited on tablet"
        remoteMem.isEnabled = false
        remoteMem.updatedTimestamp = 30
        var remoteMeta = remoteMsg.assistanceMetadata
        remoteMeta.isBookmarked = false
        remoteMeta.bookmarkUpdatedTimestamp = 30
        remoteMsg.assistanceMetadata = remoteMeta
        try destination.mainContext.save()
        try sync(snapshot(destination), to: source)
        XCTAssertEqual(position.chapter, 0)
        XCTAssertEqual(position.paragraph, 4)
        XCTAssertFalse(memory.isEnabled)
        XCTAssertEqual(memory.content, "Edited on tablet")
        XCTAssertFalse(msg.assistanceMetadata.isBookmarked)
        try sync(original, to: destination)
        XCTAssertEqual(remotePos.chapter, 0)
        XCTAssertFalse(remoteMem.isEnabled)
        XCTAssertFalse(remoteMsg.assistanceMetadata.isBookmarked)
    }

    func testUnreadableFriendMemoriesSurviveEditsAndBlockIncompleteBackupUntilRetry() throws {
        let database = try container()
        let url = try TestStoreDirectory.make().appendingPathComponent("friend-memories.json")
        let original = FriendMemoryStore(fileURL: url, notifySyncChanges: false)
        let first = FriendMemorySubject.persona(profileID: UUID(), name: "First friend")
        let second = FriendMemorySubject.persona(profileID: UUID(), name: "Second friend")
        XCTAssertNotNil(original.addEntry("Keep this memory", for: first))
        let healthy = try Data(contentsOf: url)
        let damaged = Data("incomplete".utf8)
        try damaged.write(to: url)
        let store = FriendMemoryStore(fileURL: url, notifySyncChanges: false)
        XCTAssertNotNil(store.loadFailure)
        XCTAssertNil(store.addEntry("Unsaved edit", for: second))
        store.setEnabled(false, for: second)
        store.removeMemoriesForPersona(profileID: try XCTUnwrap(first.profileID))
        XCTAssertThrowsError(try store.mergeImported(try XCTUnwrap(original.exportState())))
        XCTAssertThrowsError(try BackupService.makeArchive(context: database.mainContext, friendMemoryStore: store))
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), damaged)

        try healthy.write(to: url, options: .atomic)
        XCTAssertNotNil(store.addEntry("New memory after recovery", for: second))
        let reopened = FriendMemoryStore(fileURL: url, notifySyncChanges: false)
        XCTAssertEqual(reopened.record(for: first).entries.map(\.content), ["Keep this memory"])
        XCTAssertEqual(reopened.record(for: second).entries.map(\.content), ["New memory after recovery"])
        let archive = try BackupService.makeArchive(context: database.mainContext, friendMemoryStore: reopened)
        XCTAssertEqual(archive.friendMemories?.records.count, 2)
    }

    func testFriendMemorySidecarFailureReturnsPartialSummaryAndRetries() throws {
        let database = try container()
        let directory = try TestStoreDirectory.make()
        let file = directory.appendingPathComponent("blocked-friend-memory.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let destination = FriendMemoryStore(fileURL: file, notifySyncChanges: false)
        let source = FriendMemoryStore(fileURL: nil)
        let subject = FriendMemorySubject.persona(profileID: UUID(), name: "Friend fixture")
        XCTAssertNotNil(source.addEntry("Remember this sample", for: subject))
        let chat = Conversation(title: "Recovery fixture")
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now, appVersion: "",
                                    providers: [], presets: [], conversations: [BackupService.snapshot(chat)],
                                    friendMemories: try source.exportState())

        let first = try BackupService.apply(.full(archive), to: database.mainContext, friendMemoryStore: destination)
        XCTAssertTrue(first.friendMemoryWriteFailed)
        XCTAssertTrue(first.hasWarnings)
        XCTAssertEqual(try database.mainContext.fetchCount(FetchDescriptor<Conversation>()), 1)
        XCTAssertTrue(destination.record(for: subject).entries.isEmpty)

        try FileManager.default.removeItem(at: file)
        let retry = try BackupService.apply(.full(archive), to: database.mainContext, friendMemoryStore: destination)
        XCTAssertFalse(retry.friendMemoryWriteFailed)
        XCTAssertEqual(try database.mainContext.fetchCount(FetchDescriptor<Conversation>()), 1)
        XCTAssertEqual(destination.record(for: subject).entries.map(\.content), ["Remember this sample"])
    }

    func testRejectedRecoveryKeepsStagedFilesOutOfPersistentStorage() throws {
        let staging = BackupBlobStaging()
        let text = String(repeating: "Draft fixture ", count: 90) + UUID().uuidString
        let attachment = try MessageAttachment(kind: .document, fileName: "note.txt", mimeType: "text/plain",
                                               extractedText: text, byteSize: text.utf8.count).externalized(into: staging.store)
        let digest = try XCTUnwrap(attachment.extractedTextDigest)
        let source = try container()
        let conversation = Conversation(title: "Backup fixture")
        source.mainContext.insert(conversation)
        let message = ChatMessage(role: .user, content: "Note", attachments: [attachment], sortIndex: 0)
        message.conversation = conversation
        source.mainContext.insert(message)
        try source.mainContext.save()
        var archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now, appVersion: "",
                                    providers: [], presets: [], conversations: [BackupService.snapshot(conversation)])
        let destination = try container()
        let valid = try BackupRecoveryPlan(.plain(.full(archive)), in: destination.mainContext, staging: staging)
        archive.conversations.append(archive.conversations[0])
        let invalid = try BackupRecoveryPlan(.plain(.full(archive)), in: destination.mainContext, staging: staging)
        XCTAssertNil(CASBlobStore.shared.loadData(forDigest: digest))
        XCTAssertThrowsError(try invalid.apply([.conversations], in: destination.mainContext))
        XCTAssertEqual(try destination.mainContext.fetchCount(FetchDescriptor<Conversation>()), 0)
        XCTAssertNil(CASBlobStore.shared.loadData(forDigest: digest))
        _ = try valid.apply([.conversations], in: destination.mainContext)
        XCTAssertEqual(CASBlobStore.shared.loadText(forDigest: digest), text)
    }

    func testEncryptedDraftTransferPreservesConflictingAttachmentsAndHonorsSelection() throws {
        let source = try container()
        let destination = try container()
        let bindings = PresetKnowledgeStore(fileURL: nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let localDrafts = ChatDraftStore(directory: root.appendingPathComponent("source"))
        let restoredDrafts = ChatDraftStore(directory: root.appendingPathComponent("destination"))
        let a = Conversation(title: "Saved draft")
        let b = Conversation(title: "Locally edited draft")
        source.mainContext.insert(a)
        source.mainContext.insert(b)
        source.mainContext.insert(PersonalMemory(content: "Excluded from selective restoration"))
        try source.mainContext.save()
        let attachment = MessageAttachment(kind: .document, fileName: "Note.txt", mimeType: "text/plain",
                                          extractedText: "An original attachment", byteSize: 22)
        let conflict = ChatDraft(text: "Old draft", attachments: [attachment], quotedText: "A quotation")
        try localDrafts.save(ChatDraft(text: "First draft"), for: a.id)
        try localDrafts.save(conflict, for: b.id)
        try restoredDrafts.save(ChatDraft(text: "New local draft"), for: b.id)
        let archive = try BackupService.makeArchive(context: source.mainContext, knowledgeStore: bindings)
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "",
                                                        drafts: try localDrafts.snapshots(for: [a.id, b.id]))
        let bytes = try EncryptedBackupService.encryptPayload(payload, password: "example-pass")
        let decoded = try EncryptedBackupService.decryptPayload(data: bytes, password: "example-pass")
        let plan = try BackupRecoveryPlan(.encrypted(decoded), in: destination.mainContext, draftStore: restoredDrafts)
        XCTAssertEqual(plan.counts[.drafts], 2)
        XCTAssertEqual(plan.conflictingDrafts, 1)
        XCTAssertEqual(plan.previouslyRecoveredDrafts, 0)
        XCTAssertEqual(try destination.mainContext.fetchCount(FetchDescriptor<Conversation>()), 0)
        _ = try plan.apply([.conversations], in: destination.mainContext)
        XCTAssertEqual(try destination.mainContext.fetchCount(FetchDescriptor<Conversation>()), 2)
        XCTAssertEqual(try destination.mainContext.fetchCount(FetchDescriptor<PersonalMemory>()), 0)
        XCTAssertTrue(try restoredDrafts.load(a.id).isEmpty)
        let summary = try EncryptedBackupService.applyDecryptedPayload(decoded, to: destination.mainContext,
            knowledgeStore: bindings, draftStore: restoredDrafts, restoreSecret: { _, _ in false })
        XCTAssertEqual(summary.drafts, 1)
        XCTAssertEqual(summary.conflictingDrafts, 1)
        XCTAssertEqual(try restoredDrafts.load(a.id).text, "First draft")
        XCTAssertEqual(try restoredDrafts.load(b.id).text, "New local draft")
        let recoveredID = try conflict.recoveryConversationID(for: b.id)
        XCTAssertEqual(try restoredDrafts.load(recoveredID), conflict)
        let secondPreview = try BackupRecoveryPlan(.encrypted(decoded), in: destination.mainContext, draftStore: restoredDrafts)
        XCTAssertEqual(secondPreview.conflictingDrafts, 0)
        XCTAssertEqual(secondPreview.previouslyRecoveredDrafts, 1)
        let retry = try EncryptedBackupService.applyDecryptedPayload(decoded, to: destination.mainContext,
            knowledgeStore: bindings, draftStore: restoredDrafts, restoreSecret: { _, _ in false })
        XCTAssertEqual(retry.drafts, 0)
        XCTAssertEqual(retry.conflictingDrafts, 0)
        XCTAssertEqual(try destination.mainContext.fetchCount(FetchDescriptor<Conversation>()), 3)
        try restoredDrafts.remove(b.id)
        let afterClearingOriginal = try BackupRecoveryPlan(.encrypted(decoded), in: destination.mainContext, draftStore: restoredDrafts)
        XCTAssertEqual(afterClearingOriginal.previouslyRecoveredDrafts, 1)
        _ = try EncryptedBackupService.applyDecryptedPayload(decoded, to: destination.mainContext,
            knowledgeStore: bindings, draftStore: restoredDrafts, restoreSecret: { _, _ in false })
        XCTAssertTrue(try restoredDrafts.load(b.id).isEmpty)
        XCTAssertEqual(try restoredDrafts.load(recoveredID), conflict)
    }

    func testRecoveryPreviewCountsBooksExcerptsAndPositionsIndividually() throws {
        let source = try container()
        let context = source.mainContext
        let book = try BookLibrary.store(PreparedBook(BookManuscript(title: "Indexed book", chapters: [
            BookChapter(title: "Part one", text: "An excerpt from the book")
        ])), in: context)
        context.insert(ShelfReadingState(bookID: book.id))
        for id in [book.id, UUID()] {
            context.insert(ReadingAnnotation(.init(id: UUID(), volumeID: id, bookTitle: "Indexed book",
                chapterTitle: "Part one", chapterIndex: 0, utf16Offset: 0, excerpt: "An excerpt", note: "", updatedAt: .now)))
        }
        try context.save()
        var archive = try BackupService.makeArchive(context: context, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        var plan = try BackupRecoveryPlan(.plain(.full(archive)), in: context)
        XCTAssertEqual(plan.counts[.books], 1)
        XCTAssertEqual(plan.annotationCount, 2)
        XCTAssertEqual(plan.readingPositionCount, 1)
        archive.books = nil
        archive.shelfPositions = nil
        plan = try BackupRecoveryPlan(.plain(.full(archive)), in: context)
        XCTAssertEqual(plan.counts[.books], 0)
        XCTAssertTrue(plan.groups.contains(.books))
    }

    func testCredentialPreviewMatchesImportWhenOnlyOneSecretHeaderChanged() throws {
        let source = try container()
        let target = try container()
        let matching = CustomHeader(key: "X-API-A", value: "", isSecret: true)
        let changed = CustomHeader(key: "X-API-B", value: "", isSecret: true)
        let provider = ProviderConfig(name: "Same address", protocolType: .openAICompatible, baseURL: "https://example.org/v1",
                                      customHeaders: [matching, changed])
        let other = ProviderConfig(name: "New address", protocolType: .openAICompatible, baseURL: "https://example.com/v1")
        source.mainContext.insert(provider)
        source.mainContext.insert(other)
        try source.mainContext.save()
        var renamed = changed
        renamed.key = "X-Different"
        let local = ProviderConfig(id: provider.id, name: provider.name, protocolType: .openAICompatible, baseURL: provider.baseURL,
                                   customHeaders: [matching, renamed])
        target.mainContext.insert(local)
        target.mainContext.insert(ProviderConfig(id: other.id, name: other.name, protocolType: .openAICompatible, baseURL: "https://elsewhere.example/v1"))
        try target.mainContext.save()
        let archive = try BackupService.makeArchive(context: source.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let bundles: [EncryptedBackupService.ProviderSecretBundle] = [
            .init(providerID: provider.id, rawBaseURL: provider.baseURL, isEnabled: false, apiKey: "main", extraAPIKeys: ["", "extra", "extra"],
                  secretHeaders: [matching.id.uuidString: "first", changed.id.uuidString: "second"]),
            .init(providerID: other.id, rawBaseURL: other.baseURL, isEnabled: false, apiKey: "other", secretHeaders: [:])
        ]
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: bundles, tavilyAPIKey: "search")
        let plan = try BackupRecoveryPlan(.encrypted(payload), in: target.mainContext)
        XCTAssertEqual(plan.counts[.credentials], 6)
        XCTAssertEqual(plan.skippedCredentialCount, 2)
        XCTAssertEqual(Set(plan.credentialConflicts), [provider.name, other.name])
        var accounts: [String] = []
        let result = try EncryptedBackupService.applyDecryptedPayload(payload, to: target.mainContext,
            knowledgeStore: PresetKnowledgeStore(fileURL: nil), restoreSecret: { _, account in accounts.append(account); return true })
        XCTAssertEqual(Set(result.credentialConflicts), Set(plan.credentialConflicts))
        XCTAssertEqual(result.confirmedCredentials, 4)
        XCTAssertFalse(accounts.contains(KeychainService.headerAccount(providerID: local.credentialID, headerID: renamed.id)))
    }

    func testNamedMemoryCollectionsSnapshotSelectionsAndKeepIndependentBindings() throws {
        let database = try container()
        let context = database.mainContext
        let first = PersonalMemory(content: "For work")
        let second = PersonalMemory(content: "Writing style")
        context.insert(first)
        context.insert(second)
        try context.save()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bindings.json")
        let store = PresetKnowledgeStore(fileURL: url)
        let preset = UUID()
        let volume = UUID()
        try store.setBindings(volumes: [volume], memories: [first.id], for: preset) {}
        let group = try store.saveMemoryCollection(name: " Work.写作 ", memoryIDs: [first.id, second.id])
        let reopened = PresetKnowledgeStore(fileURL: url)
        XCTAssertEqual(try reopened.memoryCollections(), [group])
        XCTAssertEqual(group.name, "Work.写作")
        let appliedScope = group.selection(among: [second.id])
        XCTAssertEqual(appliedScope, [second.id])
        try reopened.renameMemoryCollection(group.id, to: "Writing")
        XCTAssertEqual(try store.memoryCollections().first?.id, group.id)
        XCTAssertEqual(try store.memoryCollections().first?.name, "Writing")
        try reopened.removeFromMemoryCollections([second.id])
        XCTAssertEqual(try store.memoryCollections().first?.memoryIDs, [first.id])
        XCTAssertEqual(appliedScope, [second.id])
        try reopened.deleteMemoryCollection(group.id)
        XCTAssertTrue(try store.memoryCollections().isEmpty)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PersonalMemory>()), 2)
        XCTAssertEqual(store.volumeIDs(for: preset), [volume])
        XCTAssertEqual(try store.readableBindings()[PresetKnowledgeStore.memoryKey(preset)], [first.id])
    }

    func testManualMemoryCollectionBackupIsSelectiveAndIdempotent() throws {
        let source = try container()
        let target = try container()
        let origin = PresetKnowledgeStore(fileURL: nil)
        let restored = PresetKnowledgeStore(fileURL: nil)
        let item = PersonalMemory(content: "For work")
        source.mainContext.insert(item)
        try source.mainContext.save()
        let group = try origin.saveMemoryCollection(name: "Work", memoryIDs: [item.id, UUID()])
        let archive = try BackupService.makeArchive(context: source.mainContext, knowledgeStore: origin)
        XCTAssertEqual(archive.memoryCollections?.first?.memoryIDs, [item.id])
        let cloud = try BackupService.makeArchive(context: source.mainContext, knowledgeStore: origin, tombstoneStore: SyncTombstoneStore(fileURL: nil))
        XCTAssertNil(cloud.memoryCollections)
        let decoded = try BackupService.decode(BackupService.encode(archive))
        let preview = try BackupRecoveryPlan(.plain(decoded), in: target.mainContext)
        XCTAssertEqual(preview.memoryCollectionCount, 1)
        _ = try preview.apply([.conversations], in: target.mainContext, knowledgeStore: restored)
        XCTAssertEqual(try target.mainContext.fetchCount(FetchDescriptor<PersonalMemory>()), 0)
        XCTAssertTrue(try restored.memoryCollections().isEmpty)
        let initial = try preview.apply([.memories], in: target.mainContext, knowledgeStore: restored)
        XCTAssertEqual(initial.memoryCollections, 1)
        XCTAssertEqual(try restored.memoryCollections().first?.memoryIDs, [item.id])
        try restored.renameMemoryCollection(group.id, to: "My local name")
        let full = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        let encrypted = try EncryptedBackupService.encryptPayload(full, password: "group-test-pass")
        let decrypted = try EncryptedBackupService.decryptPayload(data: encrypted, password: "group-test-pass")
        let retry = try BackupRecoveryPlan(.encrypted(decrypted), in: target.mainContext)
        XCTAssertEqual(try retry.apply([.memories], in: target.mainContext, knowledgeStore: restored).memoryCollections, 0)
        XCTAssertEqual(try restored.memoryCollections().map(\.name), ["My local name"])
        var old = archive
        old.formatVersion = 7
        old.memoryCollections = nil
        _ = try BackupService.apply(BackupService.decode(BackupService.encode(old)), to: target.mainContext, knowledgeStore: restored)
        XCTAssertEqual(try restored.memoryCollections().count, 1)
        let deleted = SyncTombstoneStore(fileURL: nil)
        try deleted.recordDeletion(kind: .memory, id: item.id, at: Date(timeIntervalSinceNow: 1))
        _ = try BackupService.apply(.full(cloud), to: target.mainContext, knowledgeStore: restored, tombstonePolicy: .enforce(deleted))
        XCTAssertEqual(try target.mainContext.fetchCount(FetchDescriptor<PersonalMemory>()), 0)
        XCTAssertEqual(try restored.memoryCollections().first?.memoryIDs, [])
    }

    func testOlderEncryptedReaderRejectsNewPayloadAndNewReaderStillOpensV7() throws {
        struct OldReader: Decodable { let archive: BackupArchive }
        let current = try container()
        var archive = try BackupService.makeArchive(context: current.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let new = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        let bytes = try encoder.encode(new)
        XCTAssertThrowsError(try decoder.decode(OldReader.self, from: bytes))
        archive.formatVersion = 7
        let old = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        let oldBytes = try encoder.encode(old)
        XCTAssertEqual(try decoder.decode(OldReader.self, from: oldBytes).archive.formatVersion, 7)
        XCTAssertEqual(try decoder.decode(EncryptedBackupService.FullPayload.self, from: oldBytes).archive.formatVersion, 7)
        archive.formatVersion = BackupArchive.currentFormatVersion + 1
        let future = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        XCTAssertThrowsError(try decoder.decode(EncryptedBackupService.FullPayload.self, from: encoder.encode(future))) {
            guard case BackupError.newerFormat = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }

    func testBatchUndoRetainsBothConversationsAndTheirUnsentDrafts() throws {
        let device = try container()
        let context = device.mainContext
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let drafts = ChatDraftStore(directory: root)
        let summaries = RollingContextSummaryStore(fileURL: nil)
        let a = Conversation(title: "One"), b = Conversation(title: "Two")
        let aid = a.id, bid = b.id
        a.assistanceSettings.usePersonalMemory = true
        context.insert(a)
        context.insert(b)
        try context.save()
        try drafts.save(ChatDraft(text: "Unsent"), for: aid)
        let undo = try ConversationDeletionUndo(chats: [a, b], drafts: drafts, summaries: summaries)
        context.delete(a)
        context.delete(b)
        try context.save()
        try drafts.remove(aid)
        try undo.restore(in: context, drafts: drafts, summaries: summaries)
        let chats = try context.fetch(FetchDescriptor<Conversation>())
        XCTAssertEqual(Set(chats.map(\.id)), [aid, bid])
        XCTAssertEqual(chats.first { $0.id == aid }?.assistanceSettings.usePersonalMemory, true)
        XCTAssertEqual(try drafts.load(aid).text, "Unsent")
    }
}
