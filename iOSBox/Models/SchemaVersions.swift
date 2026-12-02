import CoreData
import Foundation
import FugueCore
import FuguePersistence
import SwiftData

/// V9–V11 used an externally stored manuscript. Keep it readable while generating
/// the new manifest so an interrupted conversion can be retried from the same bytes.
enum ManuscriptBridgeSchema: VersionedSchema {
    static let versionIdentifier = Schema.Version(12, 0, 0)
    static var models: [any PersistentModel.Type] {
        SchemaV13.models.filter { $0 != iOSBox.BookVolume.self } + [BookVolume.self]
    }

    @Model final class BookVolume {
        @Attribute(.unique) var id: UUID
        var title: String
        var chapterTitles: [String]
        var importedAt: Date
        var manuscriptByteCount: Int?
        @Attribute(.externalStorage) var manuscript: Data
        @Attribute(.externalStorage) var chapterManifestData: Data?

        init(id: UUID, title: String, chapterTitles: [String], importedAt: Date, manuscript: Data) {
            self.id = id
            self.title = title
            self.chapterTitles = chapterTitles
            self.importedAt = importedAt
            self.manuscript = manuscript
        }
    }
}

enum SchemaV13: VersionedSchema {
    static let versionIdentifier = Schema.Version(13, 0, 0)
    static var models: [any PersistentModel.Type] {
        [ProviderConfig.self, AssistantPreset.self, Conversation.self, ChatMessage.self,
         RequestRecord.self, PersonalMemory.self, BookVolume.self, PersonaProfile.self,
         ShelfReadingState.self, ReadingAnnotation.self, PracticeMeterRecord.self]
    }
}

enum SchemaV14: VersionedSchema {
    static let versionIdentifier = Schema.Version(14, 0, 0)
    static var models: [any PersistentModel.Type] { SchemaV13.models + [PendingConversationDeletion.self] }
}

enum SchemaV15: VersionedSchema {
    static let versionIdentifier = Schema.Version(15, 0, 0)
    static var models: [any PersistentModel.Type] { SchemaV14.models + [PendingMemoryDeletion.self] }
}

enum CurrentSchema: VersionedSchema {
    static let versionIdentifier = Schema.Version(16, 0, 0)
    static var models: [any PersistentModel.Type] { SchemaV15.models + [PendingSyncEntityDeletion.self, PendingProviderActivation.self] }
}

enum LegacyStoreMigration {
    enum Failure: Error {
        case unsupportedLayout, readOnlyStore, conversion(Error)
    }

    static func prepareIfNeeded(_ configuration: ModelConfiguration) throws {
        guard !configuration.isStoredInMemoryOnly, FileManager.default.fileExists(atPath: configuration.url.path) else { return }
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: configuration.url)
        let versions = metadata[NSStoreModelVersionIdentifiersKey] as? [String]
        if versions == [CurrentSchema.versionIdentifier.description] ||
            versions == [SchemaV15.versionIdentifier.description] ||
            versions == [SchemaV14.versionIdentifier.description] || versions == [SchemaV13.versionIdentifier.description] { return }
        if versions == ["1.0.0"],
           let entities = metadata[NSStoreModelVersionHashesKey] as? [String: Data],
           entities["BookVolume"] != nil, entities["PracticeMeterRecord"] != nil {
            // Both CAS releases used 1.0.0. The original four-entity V1 had no books.
            return
        }
        let manuscriptVersions = ["9.0.0", "10.0.0", "11.0.0", ManuscriptBridgeSchema.versionIdentifier.description]
        guard let versions, versions.count == 1, manuscriptVersions.contains(versions[0]) else {
            throw Failure.unsupportedLayout
        }
        guard configuration.allowsSave else { throw Failure.readOnlyStore }
        do {
            try autoreleasepool { try convert(using: configuration) }
        } catch {
            throw Failure.conversion(error)
        }
    }

    private static func convert(using configuration: ModelConfiguration) throws {
        let bridge = Schema(versionedSchema: ManuscriptBridgeSchema.self)
        let config = ModelConfiguration(schema: bridge, url: configuration.url, cloudKitDatabase: .none)
        let container = try ModelContainer(for: bridge, configurations: config)
        let context = ModelContext(container)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        try context.enumerate(FetchDescriptor<ManuscriptBridgeSchema.BookVolume>(), batchSize: 1, allowEscapingMutations: true) { book in
            let chapters = try decoder.decode([BookChapter].self, from: book.manuscript)
            let manifest = try BookChapterCASHelper.shardChapters(chapters, into: .shared)
            book.chapterManifestData = try encoder.encode(manifest)
            try context.save()
        }
        var processedMessages = 0
        try context.enumerate(FetchDescriptor<ChatMessage>(), batchSize: 32, allowEscapingMutations: true) { message in
            if !message.attachmentsData.isEmpty {
                let attachments = try decoder.decode([MessageAttachment].self, from: message.attachmentsData)
                let references = try attachments.map { try $0.externalized(into: .shared) }
                if references != attachments { message.attachmentsData = try encoder.encode(references) }
                message.attachmentCount = references.count
            }
            if let raw = message.assistanceMetadataData, !raw.isEmpty {
                let metadata = try decoder.decode(AssistanceMetadata.self, from: raw)
                message.isBookmarked = metadata.isBookmarked
                message.isContextDivider = metadata.isContextDivider
            }
            processedMessages += 1
            if processedMessages.isMultiple(of: 32) { try context.save() }
        }
        try context.save()
        try context.enumerate(FetchDescriptor<Conversation>(), batchSize: 32, allowEscapingMutations: true) {
            $0.recomputeSummary()
        }
        try context.save()
    }
}
