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
    private var repairDelay = 1
    private var retry: Task<Void, Never>?

    private func repaired() {
        retry?.cancel()
        retry = nil
        needsRepair = false
        repairDelay = 1
    }

    private func scheduleRepair() {
        needsRepair = true
        guard retry == nil else { return }
        let delay = repairDelay
        repairDelay = min(60, delay * 2)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.retryRepair()
        }
    }

    private func retryRepair() async {
        retry = nil
        if needsRepair { await coalescer.scheduleFullRebuild() }
    }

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
        if overrideIndex.hasPublishedSnapshotDuringRebuild { return }
        await attach(container: container)
        let isInMemory = container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        let ready = await overrideIndex.stateValue(forKey: Self.bootstrapStateKey) == "1"
        let canRead = ready ? true : try await overrideIndex.hasIndexedDocuments()
        if !isInMemory, canRead, index === overrideIndex, needsRepair || !ready {
            await coalescer.scheduleFullRebuild()
            return
        }
        await coalescer.flushNow(allowReadsDuringRebuild: canRead)
        let stillNeedsBootstrap = ready ? false : await overrideIndex.stateValue(forKey: Self.bootstrapStateKey) != "1"
        if isInMemory || needsRepair || stillNeedsBootstrap {
            let driver = SearchModelDriver(modelContainer: container)
            try await driver.fullSync(into: overrideIndex, includeConversations: true, includeBooks: true,
                                      force: needsRepair, readyKey: isInMemory ? nil : Self.bootstrapStateKey)
            repaired()
        }
    }

    func process(batch: SearchIndexerBatch, index: SearchIndexRuntime) async {
        guard let container else { return }
        let driver = SearchModelDriver(modelContainer: container)
        do {
            if batch.fullRebuild || needsRepair {
                guard retry == nil else { return } // The next full pass reads all committed changes.
                try await driver.fullSync(into: index, includeConversations: true, includeBooks: true,
                                          force: needsRepair, readyKey: Self.bootstrapStateKey)
                repaired()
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
            scheduleRepair()
            try? await index.setStateValue("0", forKey: Self.bootstrapStateKey)
        }
    }
}
