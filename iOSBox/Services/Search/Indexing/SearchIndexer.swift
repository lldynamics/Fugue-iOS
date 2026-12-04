import Foundation
import FuguePersistence
import SwiftData

/// Event-driven write-behind coordinator keeping the Contentless-Delete FTS5 index fresh
/// without keystroke-time full-database scans.
actor SearchIndexer {
    static let bootstrapStateKey = "bootstrapped_v4"
    static let shared = SearchIndexer()

    private let coalescer = SearchIndexerCoalescer(debounceDuration: .milliseconds(200))
    private let index: SearchIndexRuntime
    private var container: ModelContainer?
    private var needsRepair = false
    private var handlerConfigured = false

    init(index: SearchIndexRuntime = .shared) {
        self.index = index
    }

    func attach(container: ModelContainer) async {
        self.container = container
        guard !handlerConfigured else { return }
        handlerConfigured = true
        let targetIndex = self.index
        await coalescer.setHandler { [weak self] batch in
            await self?.process(batch: batch, index: targetIndex)
        }
    }

    nonisolated func markConversationDirty(_ id: UUID, in container: ModelContainer? = nil) {
        Task {
            if let container {
                await self.attach(container: container)
            }
            await self.coalescer.markConversationDirty(id)
        }
    }

    nonisolated func markMessagesChanged(_ ids: Set<UUID>, conversationID: UUID, in container: ModelContainer) {
        Task {
            await self.attach(container: container)
            await self.coalescer.markMessagesChanged(ids, conversationID: conversationID)
        }
    }

    nonisolated func markConversationRemoved(_ id: UUID) {
        Task {
            await self.coalescer.markConversationRemoved(id)
        }
    }

    nonisolated func markBookDirty(_ id: UUID, in container: ModelContainer? = nil) {
        Task {
            if let container {
                await self.attach(container: container)
            }
            await self.coalescer.markBookDirty(id)
        }
    }

    nonisolated func markBookRemoved(_ id: UUID) {
        Task {
            await self.coalescer.markBookRemoved(id)
        }
    }

    nonisolated func scheduleRebuild(in container: ModelContainer) {
        Task {
            await self.attach(container: container)
            await self.coalescer.scheduleFullRebuild()
        }
    }

    func flushNow(in container: ModelContainer) async {
        await attach(container: container)
        await coalescer.flushNow()
    }

    func ensureReadyForSearch(
        in container: ModelContainer,
        index overrideIndex: SearchIndexRuntime
    ) async throws {
        await attach(container: container)
        await coalescer.flushNow()
        let isInMemory = container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        if isInMemory {
            // In-memory unit test containers often insert/mutate SwiftData objects directly without going
            // through write-behind events, whereas persistent containers use write-behind incremental sync.
            let driver = SearchModelDriver(modelContainer: container)
            try await driver.fullSync(into: overrideIndex, includeConversations: true, includeBooks: true)
            return
        }
        let state = await overrideIndex.stateValue(forKey: Self.bootstrapStateKey)
        if needsRepair || state != "1" {
            let driver = SearchModelDriver(modelContainer: container)
            if needsRepair { try await overrideIndex.resetGlobalSearchTables() }
            try await driver.fullSync(into: overrideIndex, includeConversations: true, includeBooks: true)
            try await overrideIndex.setStateValue("1", forKey: Self.bootstrapStateKey)
            needsRepair = false
        }
    }

    func process(batch: SearchIndexerBatch, index: SearchIndexRuntime) async {
        guard let container else { return }
        let driver = SearchModelDriver(modelContainer: container)
        do {
            if batch.fullRebuild || needsRepair {
                try await index.setStateValue("0", forKey: Self.bootstrapStateKey)
                try await index.resetGlobalSearchTables()
                try await driver.fullSync(into: index, includeConversations: true, includeBooks: true)
                try await index.setStateValue("1", forKey: Self.bootstrapStateKey)
                needsRepair = false
                return
            }
            for id in batch.removedConversations { try await index.removeIndexedConversation(id) }
            for id in batch.removedBooks { try await index.removeIndexedBook(id) }
            for id in batch.dirtyConversations { try await driver.extractAndIndexConversation(id: id, into: index) }
            for (conversationID, ids) in batch.changedMessages {
                try await driver.indexChangedMessages(ids, conversationID: conversationID, into: index)
            }
            for id in batch.dirtyBooks { try await driver.extractAndIndexBook(id: id, into: index) }
        } catch {
            needsRepair = true
            try? await index.setStateValue("0", forKey: Self.bootstrapStateKey)
        }
    }
}
