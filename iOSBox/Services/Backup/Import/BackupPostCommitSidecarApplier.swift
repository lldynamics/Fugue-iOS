import Foundation
import FugueCore
import FuguePersistence
import SwiftData

/// Staged sidecar mutations accumulated inside the SwiftData import transaction and applied
/// strictly after commit succeeds (so rollbacks never leave external stores inconsistent).
struct BackupPostCommitSidecarUpdates {
    var cachePrices: [UUID: CachePriceSnapshotStore.Pair] = [:]
    var presetKnowledgeBindings: [UUID: [UUID]] = [:]
    var presetMemoryBindings: [UUID: [UUID]] = [:]
    var updatedPresetKnowledgeBindings: [UUID: [UUID]] = [:]
    var updatedPresetMemoryBindings: [UUID: Set<UUID>?] = [:]
    var deletedConversationIDs: [UUID] = []
    var clearedHistoryIDs: [UUID] = []
    var removedBookmarks: [(UUID, UUID)] = []
    var deletedBookIDs: [UUID] = []
    var originalPDFs: [UUID: String] = [:]
    var restoredBookDigests = Set<String>()
    var deletedPresetIDs: [UUID] = []
    var deletedMemoryIDs: [UUID] = []
    var deletedSyncEntities = Set<SyncTombstoneKey>()
    var survivingMemoryIDs = Set<UUID>()
    var deletedKeychainAccounts: [String] = []
    var incomingTombstones: [SyncTombstone] = []
    var incomingRestorations: [SyncRestoration] = []
    var clearedTombstones: [SyncTombstoneKey] = []
    var mergedTombstoneMap: [SyncTombstoneKey: Date] = [:]
    var manuallyRestoredItems: [(SyncEntityKind, UUID)] = []
}

@MainActor
enum BackupPostCommitSidecarApplier {
    static func stageDeletionsInTransaction(
        _ sidecars: BackupPostCommitSidecarUpdates,
        in context: ModelContext,
        isPersistent: Bool
    ) throws {
        if isPersistent {
            try PendingSyncDeletions.stagePeerRestorations(sidecars.incomingRestorations, in: context)
            for id in sidecars.deletedConversationIDs {
                if let date = sidecars.mergedTombstoneMap[SyncTombstoneKey(kind: .conversation, id: id)] {
                    context.insert(PendingConversationDeletion(conversationID: id, deletedAt: date))
                }
            }
            for id in sidecars.deletedMemoryIDs {
                if let date = sidecars.mergedTombstoneMap[SyncTombstoneKey(kind: .memory, id: id)] {
                    context.insert(PendingMemoryDeletion(memoryID: id, deletedAt: date))
                }
            }
            let reintroduced = Set(sidecars.clearedTombstones)
            for key in sidecars.deletedSyncEntities.subtracting(reintroduced) {
                if let date = sidecars.mergedTombstoneMap[key] {
                    try PendingSyncDeletions.stage(kind: key.kind, id: key.id, in: context, at: date)
                }
            }
        }
        try LedgerPriceRecovery.stage(sidecars.cachePrices, in: context)
    }

    static func applyAfterCommit(
        sidecars: BackupPostCommitSidecarUpdates,
        backup: BackupDecodedArchive,
        summary: inout ImportSummary,
        context: ModelContext,
        isPersistent: Bool,
        knowledgeStore: PresetKnowledgeStore,
        tombstonePolicy: SyncTombstonePolicy,
        friendMemoryStore: FriendMemoryStore?,
        profileScope: String,
        incomingProfileBase: SyncProfileBaseline?,
        staging: BackupBlobStaging?
    ) throws {
        // Publish immutable originals only for books whose import committed.
        let store = staging?.store ?? CASBlobStore.shared
        for (id, digest) in sidecars.originalPDFs {
            do {
                guard let data = store.loadData(forDigest: digest, maximumBytes: BookImporter.maximumFileBytes) else {
                    throw BackupError.unrecognizedFormat
                }
                try BookPDFSourceStore.shared.save(pdfData: data, for: id)
            } catch {
                summary.originalPDFWriteFailed = true
            }
        }

        if !sidecars.cachePrices.isEmpty { try? LedgerPriceRecovery.publish(in: context.container, notify: false) }
        if summary.requests > 0 || !sidecars.cachePrices.isEmpty {
            NotificationCenter.default.post(name: .fugueLedgerPricesCommitted, object: context.container)
        }
        if case .full(let archive) = backup {
            let deletedPresets = Set(sidecars.deletedPresetIDs)
            let survivingPresetIDs = archive.presets.map(\.id).filter { !deletedPresets.contains($0) }
            do {
                for (presetID, volumes) in sidecars.updatedPresetKnowledgeBindings {
                    let memories = sidecars.updatedPresetMemoryBindings[presetID] ?? nil
                    try knowledgeStore.setBindings(volumes: volumes, memories: memories, for: presetID) {}
                }
                try knowledgeStore.restoreNewBindings(
                    sidecars.presetKnowledgeBindings, memories: sidecars.presetMemoryBindings,
                    retrying: Array(Set(survivingPresetIDs).union(sidecars.presetKnowledgeBindings.keys))
                )
            } catch { summary.knowledgeRestoreFailed = true }
            do {
                if !isPersistent { try knowledgeStore.removeFromMemoryCollections(Set(sidecars.deletedMemoryIDs)) }
                if case .ignore = tombstonePolicy {
                    summary.memoryCollections = try knowledgeStore.restoreMemoryCollections(
                        archive.memoryCollections ?? [], survivingIDs: sidecars.survivingMemoryIDs
                    )
                }
            } catch { summary.memoryCollectionWriteFailed = true }
        }
        for presetID in sidecars.deletedPresetIDs {
            try? knowledgeStore.setBindings(volumes: [], memories: nil, for: presetID) {}
        }
        if isPersistent {
            for (chat, message) in sidecars.removedBookmarks {
                SpotlightIndexService.shared.removeMessage(conversationID: chat, messageID: message)
            }
        }
        for bookID in sidecars.deletedBookIDs {
            try? knowledgeStore.removeVolume(bookID)
            guard isPersistent else { continue }
            BackgroundPDFOCRQueue.shared.cancel(bookID: bookID, in: context.container)
            BookPDFSourceStore.shared.remove(volumeID: bookID)
            Task { await KnowledgeRuntime.shared.invalidateBook(bookID, removeFromPersistentIndex: true) }
        }
        for id in sidecars.clearedHistoryIDs where isPersistent {
            RollingContextSummaryStore.shared.remove(for: id)
            SpotlightIndexService.shared.removeConversation(id: id)
            LiveActivityCoordinator.shared.dismissForDeletion(id)
        }
        for convID in sidecars.deletedConversationIDs where isPersistent {
            try? ChatDraftStore.shared.remove(convID)
            SpotlightIndexService.shared.removeConversation(id: convID)
            LiveActivityCoordinator.shared.dismissForDeletion(convID)
            RollingContextSummaryStore.shared.remove(for: convID)
            Task { await SearchIndexRuntime.shared.removeConversation(convID) }
        }
        for account in sidecars.deletedKeychainAccounts where isPersistent { KeychainService.shared.deleteSecret(account: account) }
        if case .full(let archive) = backup {
            if isPersistent {
                if let incomingEnglish = archive.englishCoach {
                    do { try CoachRuntime.shared.mergeImported(incomingEnglish) }
                    catch { summary.englishCoachWriteFailed = true }
                }
                if let incoming = archive.blindCases, !incoming.isEmpty { try? LegacyModelEvaluations.mergeImported(incoming) }
                if let incoming = archive.capabilityProbes, !incoming.isEmpty { CapabilityProbe.mergeImported(incoming) }
                if let incoming = archive.mcpServers, !incoming.isEmpty {
                    MCPServerStore.shared.mergeImported(incoming)
                    if MCPServerStore.shared.persistenceError != nil {
                        summary.credentialConflicts.append("MCP")
                        summary.failedCredentialWrites += 1
                    }
                }
            }
            if let targetFriendStore = friendMemoryStore ?? (isPersistent ? FriendMemoryStore.shared : nil) {
                let enforcing: Bool
                if case .enforce = tombstonePolicy { enforcing = true } else { enforcing = false }
                let clearedSet = Set(sidecars.clearedTombstones)
                var deletedPersonaIDs = Set<UUID>()
                var deletedBookIDs = Set(sidecars.deletedBookIDs)
                for key in sidecars.mergedTombstoneMap.keys where !clearedSet.contains(key) {
                    if key.kind == .personaProfile { deletedPersonaIDs.insert(key.id) }
                    else if key.kind == .book { deletedBookIDs.insert(key.id) }
                }
                if archive.friendMemories != nil || (enforcing && (!deletedPersonaIDs.isEmpty || !deletedBookIDs.isEmpty)) {
                    do {
                        try targetFriendStore.mergeImported(
                            archive.friendMemories ?? FriendMemoryStore.PersistedState(),
                            deletedPersonaIDs: deletedPersonaIDs, deletedBookIDs: deletedBookIDs, enforcingTombstones: enforcing
                        )
                    } catch { summary.friendMemoryWriteFailed = true }
                }
            }
        }

        switch tombstonePolicy {
        case .enforce(let tombstoneStore):
            if !isPersistent {
                try tombstoneStore.mergeRestorations(sidecars.incomingRestorations)
            } else if !sidecars.deletedMemoryIDs.isEmpty || !sidecars.deletedConversationIDs.isEmpty
                        || !sidecars.deletedSyncEntities.isEmpty || !sidecars.incomingRestorations.isEmpty {
                try PendingSyncDeletions.flush(in: context.container, to: tombstoneStore, knowledgeStore: knowledgeStore, markWorkspaceDirty: false)
            }
            try tombstoneStore.merge(sidecars.incomingTombstones, removing: sidecars.clearedTombstones)
            if let incomingProfileBase {
                guard !summary.knowledgeRestoreFailed else { throw BackupError.storageUnavailable }
                if !summary.originalPDFWriteFailed && summary.failedCredentialWrites == 0
                    && !summary.englishCoachWriteFailed && !summary.friendMemoryWriteFailed {
                    try tombstoneStore.profileBaselines.record(incomingProfileBase, scope: profileScope)
                }
            }
        case .ignore:
            if isPersistent && !sidecars.manuallyRestoredItems.isEmpty {
                try PendingSyncDeletions.flush(in: context.container, to: .shared, knowledgeStore: knowledgeStore)
            }
        }
    }
}
