import Foundation
import SwiftData

/// Committed in the same database transaction as the deletion. Only the ID and timestamp survive.
@Model
final class PendingConversationDeletion {
    @Attribute(.unique) var conversationID: UUID
    var deletedAt: Date

    init(conversationID: UUID, deletedAt: Date) {
        self.conversationID = conversationID
        self.deletedAt = deletedAt
    }

    @MainActor
    static func delete(_ chats: [Conversation], in context: ModelContext, at date: Date = Date()) throws {
        let durable = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        try context.transaction {
            for chat in chats {
                if durable { context.insert(PendingConversationDeletion(conversationID: chat.id, deletedAt: date)) }
                context.delete(chat)
            }
            try context.save()
        }
    }

    @MainActor
    static func contains(_ id: UUID, in context: ModelContext) throws -> Bool {
        guard context.container.schema.entitiesByName["PendingConversationDeletion"] != nil else { return false }
        var query = FetchDescriptor<PendingConversationDeletion>(predicate: #Predicate { $0.conversationID == id })
        query.fetchLimit = 1
        return try !context.fetch(query).isEmpty
    }

}

/// The outbox keeps deletion IDs and timestamps until the sync sidecar has been written.
@Model
final class PendingMemoryDeletion {
    @Attribute(.unique) var memoryID: UUID
    var deletedAt: Date

    init(memoryID: UUID, deletedAt: Date) {
        self.memoryID = memoryID
        self.deletedAt = deletedAt
    }

    @MainActor
    static func delete(_ memory: PersonalMemory, in context: ModelContext, at date: Date = Date()) throws {
        let durable = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        try context.transaction {
            if durable { context.insert(PendingMemoryDeletion(memoryID: memory.id, deletedAt: date)) }
            context.delete(memory)
            try context.save()
        }
    }
}

@Model
final class PendingSyncEntityDeletion {
    @Attribute(.unique) var key: String
    var kindRaw: String
    var entityID: UUID
    var deletedAt: Date

    init(kind: SyncEntityKind, id: UUID, deletedAt: Date) {
        self.key = "\(kind.rawValue):\(id.uuidString)"
        self.kindRaw = kind.rawValue
        self.entityID = id
        self.deletedAt = deletedAt
    }
}

@Model
final class PendingProviderActivation {
    @Attribute(.unique) var providerID: UUID
    var credentialID: UUID
    var providerUpdatedAt: Date
    var profileScope: String

    init(provider: ProviderConfig, profileScope: String) {
        providerID = provider.id
        credentialID = provider.credentialID
        providerUpdatedAt = provider.updatedAt
        self.profileScope = profileScope
    }

    @MainActor
    static func find(_ id: UUID, in context: ModelContext) throws -> PendingProviderActivation? {
        guard context.container.schema.entitiesByName["PendingProviderActivation"] != nil else { return nil }
        var query = FetchDescriptor<PendingProviderActivation>(predicate: #Predicate { $0.providerID == id })
        query.fetchLimit = 1
        return try context.fetch(query).first
    }
}

@MainActor
enum PendingSyncDeletions {
    static func stage(kind: SyncEntityKind, id: UUID, in context: ModelContext, at date: Date = .now) throws {
        guard !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return }
        guard context.container.schema.entitiesByName["PendingSyncEntityDeletion"] != nil else { throw BackupError.storageUnavailable }
        context.insert(PendingSyncEntityDeletion(kind: kind, id: id, deletedAt: date))
    }

    static func delete<T: PersistentModel>(_ entity: T, kind: SyncEntityKind, id: UUID, in context: ModelContext) throws {
        try context.transaction {
            try stage(kind: kind, id: id, in: context)
            context.delete(entity)
            try context.save()
        }
    }

    static func cancel(kind: SyncEntityKind, id: UUID, in context: ModelContext) throws {
        let key = "\(kind.rawValue):\(id.uuidString)"
        let query = FetchDescriptor<PendingSyncEntityDeletion>(predicate: #Predicate { $0.key == key })
        if let entry = try context.fetch(query).first { context.delete(entry) }
    }

    static func flush(in container: ModelContainer, to store: SyncTombstoneStore,
                      knowledgeStore: PresetKnowledgeStore = .shared) throws {
        let context = ModelContext(container)
        let conversations = container.schema.entitiesByName["PendingConversationDeletion"] == nil
            ? [] : try context.fetch(FetchDescriptor<PendingConversationDeletion>())
        let memories = container.schema.entitiesByName["PendingMemoryDeletion"] == nil
            ? [] : try context.fetch(FetchDescriptor<PendingMemoryDeletion>())
        let entities = container.schema.entitiesByName["PendingSyncEntityDeletion"] == nil
            ? [] : try context.fetch(FetchDescriptor<PendingSyncEntityDeletion>())
        guard !conversations.isEmpty || !memories.isEmpty || !entities.isEmpty else { return }
        let marks = try entities.map { entry in
            guard let kind = SyncEntityKind(rawValue: entry.kindRaw) else { throw BackupError.storageUnavailable }
            return SyncTombstone(kind: kind, id: entry.entityID, deletedAt: entry.deletedAt)
        }
        try store.persistDeletions(conversations.map {
            SyncTombstone(kind: .conversation, id: $0.conversationID, deletedAt: $0.deletedAt)
        } + memories.map {
            SyncTombstone(kind: .memory, id: $0.memoryID, deletedAt: $0.deletedAt)
        } + marks)
        try knowledgeStore.removeFromMemoryCollections(Set(memories.map(\.memoryID)))
        // A restart may have happened immediately after the original transaction.
        if store === SyncTombstoneStore.shared {
            WebDAVAutoSyncCoordinator.shared.markWorkspaceChanged(in: context)
        }
        for entry in conversations { context.delete(entry) }
        for entry in memories { context.delete(entry) }
        for entry in entities { context.delete(entry) }
        try context.save()
    }
}
