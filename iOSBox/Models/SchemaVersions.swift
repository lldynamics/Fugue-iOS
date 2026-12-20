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
        SchemaV13.models.filter { $0 != HistoricalStoreModels.BookVolume.self } + [BookVolume.self]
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
        typealias H = HistoricalStoreModels
        return [H.ProviderConfig.self, H.AssistantPreset.self, H.Conversation.self, H.ChatMessage.self,
                H.RequestRecord.self, H.PersonalMemory.self, H.BookVolume.self, H.PersonaProfile.self,
                H.ShelfReadingState.self, H.ReadingAnnotation.self, H.PracticeMeterRecord.self]
    }
}

enum SchemaV14: VersionedSchema {
    static let versionIdentifier = Schema.Version(14, 0, 0)
    static var models: [any PersistentModel.Type] { SchemaV13.models + [HistoricalStoreModels.PendingConversationDeletion.self] }
}

enum SchemaV15: VersionedSchema {
    static let versionIdentifier = Schema.Version(15, 0, 0)
    static var models: [any PersistentModel.Type] { SchemaV14.models + [HistoricalStoreModels.PendingMemoryDeletion.self] }
}

/// Frozen layout before local project and document storage.
enum SchemaV16: VersionedSchema {
    static let versionIdentifier = Schema.Version(16, 0, 0)
    static var models: [any PersistentModel.Type] {
        SchemaV15.models + [HistoricalStoreModels.PendingSyncEntityDeletion.self, HistoricalStoreModels.PendingProviderActivation.self]
    }
}

enum SchemaV17: VersionedSchema {
    static let versionIdentifier = Schema.Version(17, 0, 0)
    static var models: [any PersistentModel.Type] { SchemaV16.models + [HistoricalStoreModels.WorkspaceRecord.self] }
}

enum CurrentSchema: VersionedSchema {
    static let versionIdentifier = Schema.Version(19, 0, 0)
    static var coreModels: [any PersistentModel.Type] {
        [ProviderConfig.self, AssistantPreset.self, Conversation.self, ChatMessage.self,
         RequestRecord.self, PersonalMemory.self, BookVolume.self, PersonaProfile.self,
         ShelfReadingState.self, ReadingAnnotation.self, PracticeMeterRecord.self]
    }
    static var models: [any PersistentModel.Type] {
        coreModels + [PendingConversationDeletion.self, PendingMemoryDeletion.self,
                      PendingSyncEntityDeletion.self, PendingProviderActivation.self, WorkspaceRecord.self]
    }
}

enum StoreMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [SchemaV13.self, SchemaV14.self, SchemaV15.self, SchemaV16.self, SchemaV17.self, SchemaV18.self, CurrentSchema.self] }
    static var stages: [MigrationStage] {
        zip(schemas, schemas.dropFirst()).map { .lightweight(fromVersion: $0.0, toVersion: $0.1) }
    }
}

enum LegacyStoreMigration {
    enum Failure: Error {
        case unsupportedLayout, readOnlyStore, conversion(Error)
    }

    static func prepareIfNeeded(_ configuration: ModelConfiguration) throws -> (any SchemaMigrationPlan.Type)? {
        guard !configuration.isStoredInMemoryOnly, FileManager.default.fileExists(atPath: configuration.url.path) else { return StoreMigrationPlan.self }
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: configuration.url)
        let versions = metadata[NSStoreModelVersionIdentifiersKey] as? [String]
        if let versions, versions.count == 1, StoreMigrationPlan.schemas.contains(where: { $0.versionIdentifier.description == versions[0] }) {
            return StoreMigrationPlan.self
        }
        if versions == ["1.0.0"],
           let entities = metadata[NSStoreModelVersionHashesKey] as? [String: Data],
           entities["BookVolume"] != nil, entities["PracticeMeterRecord"] != nil {
            // Both CAS releases used 1.0.0. The original four-entity V1 had no books.
            return nil
        }
        let manuscriptVersions = ["9.0.0", "10.0.0", "11.0.0", ManuscriptBridgeSchema.versionIdentifier.description]
        guard let versions, versions.count == 1, manuscriptVersions.contains(versions[0]) else {
            throw Failure.unsupportedLayout
        }
        guard configuration.allowsSave else { throw Failure.readOnlyStore }
        do {
            try Data().write(to: summaryMarker(for: configuration.url), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try autoreleasepool { try convert(using: configuration) }
            return nil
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
        try context.enumerate(FetchDescriptor<HistoricalStoreModels.ChatMessage>(), batchSize: 32, allowEscapingMutations: true) { message in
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
    }

    private static func summaryMarker(for store: URL) -> URL { store.appendingPathExtension("rebuild-summaries") }

    /// Every saved batch is its own checkpoint, including after an interrupted bridge migration.
    /// Never rewrite the original metadata or advance the conversation's modification date.
    static func populateBookmarkDates(in container: ModelContainer) throws {
        var missing = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.isBookmarked && !$0.isContextDivider && $0.bookmarkSortDate == nil })
        missing.fetchLimit = 128
        missing.includePendingChanges = false
        while try autoreleasepool(invoking: {
            let context = ModelContext(container)
            let batch = try context.fetch(missing)
            for row in batch { row.bookmarkSortDate = row.effectiveBookmarkDate }
            if !batch.isEmpty { try context.save() }
            return batch.count == missing.fetchLimit
        }) {}
    }

    /// Use live conversation logic after the manuscript conversion has committed. The
    /// marker makes a failure between opening the latest model and rebuilding resumable.
    static func completeIfNeeded(in container: ModelContainer, configuration: ModelConfiguration) throws {
        guard !configuration.isStoredInMemoryOnly else { return }
        if configuration.allowsSave { try populateBookmarkDates(in: container) }
        let marker = summaryMarker(for: configuration.url)
        do { _ = try marker.resourceValues(forKeys: [.isRegularFileKey]) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return }
        let context = ModelContext(container)
        try context.enumerate(FetchDescriptor<Conversation>(), batchSize: 32, allowEscapingMutations: true) {
            $0.recomputeSummary()
        }
        try context.save()
        try FileManager.default.removeItem(at: marker)
    }
}
