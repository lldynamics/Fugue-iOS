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
            // V16 projects existed only on their members. Preserve the latest settings,
            // never the deleted messages, in the same transaction as a local deletion.
            if context.container.schema.entitiesByName["WorkspaceRecord"] != nil {
                for project in ChatProject.profiles(in: chats) {
                    if let record = try WorkspaceRecord.find(project.id, in: context) {
                        guard let local = record.project else { throw ChatMaterial.Failure.changed }
                        if ChatProject.merged(local, project) != local {
                            record.data = try JSONEncoder().encode(project)
                            record.updated = .now
                        }
                    } else {
                        let data = try JSONEncoder().encode(project)
                        context.insert(WorkspaceRecord(id: project.id, kind: .project, data: data))
                    }
                }
            }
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
        try stageEvents([PendingSyncEntityDeletion(kind: kind, id: id, deletedAt: date)], in: context)
    }

    private static func stageEvents(_ events: [PendingSyncEntityDeletion], in context: ModelContext) throws {
        guard !events.isEmpty, !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return }
        guard context.container.schema.entitiesByName["PendingSyncEntityDeletion"] != nil else { throw BackupError.storageUnavailable }
        var known = [String: PendingSyncEntityDeletion]()
        if events.count == 1 {
            let key = events[0].key
            let query = FetchDescriptor<PendingSyncEntityDeletion>(predicate: #Predicate { $0.key == key })
            known[key] = try context.fetch(query).first
        } else {
            for row in try context.fetch(FetchDescriptor<PendingSyncEntityDeletion>()) { known[row.key] = row }
        }
        for event in events {
            if let row = known[event.key] {
                guard event.deletedAt >= row.deletedAt else { continue }
                row.kindRaw = event.kindRaw
                row.deletedAt = event.deletedAt
            } else {
                context.insert(event)
                known[event.key] = event
            }
        }
    }

    static func stageRestorations(_ items: [(SyncEntityKind, UUID)], in context: ModelContext, at date: Date = .now) throws {
        try stageEvents(items.map { kind, id in
            let entry = PendingSyncEntityDeletion(kind: kind, id: id, deletedAt: date)
            entry.kindRaw = "restore/" + kind.rawValue
            return entry
        }, in: context)
    }

    static func stagePeerRestorations(_ events: [SyncRestoration], in context: ModelContext) throws {
        try stageEvents(events.map { event in
            let entry = PendingSyncEntityDeletion(kind: event.kind, id: event.id, deletedAt: event.restoredAt)
            entry.kindRaw = "peerRestore/" + event.kind.rawValue
            return entry
        }, in: context)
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
                      knowledgeStore: PresetKnowledgeStore = .shared,
                      markWorkspaceDirty: Bool = true) throws {
        let context = ModelContext(container)
        let conversations = container.schema.entitiesByName["PendingConversationDeletion"] == nil
            ? [] : try context.fetch(FetchDescriptor<PendingConversationDeletion>())
        let memories = container.schema.entitiesByName["PendingMemoryDeletion"] == nil
            ? [] : try context.fetch(FetchDescriptor<PendingMemoryDeletion>())
        let entities = container.schema.entitiesByName["PendingSyncEntityDeletion"] == nil
            ? [] : try context.fetch(FetchDescriptor<PendingSyncEntityDeletion>())
        guard !conversations.isEmpty || !memories.isEmpty || !entities.isEmpty else { return }
        var marks = conversations.map {
            SyncTombstone(kind: .conversation, id: $0.conversationID, deletedAt: $0.deletedAt)
        } + memories.map {
            SyncTombstone(kind: .memory, id: $0.memoryID, deletedAt: $0.deletedAt)
        }
        var restorations: [SyncTombstone] = []
        var peerRestorations: [SyncRestoration] = []
        for entry in entities {
            if entry.kindRaw.hasPrefix("peerRestore/") {
                guard let kind = SyncEntityKind(rawValue: String(entry.kindRaw.dropFirst("peerRestore/".count))) else {
                    throw BackupError.storageUnavailable
                }
                peerRestorations.append(.init(key: .init(kind: kind, id: entry.entityID), at: entry.deletedAt))
                continue
            }
            let restoring = entry.kindRaw.hasPrefix("restore/")
            let kindName = restoring ? String(entry.kindRaw.dropFirst("restore/".count)) : entry.kindRaw
            guard let kind = SyncEntityKind(rawValue: kindName) else { throw BackupError.storageUnavailable }
            let mark = SyncTombstone(kind: kind, id: entry.entityID, deletedAt: entry.deletedAt)
            if restoring { restorations.append(mark) } else { marks.append(mark) }
        }
        if !marks.isEmpty { try store.persistDeletions(marks) }
        try store.mergeRestorations(peerRestorations)
        let latestDeletes = Dictionary(marks.map { ($0.key, $0.deletedAt) }, uniquingKeysWith: max)
        let effectiveRestores = restorations.filter { $0.deletedAt > (latestDeletes[$0.key] ?? .distantPast) }
        for (date, batch) in Dictionary(grouping: effectiveRestores, by: \.deletedAt) {
            let items = batch.map { ($0.kind, $0.id) }
            try store.recordRestorations(items, now: date)
            try store.removeTombstones(items)
        }
        try knowledgeStore.removeFromMemoryCollections(Set(memories.map(\.memoryID)))
        // A restart may have happened immediately after the original transaction.
        if markWorkspaceDirty && store === SyncTombstoneStore.shared {
            CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
        }
        for entry in conversations { context.delete(entry) }
        for entry in memories { context.delete(entry) }
        for entry in entities { context.delete(entry) }
        try context.save()
    }
}
