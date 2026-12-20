import CoreData
import CryptoKit
import SQLite3
import SwiftData
import UIKit
import XCTest
@testable import iOSBox
import FugueCore
import FuguePersistence

@MainActor
final class LegacyStoreMigrationTests: XCTestCase {
    private func storeURL(useV11Archive: Bool = true) throws -> URL {
        // Copy the SQLite sidecars and external storage from a device archive as a unit.
        let archive = useV11Archive ? ProcessInfo.processInfo.environment["FUGUE_TEST_V11_ARCHIVE"] : nil
        let directory = try TestStoreDirectory.make(copying: archive.map { URL(fileURLWithPath: $0) })
        return directory.appendingPathComponent("default.store")
    }

    private func open(_ version: any VersionedSchema.Type, at url: URL) throws -> ModelContainer {
        let schema = Schema(versionedSchema: version)
        let configuration = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: configuration)
    }

    private func migrate(_ url: URL) throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try PersistenceController.open(schema: schema, configuration: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
    }

    func testHistoricalModelChecksumsAndLiveV16Layout() throws {
        let versions: [(any VersionedSchema.Type, String)] = [
            (SchemaV13.self, "rKBJOo0qcTny9EHUEht4Kql4gWiKk4Yy6r+61uFS2aQ="),
            (SchemaV14.self, "EyHlm5j6tNIBZs+4oVltTQT3pPt7QKj6BsISPcBD+W4="),
            (SchemaV15.self, "ErQyZXotrLMA9o6PNdZlEUVl6P6SY/1OG9sYuH002tE="),
            (SchemaV16.self, "qLWd3Gi4UBa328lnMGXl7afbS/l7pl0E+O/uXGN2xFY="),
            (SchemaV17.self, "ml3EHYrlykisHBRGT8xYAkA/5DajmBuw3CRmIH76Djw="),
            (SchemaV18.self, "esJQiO9poW1Aro6RP+ijjhhKQqS5wr79VRbSFhw4tEg=")
        ]
        for (version, expected) in versions {
            let url = try storeURL(useV11Archive: false)
            _ = try open(version, at: url)
            let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: url)
            XCTAssertEqual(metadata["NSStoreModelVersionChecksumKey"] as? String, expected, version.versionIdentifier.description)
        }
    }

    func testV18UpgradeKeepsExistingDateAndFindsPreIndexCitations() async throws {
        let url = try storeURL(useV11Archive: false)
        let book = UUID(), stamp = Date(timeIntervalSince1970: 1_700_001_010.125)
        let id = try autoreleasepool {
            let old = try open(SchemaV18.self, at: url)
            let chat = SchemaV18.Conversation()
            let message = SchemaV18.ChatMessage()
            let volume = HistoricalStoreModels.BookVolume()
            volume.id = book
            old.mainContext.insert(volume)
            old.mainContext.insert(chat)
            old.mainContext.insert(message)
            message.roleRaw = "user"
            message.content = "Question"
            message.conversation = chat
            message.isBookmarked = true
            message.bookmarkSortDate = stamp
            var meta = AssistanceMetadata()
            meta.isBookmarked = true
            meta.bookmarkUpdatedTimestamp = stamp.timeIntervalSince1970
            meta.quotedExcerpt = "source"
            meta.quoteOrigin = .book(ReadingAnnotation.Snapshot(id: UUID(), volumeID: book, bookTitle: "Book",
                chapterTitle: "Chapter", chapterIndex: 0, utf16Offset: 0, excerpt: "source", note: "", updatedAt: stamp).citation)
            message.assistanceMetadataData = try JSONEncoder().encode(meta)
            try old.mainContext.save()
            return message.id
        }
        let current = try migrate(url)
        let rows = try current.mainContext.fetch(FetchDescriptor<ChatMessage>())
        XCTAssertEqual(rows.first?.bookmarkSortDate, stamp)
        let result = try await SourceRelationshipScan.load(container: current, projectID: nil, bookID: book)
        XCTAssertEqual(result.links.map(\.id), [id])
    }

    func testV17UpgradePreservesWorkspaceAndBookmarksAndInstallsIndexesOnDisk() throws {
        let url = try storeURL(useV11Archive: false)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let doc = WorkDocument(title: "Upgrade", body: "Content must survive")
        let bytes = try JSONEncoder().encode(doc)
        try autoreleasepool {
            let old = try open(SchemaV17.self, at: url)
            let context = old.mainContext
            context.insert(HistoricalStoreModels.WorkspaceRecord(id: doc.id, data: bytes))
            let chat = HistoricalStoreModels.Conversation()
            context.insert(chat)
            for index in 0..<260 {
                let row = HistoricalStoreModels.ChatMessage()
                row.createdAt = start.addingTimeInterval(Double(index))
                row.sortIndex = index
                row.roleRaw = "assistant"
                row.content = "Item \(index)"
                row.isBookmarked = index != 259
                var meta = AssistanceMetadata()
                meta.isBookmarked = row.isBookmarked
                if index == 0 { meta.bookmarkUpdatedTimestamp = start.timeIntervalSince1970 + 500.25 }
                row.assistanceMetadataData = try JSONEncoder().encode(meta)
                row.conversation = chat
                context.insert(row)
            }
            try context.save()
        }
        for _ in 0..<2 {
            try autoreleasepool {
                let current = try migrate(url)
                let context = current.mainContext
                let rows = try context.fetch(FetchDescriptor<ChatMessage>(sortBy: [SortDescriptor(\.sortIndex)]))
                XCTAssertEqual(rows.count, 260)
                XCTAssertEqual(rows.compactMap(\.bookmarkSortDate).count, 259)
                XCTAssertEqual(rows.first?.bookmarkSortDate, start.addingTimeInterval(500.25))
                XCTAssertEqual(rows[258].bookmarkSortDate, rows[258].createdAt)
                XCTAssertNil(rows.last?.bookmarkSortDate)
                XCTAssertEqual(try context.fetch(FetchDescriptor<WorkspaceRecord>()).first?.data, bytes)
                XCTAssertEqual(try context.fetch(FetchDescriptor<Conversation>()).first?.messages.count, 260)
            }
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT upper(sql) FROM sqlite_master WHERE type='index' AND sql IS NOT NULL"
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        var indexes = [String]()
        while sqlite3_step(stmt) == SQLITE_ROW { indexes.append(String(cString: sqlite3_column_text(stmt, 0))) }
        for columns in [["ZCHATMESSAGE", "ZISSTREAMING"], ["ZREQUESTRECORD", "ZSTATUSRAW"],
                        ["ZWORKSPACERECORD", "ZKIND", "ZUPDATED"],
                        ["ZCHATMESSAGE", "ZMAYREFERENCEBOOK", "ZCREATEDAT"],
                        ["ZCHATMESSAGE", "ZISBOOKMARKED", "ZBOOKMARKSORTDATE"]] {
            XCTAssertTrue(indexes.contains { index in columns.allSatisfy { index.contains($0) } }, "\(columns)")
        }
    }

    func testRestorationFromPeerReplaysItsOriginalTimeAndCannotOverrideLaterDeletion() throws {
        let url = try storeURL(useV11Archive: false)
        let file = url.deletingLastPathComponent().appendingPathComponent("peer.json")
        let blocked = file.appendingPathExtension("restorations")
        let marks = SyncTombstoneStore(fileURL: file)
        let earlier = SyncTombstoneKey(kind: .preset, id: UUID())
        let later = SyncTombstoneKey(kind: .preset, id: UUID())
        let stamp = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970) - 20 + 0.125)
        try autoreleasepool {
            let current = try migrate(url)
            let context = current.mainContext
            for key in [earlier, later] {
                try marks.recordDeletion(kind: key.kind, id: key.id, at: stamp.addingTimeInterval(-1))
            }
            try PendingSyncDeletions.stagePeerRestorations([.init(key: earlier, at: stamp),
                                                           .init(key: later, at: stamp)], in: context)
            try context.save()
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
            XCTAssertThrowsError(try PendingSyncDeletions.flush(in: current, to: marks))
            XCTAssertEqual(try ModelContext(current).fetchCount(FetchDescriptor<PendingSyncEntityDeletion>()), 2)
        }
        try FileManager.default.removeItem(at: blocked)
        try marks.recordDeletion(kind: later.kind, id: later.id, at: stamp.addingTimeInterval(1))
        let reopened = try migrate(url)
        try PendingSyncDeletions.flush(in: reopened, to: marks)
        XCTAssertEqual(try marks.readableRestorations()[earlier], stamp)
        XCTAssertNil(try marks.readableMap()[earlier])
        XCTAssertEqual(try marks.readableMap()[later], stamp.addingTimeInterval(1))
        XCTAssertNil(try marks.readableRestorations()[later])
        XCTAssertEqual(try ModelContext(reopened).fetchCount(FetchDescriptor<PendingSyncEntityDeletion>()), 0)
    }

    func testV16MigrationKeepsChatAndCanSaveIndependentWorkspace() throws {
        let url = try storeURL(useV11Archive: false)
        let id = try autoreleasepool {
            let old = try open(SchemaV16.self, at: url)
            let chat = HistoricalStoreModels.Conversation()
            chat.title = "Legacy project"
            old.mainContext.insert(chat)
            try old.mainContext.save()
            return chat.id
        }
        try autoreleasepool {
            let current = try migrate(url)
            let chat = try XCTUnwrap(current.mainContext.fetch(FetchDescriptor<Conversation>()).first)
            XCTAssertEqual(chat.id, id)
            XCTAssertEqual(chat.title, "Legacy project")
            let doc = WorkDocument(title: "Original", body: "Checked")
            try doc.save(replacing: nil, in: current.mainContext)
        }
        let reopened = try migrate(url)
        let records = try reopened.mainContext.fetch(FetchDescriptor<WorkspaceRecord>())
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(try JSONDecoder().decode(WorkDocument.self, from: XCTUnwrap(records.first).data).body, "Checked")
    }

    func testProfileRestoreOutboxFollowsDatabaseCommitAndSurvivesSidecarFailure() throws {
        let url = try storeURL(useV11Archive: false)
        let container = try migrate(url)
        let context = container.mainContext
        let id = UUID()
        let deletion = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 10)
        let file = url.deletingLastPathComponent().appendingPathComponent("restore-marks.json")
        let marks = SyncTombstoneStore(fileURL: file)
        try marks.recordDeletion(kind: .preset, id: id, at: deletion)

        try PendingSyncDeletions.stageRestorations([(.preset, id)], in: context)
        context.rollback()
        try PendingSyncDeletions.flush(in: container, to: marks)
        XCTAssertEqual(try marks.readableMap()[.init(kind: .preset, id: id)], deletion)
        XCTAssertTrue(try marks.readableRestorations().isEmpty)

        let preset = AssistantPreset(id: id, name: "Restored")
        try context.transaction {
            context.insert(preset)
            try PendingSyncDeletions.stageRestorations([(.preset, id)], in: context)
            try context.save()
        }
        let blocked = file.appendingPathExtension("restorations")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        XCTAssertThrowsError(try PendingSyncDeletions.flush(in: container, to: marks))
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<PendingSyncEntityDeletion>()), 1)
        try FileManager.default.removeItem(at: blocked)
        let reopened = try migrate(url)
        try PendingSyncDeletions.flush(in: reopened, to: marks)
        XCTAssertEqual(try ModelContext(reopened).fetchCount(FetchDescriptor<PendingSyncEntityDeletion>()), 0)
        XCTAssertNotNil(try marks.readableRestorations()[.init(kind: .preset, id: id)])
        XCTAssertNil(try marks.readableMap()[.init(kind: .preset, id: id)])
    }

    func testV15PresetDeletionSurvivesSidecarFailureAndReopen() throws {
        let url = try storeURL(useV11Archive: false)
        let presetID = try autoreleasepool {
            let old = try open(SchemaV15.self, at: url)
            let preset = HistoricalStoreModels.AssistantPreset()
            preset.name = "Preset fixture"
            preset.systemPrompt = "Local context"
            old.mainContext.insert(preset)
            try old.mainContext.save()
            return preset.id
        }
        let marksURL = url.deletingLastPathComponent().appendingPathComponent("blocked-marks.json")
        try FileManager.default.createDirectory(at: marksURL, withIntermediateDirectories: false)
        try autoreleasepool {
            let current = try migrate(url)
            let preset = try XCTUnwrap(current.mainContext.fetch(FetchDescriptor<AssistantPreset>()).first)
            XCTAssertEqual(preset.id, presetID)
            try PendingSyncDeletions.delete(preset, kind: .preset, id: presetID, in: current.mainContext)
            XCTAssertThrowsError(try PendingSyncDeletions.flush(in: current, to: SyncTombstoneStore(fileURL: marksURL)))
        }

        let reopened = try migrate(url)
        XCTAssertEqual(try reopened.mainContext.fetchCount(FetchDescriptor<AssistantPreset>()), 0)
        XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<PendingSyncEntityDeletion>()).map(\.entityID), [presetID])
        try FileManager.default.removeItem(at: marksURL)
        try PendingSyncDeletions.flush(in: reopened, to: SyncTombstoneStore(fileURL: marksURL))
        XCTAssertEqual(try ModelContext(reopened).fetchCount(FetchDescriptor<PendingSyncEntityDeletion>()), 0)
        XCTAssertNotNil(SyncTombstoneStore(fileURL: marksURL).latestDeletion(kind: .preset, id: presetID))
    }

    enum BoundCredentialRelease: VersionedSchema {
        static let versionIdentifier = Schema.Version(1, 0, 0)
        static var models: [any PersistentModel.Type] {
            SchemaV13.models.filter { $0 != HistoricalStoreModels.BookVolume.self } + [BookVolume.self]
        }
        @Model final class BookVolume {
            @Attribute(.unique) var id: UUID
            var title: String
            var chapterTitles: [String]
            var importedAt: Date
            var manuscriptByteCount: Int?
            @Attribute(.externalStorage) var chapterManifestData: Data = Data()

            init(id: UUID, title: String, manifest: [BookChapterMeta]) throws {
                self.id = id
                self.title = title
                chapterTitles = manifest.map(\.title)
                importedAt = Date()
                chapterManifestData = try JSONEncoder().encode(manifest)
            }
        }
    }

    private enum FirstCASRelease: VersionedSchema {
        static let versionIdentifier = Schema.Version(1, 0, 0)
        static var models: [any PersistentModel.Type] {
            BoundCredentialRelease.models.filter { $0 != HistoricalStoreModels.ProviderConfig.self } + [LegacySchemaV11.ProviderConfig.self]
        }
    }

    enum LegacySchemaV10: VersionedSchema {
        static let versionIdentifier = Schema.Version(10, 0, 0)
        static var models: [any PersistentModel.Type] { LegacySchemaV11.models.filter { $0 != PracticeMeterRecord.self } }
    }

    enum LegacySchemaV9: VersionedSchema {
        static let versionIdentifier = Schema.Version(9, 0, 0)
        static var models: [any PersistentModel.Type] {
            LegacySchemaV10.models.filter {
                $0 != iOSBox.PersonalMemory.self && $0 != iOSBox.ShelfReadingState.self && $0 != ReadingAnnotation.self
            } + [PersonalMemory.self, ShelfReadingState.self]
        }

        @Model final class PersonalMemory {
            @Attribute(.unique) var id: UUID
            var content: String
            var isEnabled: Bool
            var createdAt: Date

            init(id: UUID, content: String) {
                self.id = id
                self.content = content
                self.isEnabled = true
                self.createdAt = Date()
            }
        }

        @Model final class ShelfReadingState {
            @Attribute(.unique) var bookID: UUID
            var conversationID: UUID?
            var chapter: Int
            var paragraph: Int

            init(bookID: UUID, conversationID: UUID) {
                self.bookID = bookID
                self.conversationID = conversationID
                self.chapter = 0
                self.paragraph = 7
            }
        }
    }

    func testV9AndV10OpenDirectlyAndPreserveManuscriptsAttachmentsAndNotes() throws {
        for version: any VersionedSchema.Type in [LegacySchemaV9.self, LegacySchemaV10.self] {
            let url = try storeURL(useV11Archive: false)
            let chapter = BookChapter(title: "Chapter", text: "Original manuscript")
            let bookID: UUID
            let chatID: UUID
            let memoryID = UUID()
            let attachmentBytes = Data(repeating: 231, count: 2 * 1024 * 1024)
            let attachment = MessageAttachment(kind: .document, fileName: "reference.bin", mimeType: "application/octet-stream",
                                               dataBase64: attachmentBytes.base64EncodedString(), byteSize: attachmentBytes.count)
            do {
                let container = try open(version, at: url)
                let context = container.mainContext
                let book = LegacySchemaV11.BookVolume(title: "Book", chapterTitles: [chapter.title],
                                                     manuscript: try JSONEncoder().encode([chapter]))
                let chat = LegacySchemaV11.Conversation(title: "Old chat")
                let message = LegacySchemaV11.ChatMessage(role: .user, content: "Original question", sortIndex: 0)
                message.conversation = chat
                message.attachmentsData = try JSONEncoder().encode([attachment])
                context.insert(book)
                context.insert(chat)
                context.insert(message)
                bookID = book.id
                chatID = chat.id
                if version == LegacySchemaV9.self {
                    context.insert(LegacySchemaV9.PersonalMemory(id: memoryID, content: "Keep the original preference"))
                    context.insert(LegacySchemaV9.ShelfReadingState(bookID: book.id, conversationID: chat.id))
                } else {
                    let readingState = ShelfReadingState(bookID: book.id)
                    readingState.conversationID = chat.id
                    readingState.paragraph = 7
                    readingState.updatedTimestamp = 123
                    context.insert(readingState)
                    context.insert(PersonalMemory(id: memoryID, content: "Keep the original preference"))
                    context.insert(ReadingAnnotation(.init(id: UUID(), volumeID: book.id, bookTitle: book.title,
                                                           chapterTitle: chapter.title, chapterIndex: 0, utf16Offset: 0,
                                                           excerpt: "Original", note: "Saved note", updatedAt: .now)))
                }
                try context.save()
            }
            for _ in 0..<2 {
                let container = try migrate(url)
                let context = container.mainContext
                let book = try XCTUnwrap(context.fetch(FetchDescriptor<BookVolume>()).first)
                XCTAssertEqual(book.id, bookID)
                XCTAssertEqual(try book.loadChapters(), [chapter])
                let chat = try XCTUnwrap(context.fetch(FetchDescriptor<Conversation>()).first)
                XCTAssertEqual(chat.id, chatID)
                XCTAssertEqual(chat.messages.first?.attachments.first?.hydratedData(from: .shared), attachmentBytes)
                XCTAssertEqual(try context.fetch(FetchDescriptor<PersonalMemory>()).first?.id, memoryID)
                let readingState = try XCTUnwrap(context.fetch(FetchDescriptor<ShelfReadingState>()).first)
                XCTAssertEqual(readingState.conversationID, chatID)
                XCTAssertEqual(readingState.paragraph, 7)
                XCTAssertEqual(readingState.updatedTimestamp, version == LegacySchemaV9.self ? nil : 123)
                if version == LegacySchemaV10.self {
                    XCTAssertEqual(try context.fetch(FetchDescriptor<ReadingAnnotation>()).first?.note, "Saved note")
                }
            }
        }
    }

    func testV13DeletionAndPendingSyncSurviveWriteFailureAndRestart() throws {
        let url = try storeURL(useV11Archive: false)
        let id = UUID()
        let saved = try autoreleasepool {
            let old = try open(SchemaV13.self, at: url)
            let chat = HistoricalStoreModels.Conversation()
            chat.id = id
            chat.title = "Before deleting"
            old.mainContext.insert(chat)
            try old.mainContext.save()
            return BackupService.snapshot(Conversation(id: id, title: chat.title))
        }
        let remote = BackupService.DecodedBackup.full(BackupArchive(formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: Date(), appVersion: "", providers: [], presets: [], conversations: [saved]))
        let folder = url.deletingLastPathComponent().appendingPathComponent("sidecar")
        let marksURL = folder.appendingPathComponent("tombstones.json")
        try Data().write(to: folder)
        try autoreleasepool {
            let current = try migrate(url)
            let chat = try XCTUnwrap(current.mainContext.fetch(FetchDescriptor<Conversation>()).first)
            XCTAssertEqual(chat.title, "Before deleting")
            try PendingConversationDeletion.delete([chat], in: current.mainContext)
            XCTAssertThrowsError(try PendingSyncDeletions.flush(in: current, to: SyncTombstoneStore(fileURL: marksURL)))
        }
        let restarted = try migrate(url)
        XCTAssertEqual(try restarted.mainContext.fetchCount(FetchDescriptor<Conversation>()), 0)
        XCTAssertTrue(try PendingConversationDeletion.contains(id, in: restarted.mainContext))
        try FileManager.default.removeItem(at: folder)
        let marks = SyncTombstoneStore(fileURL: marksURL)
        _ = try BackupService.apply(remote, to: restarted.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil),
                                    tombstonePolicy: .enforce(marks))
        XCTAssertEqual(try restarted.mainContext.fetchCount(FetchDescriptor<Conversation>()), 0)
        XCTAssertFalse(try PendingConversationDeletion.contains(id, in: restarted.mainContext))
        XCTAssertNotNil(SyncTombstoneStore(fileURL: marksURL).latestDeletion(kind: .conversation, id: id))
        let bytes = try Data(contentsOf: marksURL)
        try Data("unreadable".utf8).write(to: marksURL)
        let unreadable = SyncTombstoneStore(fileURL: marksURL)
        XCTAssertThrowsError(try BackupService.apply(remote, to: restarted.mainContext, tombstonePolicy: .enforce(unreadable)))
        XCTAssertThrowsError(try BackupService.makeArchive(context: restarted.mainContext, tombstoneStore: unreadable))
        XCTAssertEqual(try restarted.mainContext.fetchCount(FetchDescriptor<Conversation>()), 0)
        try bytes.write(to: marksURL)
        XCTAssertEqual(try unreadable.allTombstones().map(\.id), [id])
        _ = try BackupService.apply(remote, to: restarted.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        XCTAssertEqual(try restarted.mainContext.fetch(FetchDescriptor<Conversation>()).map(\.id), [id])
    }

    func testV14PendingChatAndMemoryDeletionSurviveRestartAndPreventStaleMerge() throws {
        let url = try storeURL(useV11Archive: false)
        let id = UUID()
        let deletion = Date(timeIntervalSince1970: 1_800_000_000.125)
        let saved = try autoreleasepool {
            let old = try open(SchemaV14.self, at: url)
            let memory = HistoricalStoreModels.PersonalMemory()
            memory.id = id
            memory.content = "Remove this preference"
            memory.createdAt = deletion.addingTimeInterval(-10)
            memory.isEnabled = true
            old.mainContext.insert(memory)
            let mark = HistoricalStoreModels.PendingConversationDeletion()
            mark.conversationID = id
            mark.deletedAt = deletion
            old.mainContext.insert(mark)
            try old.mainContext.save()
            return PersonalMemory.Snapshot(id: id, content: memory.content, isEnabled: true, createdAt: memory.createdAt)
        }
        let remote = BackupService.DecodedBackup.full(BackupArchive(formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: deletion, appVersion: "", providers: [], presets: [], conversations: [], memories: [saved]))
        let marksURL = url.deletingLastPathComponent().appendingPathComponent("marks.json")
        let knowledge = PresetKnowledgeStore(fileURL: nil)
        _ = try knowledge.saveMemoryCollection(name: "Test", memoryIDs: [id])
        try FileManager.default.createDirectory(at: marksURL, withIntermediateDirectories: false)
        try autoreleasepool {
            let current = try migrate(url)
            let memory = try XCTUnwrap(current.mainContext.fetch(FetchDescriptor<PersonalMemory>()).first)
            try PendingMemoryDeletion.delete(memory, in: current.mainContext, at: deletion)
            let marks = SyncTombstoneStore(fileURL: marksURL)
            XCTAssertThrowsError(try PendingSyncDeletions.flush(in: current, to: marks, knowledgeStore: knowledge))
        }
        let restarted = try migrate(url)
        let context = restarted.mainContext
        let marks = SyncTombstoneStore(fileURL: marksURL)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PersonalMemory>()), 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<PendingMemoryDeletion>()).map(\.memoryID), [id])
        XCTAssertTrue(try PendingConversationDeletion.contains(id, in: context))
        XCTAssertThrowsError(try BackupService.apply(remote, to: context, knowledgeStore: knowledge, tombstonePolicy: .enforce(marks)))
        XCTAssertThrowsError(try BackupService.makeArchive(context: context, knowledgeStore: knowledge, tombstoneStore: marks))
        try FileManager.default.removeItem(at: marksURL)
        _ = try BackupService.apply(remote, to: context, knowledgeStore: knowledge, tombstonePolicy: .enforce(marks))
        let archive = try BackupService.makeArchive(context: context, knowledgeStore: knowledge, tombstoneStore: marks)
        XCTAssertTrue(archive.memories?.isEmpty ?? true)
        XCTAssertEqual(Set(archive.tombstones ?? []), [SyncTombstone(kind: .conversation, id: id, deletedAt: deletion),
                                                     SyncTombstone(kind: .memory, id: id, deletedAt: deletion)])
        XCTAssertEqual(try ModelContext(restarted).fetchCount(FetchDescriptor<PendingMemoryDeletion>()), 0)
        XCTAssertFalse(try PendingConversationDeletion.contains(id, in: ModelContext(restarted)))
        XCTAssertEqual(try knowledge.memoryCollections().first?.memoryIDs, [])
        XCTAssertEqual(SyncTombstoneStore(fileURL: marksURL).latestDeletion(kind: .memory, id: id), deletion)
    }

    func testIncomingMemoryDeletionRemainsPendingIfMarkerCannotBeWritten() throws {
        let url = try storeURL(useV11Archive: false)
        let marksURL = url.deletingLastPathComponent().appendingPathComponent("marks.json")
        let id = UUID()
        let deletedAt = Date(timeIntervalSince1970: 1_799_999_999)
        let deletion = SyncTombstone(kind: .memory, id: id, deletedAt: deletedAt)
        let backup = BackupService.DecodedBackup.full(BackupArchive(formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: deletedAt, appVersion: "", providers: [], presets: [], conversations: [], tombstones: [deletion]))
        let knowledge = PresetKnowledgeStore(fileURL: nil)
        try autoreleasepool {
            let current = try migrate(url)
            let context = current.mainContext
            context.insert(PersonalMemory(id: id, content: "Already deleted remotely", createdAt: deletedAt.addingTimeInterval(-5)))
            try context.save()
            let store = SyncTombstoneStore(fileURL: marksURL)
            XCTAssertTrue(try store.allTombstones().isEmpty)
            try FileManager.default.createDirectory(at: marksURL, withIntermediateDirectories: false)
            XCTAssertThrowsError(try BackupService.apply(backup, to: context, knowledgeStore: knowledge, tombstonePolicy: .enforce(store)))
        }
        let restarted = try migrate(url)
        XCTAssertEqual(try restarted.mainContext.fetchCount(FetchDescriptor<PersonalMemory>()), 0)
        XCTAssertEqual(try restarted.mainContext.fetch(FetchDescriptor<PendingMemoryDeletion>()).map(\.deletedAt), [deletedAt])
        try FileManager.default.removeItem(at: marksURL)
        let store = SyncTombstoneStore(fileURL: marksURL)
        let archive = try BackupService.makeArchive(context: restarted.mainContext, knowledgeStore: knowledge, tombstoneStore: store)
        XCTAssertEqual(archive.tombstones, [deletion])
        XCTAssertEqual(try ModelContext(restarted).fetchCount(FetchDescriptor<PendingMemoryDeletion>()), 0)
    }

    func testBothReleasedCASStoresRemainReadable() throws {
        for version: any VersionedSchema.Type in [FirstCASRelease.self, BoundCredentialRelease.self] {
            let directory = try TestStoreDirectory.make()
            let store = directory.appendingPathComponent("default.store")
            let id = UUID()
            let chapter = BookChapter(title: "CAS", text: "Existing chapter")
            do {
                let old = try open(version, at: store)
                let chat = HistoricalStoreModels.Conversation()
                chat.id = id
                chat.title = "CAS 会话"
                old.mainContext.insert(chat)
                let manifest = try BookChapterCASHelper.shardChapters([chapter], into: .shared)
                old.mainContext.insert(try BoundCredentialRelease.BookVolume(id: id, title: "CAS", manifest: manifest))
                try old.mainContext.save()
            }
            if version == BoundCredentialRelease.self {
                let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: store)
                XCTAssertEqual(metadata["NSStoreModelVersionChecksumKey"] as? String, "tnbK4bwTuz2gmaPonL1Wdnp6zryaTk3NLO3UM+hU2jU=")
            }
            let current = try migrate(store)
            XCTAssertEqual(try current.mainContext.fetch(FetchDescriptor<Conversation>()).map(\.id), [id])
            let book = try XCTUnwrap(current.mainContext.fetch(FetchDescriptor<BookVolume>()).first)
            XCTAssertEqual(book.id, id)
            XCTAssertEqual(try book.loadChapters(), [chapter])
        }
    }

    func testFailurePreservesManuscriptAndRetryCompletesFromBridge() throws {
        let url = try storeURL()
        let damaged = Data("not chapter JSON".utf8)
        let chapter = BookChapter(title: "原文", text: "保留")
        do {
            let old = try open(LegacySchemaV11.self, at: url)
            old.mainContext.insert(LegacySchemaV11.BookVolume(title: "书", chapterTitles: [chapter.title], manuscript: damaged))
            old.mainContext.insert(LegacySchemaV11.Conversation(title: "仍然可恢复"))
            try old.mainContext.save()
        }
        let currentSchema = Schema(versionedSchema: CurrentSchema.self)
        let readOnly = ModelConfiguration(schema: currentSchema, url: url, allowsSave: false, cloudKitDatabase: .none)
        XCTAssertThrowsError(try PersistenceController.open(schema: currentSchema, configuration: readOnly))
        let untouched = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: url)
        XCTAssertEqual(untouched[NSStoreModelVersionIdentifiersKey] as? [String], ["11.0.0"])
        XCTAssertThrowsError(try migrate(url)) { error in
            XCTAssertFalse(PersistenceController.shouldRebuildCorruptedStore(after: error, storeURL: url, isProtectedDataAvailable: true))
        }
        do {
            let bridge = try open(ManuscriptBridgeSchema.self, at: url)
            let book = try XCTUnwrap(bridge.mainContext.fetch(FetchDescriptor<ManuscriptBridgeSchema.BookVolume>()).first)
            XCTAssertEqual(book.manuscript, damaged)
            XCTAssertEqual(try bridge.mainContext.fetch(FetchDescriptor<HistoricalStoreModels.Conversation>()).first?.title, "仍然可恢复")
            book.manuscript = try JSONEncoder().encode([chapter])
            try bridge.mainContext.save()
        }
        let db = try migrate(url)
        XCTAssertEqual(try db.mainContext.fetch(FetchDescriptor<BookVolume>()).first?.loadChapters(), [chapter])
        XCTAssertEqual(try db.mainContext.fetch(FetchDescriptor<Conversation>()).first?.title, "仍然可恢复")
    }

    func testV11PreservesMessageTreeAndExternalAttachmentBytesAcrossReopen() throws {
        let url = try storeURL()
        let block = Data((0..<256).map(UInt8.init))
        var bytes = Data(capacity: 2 * 1024 * 1024)
        for _ in 0..<8192 { bytes.append(block) }
        let note = String(repeating: "旧附件的文字\n", count: 200)
        let attachment = MessageAttachment(kind: .document, fileName: "旧资料.bin", mimeType: "application/octet-stream",
                                          dataBase64: bytes.base64EncodedString(), extractedText: note, byteSize: bytes.count)
        // Different images catch migrations that accidentally reuse the original blob for an edit.
        func imageBytes(width: CGFloat, color: UIColor) -> Data {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let bounds = CGRect(x: 0, y: 0, width: width, height: 2)
            return UIGraphicsImageRenderer(bounds: bounds, format: format).pngData { renderer in
                color.setFill()
                renderer.fill(bounds)
            }
        }
        let png = imageBytes(width: 2, color: .red)
        let editedPNG = imageBytes(width: 3, color: .blue)
        let edit = EditedImage(parent: nil, instruction: "保留版本", png: editedPNG)
        let image = MessageAttachment(kind: .image, fileName: "图.png", mimeType: "image/png",
                                      dataBase64: png.base64EncodedString(), byteSize: png.count, editedVersions: [edit])
        let chapters = [BookChapter(title: "第一章", text: "旧书原文"), BookChapter(title: "第二章", text: String(repeating: "雨", count: 5000))]
        let bookData = try JSONEncoder().encode(chapters)
        let conversationID: UUID, questionID: UUID, answerID: UUID, otherID: UUID, bookID: UUID
        let presetIDs: Set<UUID>
        do {
            let source = try open(LegacySchemaV11.self, at: url)
            let context = source.mainContext
            let chat = LegacySchemaV11.Conversation(title: "旧会话")
            let other = LegacySchemaV11.Conversation(title: "旧会话")
            let question = LegacySchemaV11.ChatMessage(role: .user, content: "原问题", sortIndex: 0)
            let answer = LegacySchemaV11.ChatMessage(role: .assistant, content: "原回复", sortIndex: 1)
            question.conversation = chat
            answer.conversation = chat
            answer.parentMessageID = question.id
            chat.activeLeafMessageID = answer.id
            answer.reasoningContent = "原推理"
            answer.attachmentsData = try JSONEncoder().encode([attachment, image])
            var metadata = AssistanceMetadata()
            metadata.isBookmarked = true
            answer.assistanceMetadataData = try JSONEncoder().encode(metadata)
            let book = LegacySchemaV11.BookVolume(title: "旧书", chapterTitles: chapters.map(\.title), manuscript: bookData)
            context.insert(chat)
            context.insert(other)
            context.insert(question)
            context.insert(answer)
            context.insert(book)
            try context.save()
            conversationID = chat.id
            otherID = other.id
            questionID = question.id
            answerID = answer.id
            bookID = book.id
            presetIDs = Set(try context.fetch(FetchDescriptor<AssistantPreset>()).map(\.id))
        }
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: url)
        XCTAssertEqual(metadata["NSStoreModelVersionChecksumKey"] as? String, "Lb6R9p1ehMt+Jy0SvGVDiO2lX0kiPETjmwUMqEkca1A=")
        for _ in 0..<2 {
            let container = try migrate(url)
            let context = container.mainContext
            let chats = try context.fetch(FetchDescriptor<Conversation>())
            XCTAssertEqual(Set(chats.map(\.id)), [conversationID, otherID])
            let chat = try XCTUnwrap(chats.first { $0.id == conversationID })
            XCTAssertEqual(chat.title, "旧会话")
            XCTAssertEqual(chat.activeLeafMessageID, answerID)
            XCTAssertEqual(chat.messages.sorted { $0.sortIndex < $1.sortIndex }.map(\.id), [questionID, answerID])
            XCTAssertEqual(chat.messages.first { $0.id == questionID }?.content, "原问题")
            XCTAssertEqual(chat.messageCount, 2)
            XCTAssertEqual(chat.lastMessagePreview, "原回复")
            XCTAssertEqual(chat.bookmarkedCount, 1)
            XCTAssertEqual(chat.attachmentCount, 2)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<ChatMessage>()), 2)
            let answer = try XCTUnwrap(chat.messages.first { $0.id == answerID })
            XCTAssertEqual(answer.content, "原回复")
            XCTAssertEqual(answer.reasoningContent, "原推理")
            XCTAssertEqual(answer.parentMessageID, questionID)
            XCTAssertEqual(answer.attachmentCount, 2)
            XCTAssertEqual(answer.attachments.map(\.id), [attachment.id, image.id])
            let migrated = try XCTUnwrap(answer.attachments.first)
            XCTAssertEqual(migrated.id, attachment.id)
            XCTAssertEqual(migrated.fileName, attachment.fileName)
            XCTAssertEqual(migrated.mimeType, attachment.mimeType)
            XCTAssertEqual(migrated.byteSize, bytes.count)
            XCTAssertEqual(migrated.hydratedData(from: .shared), bytes)
            XCTAssertEqual(migrated.blobDigest, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
            XCTAssertEqual(migrated.hydratedExtractedText(from: .shared), note)
            let migratedImage = try XCTUnwrap(answer.attachments.last)
            let originalBytes = try XCTUnwrap(migratedImage.hydratedData(from: .shared))
            XCTAssertEqual(originalBytes, png)
            XCTAssertEqual(UIImage(data: originalBytes)?.preparingForDisplay()?.size, CGSize(width: 2, height: 2))
            let migratedEdit = try XCTUnwrap(migratedImage.editedVersions?.first)
            XCTAssertEqual(migratedEdit.id, edit.id)
            let editBytes = try XCTUnwrap(migratedEdit.hydratedPNG(from: .shared))
            XCTAssertEqual(editBytes, editedPNG)
            XCTAssertEqual(UIImage(data: editBytes)?.preparingForDisplay()?.size, CGSize(width: 3, height: 2))
            let book = try XCTUnwrap(context.fetch(FetchDescriptor<BookVolume>()).first)
            XCTAssertEqual(book.id, bookID)
            XCTAssertEqual(try book.loadChapters(), chapters)
            XCTAssertEqual(Set(try context.fetch(FetchDescriptor<AssistantPreset>()).map(\.id)), presetIDs)
        }
        let input = ProcessInfo.processInfo.environment["FUGUE_TEST_V11_ARCHIVE"] == nil ? "Generated V11" : "Copied V11 archive"
        let report = XCTAttachment(string: "\(input), \(presetIDs.count) preserved presets, 2 conversations, 2 messages, 2 attachments. Original payloads, edited image and book chapters matched on both opens.")
        report.name = "V11 migration comparison"
        report.lifetime = .keepAlways
        add(report)
    }
}
