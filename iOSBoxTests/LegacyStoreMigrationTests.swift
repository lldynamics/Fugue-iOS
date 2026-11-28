import CoreData
import CryptoKit
import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class LegacyStoreMigrationTests: XCTestCase {
    private func storeURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        // For verification against a device archive, copy the SQLite sidecars and external storage as a unit.
        if let archive = ProcessInfo.processInfo.environment["FUGUE_TEST_V11_ARCHIVE"] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: archive), to: directory)
        } else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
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

    enum BoundCredentialRelease: VersionedSchema {
        static let versionIdentifier = Schema.Version(1, 0, 0)
        static var models: [any PersistentModel.Type] {
            CurrentSchema.models.filter { $0 != iOSBox.BookVolume.self } + [BookVolume.self]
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
            BoundCredentialRelease.models.filter { $0 != ProviderConfig.self } + [LegacySchemaV11.ProviderConfig.self]
        }
    }

    func testBothReleasedCASStoresRemainReadable() throws {
        for version: any VersionedSchema.Type in [FirstCASRelease.self, BoundCredentialRelease.self] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = directory.appendingPathComponent("default.store")
            let id = UUID()
            let chapter = BookChapter(title: "CAS", text: "Existing chapter")
            do {
                let old = try open(version, at: store)
                old.mainContext.insert(Conversation(id: id, title: "CAS 会话"))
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
            XCTAssertEqual(try bridge.mainContext.fetch(FetchDescriptor<Conversation>()).first?.title, "仍然可恢复")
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
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8e0AAAAASUVORK5CYII="))
        let edit = EditedImage(parent: nil, instruction: "保留版本", png: png)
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
            XCTAssertEqual(migratedImage.hydratedData(from: .shared), png)
            let migratedEdit = try XCTUnwrap(migratedImage.editedVersions?.first)
            XCTAssertEqual(migratedEdit.id, edit.id)
            XCTAssertEqual(migratedEdit.hydratedPNG(from: .shared), png)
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
