import Foundation
import FugueCore
import SwiftData

/// Transactional SwiftData backup import engine coordinating pre-mutation validation, tombstone
/// enforcement, entity merges, CAS blob staging commits, and post-commit sidecar propagation.
@MainActor
enum BackupImportCoordinator {
    @discardableResult
    static func apply(
        _ backup: BackupDecodedArchive,
        to context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstonePolicy: SyncTombstonePolicy = .ignore,
        friendMemoryStore: FriendMemoryStore? = nil,
        profileScope: String = "default",
        staging: BackupBlobStaging? = nil,
        stagedDrafts: [UUID: ChatDraft]? = nil,
        providersAwaitingCredentials: Set<UUID> = []
    ) throws -> ImportSummary {
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        let isPersistent = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        let knowledgeStore = !isPersistent && knowledgeStore === PresetKnowledgeStore.shared
            ? PresetKnowledgeStore(fileURL: nil) : knowledgeStore
        if case .full(let archive) = backup {
            if let friendMemories = archive.friendMemories { try FriendMemoryStore.validateImported(friendMemories) }
        }
        if isPersistent, case .full(let archive) = backup, archive.englishCoach != nil,
           let failure = CoachRuntime.shared.loadFailure { throw failure }
        try context.save()
        try LedgerPriceRecovery.prepareForRead(in: context.container)
        if isPersistent {
            switch tombstonePolicy {
            case .enforce(let store): try PendingSyncDeletions.flush(in: context.container, to: store, knowledgeStore: knowledgeStore)
            case .ignore: try PendingSyncDeletions.flush(in: context.container, to: .shared, knowledgeStore: knowledgeStore)
            }
        }
        var summary = ImportSummary()
        var sidecars = BackupPostCommitSidecarUpdates()
        var profileBase: SyncProfileBaseline?
        var incomingProfileBase: SyncProfileBaseline?
        var localBindings: [String: [UUID]] = [:]
        if case .enforce(let store) = tombstonePolicy, case .full(let archive) = backup {
            profileBase = try store.profileBaselines.read(scope: profileScope)
            incomingProfileBase = try SyncProfileBaseline(archive: archive)
            if !archive.presets.isEmpty { localBindings = try knowledgeStore.readableBindings() }
        }
        do {
            try context.transaction {
                summary = try importData(
                    backup,
                    in: context,
                    sidecars: &sidecars,
                    tombstonePolicy: tombstonePolicy,
                    profileBase: profileBase,
                    localBindings: localBindings,
                    importBlobStore: staging?.store ?? .shared,
                    providersAwaitingCredentials: providersAwaitingCredentials,
                    profileScope: profileScope
                )
                if isPersistent, case .ignore = tombstonePolicy {
                    try PendingSyncDeletions.stageRestorations(sidecars.manuallyRestoredItems, in: context)
                }
                try BackupPostCommitSidecarApplier.stageDeletionsInTransaction(
                    sidecars,
                    in: context,
                    isPersistent: isPersistent
                )
                if let staging, case .full(let archive) = backup {
                    try staging.commit(archive: archive, drafts: stagedDrafts, bookDigests: sidecars.restoredBookDigests)
                }
            }
        } catch {
            context.rollback()
            throw error
        }

        try BackupPostCommitSidecarApplier.applyAfterCommit(
            sidecars: sidecars,
            backup: backup,
            summary: &summary,
            context: context,
            isPersistent: isPersistent,
            knowledgeStore: knowledgeStore,
            tombstonePolicy: tombstonePolicy,
            friendMemoryStore: friendMemoryStore,
            profileScope: profileScope,
            incomingProfileBase: incomingProfileBase,
            staging: staging
        )
        return summary
    }

    static func clearMessages(in conversation: Conversation, context: ModelContext) throws -> ConversationBackup {
        try context.save()
        let saved = BackupExportBuilder.snapshot(conversation)
        do {
            MessagePresenceChange.recordDeletion(saved.messages.map(\.id), in: conversation)
            conversation.assistanceSettings.stageSummaries = nil
            for message in conversation.messages { context.delete(message) }
            conversation.messages.removeAll()
            conversation.activeLeafMessageID = nil
            conversation.recomputeSummary()
            try context.save()
            SearchIndexer.shared.markConversationDirty(conversation.id, in: context.container)
            CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
            if !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
                RollingContextSummaryStore.shared.remove(for: conversation.id)
            }
            return saved
        } catch {
            context.rollback()
            throw error
        }
    }

    static func undoClear(_ saved: ConversationBackup, in context: ModelContext) throws {
        let archive = BackupArchive(
            formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: Date(),
            appVersion: "",
            providers: [],
            presets: [],
            conversations: [saved]
        )
        try apply(.full(archive), to: context)
        CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
    }

    static func importData(
        _ backup: BackupDecodedArchive,
        in txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        tombstonePolicy: SyncTombstonePolicy,
        profileBase: SyncProfileBaseline?,
        localBindings: [String: [UUID]],
        importBlobStore: CASBlobStore,
        providersAwaitingCredentials: Set<UUID>,
        profileScope: String
    ) throws -> ImportSummary {
        var summary = ImportSummary()

        switch backup {
        case .legacy(let conversations):
            try BackupEntityMergers.importLegacyConversations(conversations, in: txContext, summary: &summary)
            return summary

        case .full(let archive):
            guard archive.formatVersion <= BackupArchive.currentFormatVersion else {
                throw BackupError.newerFormat(archive.formatVersion)
            }
            try importFullArchive(
                archive,
                in: txContext,
                sidecars: &sidecars,
                summary: &summary,
                tombstonePolicy: tombstonePolicy,
                profileBase: profileBase,
                localBindings: localBindings,
                importBlobStore: importBlobStore,
                providersAwaitingCredentials: providersAwaitingCredentials,
                profileScope: profileScope
            )
            return summary
        }
    }

    // MARK: - Full Archive Transactional Stages

    private static func importFullArchive(
        _ archive: BackupArchive,
        in txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary,
        tombstonePolicy: SyncTombstonePolicy,
        profileBase: SyncProfileBaseline?,
        localBindings: [String: [UUID]],
        importBlobStore: CASBlobStore,
        providersAwaitingCredentials: Set<UUID>,
        profileScope: String
    ) throws {
        let localProviders = try txContext.fetch(FetchDescriptor<ProviderConfig>())
        let localPresets = try txContext.fetch(FetchDescriptor<AssistantPreset>())
        var existingConversations = Dictionary(uniqueKeysWithValues: try txContext.fetch(FetchDescriptor<Conversation>()).map { ($0.id, $0) })
        let existingRequestList = try txContext.fetch(FetchDescriptor<RequestRecord>())
        var recordsByID = Dictionary(uniqueKeysWithValues: existingRequestList.map { ($0.id, $0) })
        let localMemories = try txContext.fetch(FetchDescriptor<PersonalMemory>())

        var mergedTombstones: [SyncTombstoneKey: Date] = [:]
        var clearedTombstones: [SyncTombstoneKey] = []
        let enforcingTombstones: Bool
        if case .enforce(let store) = tombstonePolicy {
            enforcingTombstones = true
            mergedTombstones = try store.readableMap()
            var restorations = try store.readableRestorations()
            let cutoff = Date().addingTimeInterval(-SyncTombstoneStore.retentionInterval)
            let incoming = (archive.tombstones ?? []).filter { $0.kind.retainsDeletion(at: $0.deletedAt, cutoff: cutoff) }
            sidecars.incomingTombstones = incoming
            for mark in incoming {
                if let existing = mergedTombstones[mark.key], existing >= mark.deletedAt { continue }
                mergedTombstones[mark.key] = mark.deletedAt
            }
            var changed = Set<SyncTombstoneKey>()
            for event in archive.restorationsWithContent(archive.restorations ?? [])
            where event.kind.retainsDeletion(at: event.restoredAt, cutoff: cutoff)
                && event.restoredAt > (mergedTombstones[event.key] ?? .distantPast)
                && event.restoredAt > (restorations[event.key] ?? .distantPast) {
                restorations[event.key] = event.restoredAt
                changed.insert(event.key)
            }
            sidecars.incomingRestorations = changed.compactMap { key in
                restorations[key].map { SyncRestoration(key: key, at: $0) }
            }
            for (key, date) in mergedTombstones where (restorations[key] ?? .distantPast) > date {
                clearedTombstones.append(key)
                mergedTombstones.removeValue(forKey: key)
            }
            sidecars.mergedTombstoneMap = mergedTombstones
        } else {
            enforcingTombstones = false
        }

        func isBlockedByTombstone(kind: SyncEntityKind, id: UUID, timestamp: Date?) -> Bool {
            guard enforcingTombstones,
                  let deletedAt = mergedTombstones[SyncTombstoneKey(kind: kind, id: id)] else {
                return false
            }
            if let timestamp, timestamp > deletedAt {
                clearedTombstones.append(SyncTombstoneKey(kind: kind, id: id))
                return false
            }
            return true
        }

        var existingMessages = Dictionary(uniqueKeysWithValues: try txContext.fetch(FetchDescriptor<ChatMessage>()).map { ($0.id, $0) })
        try validateArchiveBeforeMutation(
            archive,
            existingConversations: existingConversations,
            existingMessages: existingMessages,
            importBlobStore: importBlobStore
        )

        let incomingRequests = archive.requests ?? []
        let latestByMessage = Dictionary(grouping: incomingRequests, by: \.messageID)
            .compactMapValues { $0.max(by: { $0.attempt < $1.attempt })?.id }

        var existingProviders = Set(localProviders.map(\.id))
        var existingPresets = Set(localPresets.map(\.id))
        var existingMemories = Set(localMemories.map(\.id))
        let memoriesByID = Dictionary(uniqueKeysWithValues: localMemories.map { ($0.id, $0) })

        if enforcingTombstones && !mergedTombstones.isEmpty {
            try applyTombstoneDeletions(
                archive: archive,
                localProviders: localProviders,
                localPresets: localPresets,
                localMemories: localMemories,
                existingProviders: &existingProviders,
                existingPresets: &existingPresets,
                existingMemories: &existingMemories,
                existingConversations: &existingConversations,
                existingMessages: &existingMessages,
                isBlockedByTombstone: isBlockedByTombstone,
                txContext: txContext,
                sidecars: &sidecars,
                summary: &summary
            )
        }

        var chapterCounts = try Dictionary(uniqueKeysWithValues: txContext.fetch(FetchDescriptor<BookVolume>()).map { ($0.id, $0.chapterTitles.count) })
        try importAnnotationsAndBooks(
            archive: archive,
            enforcingTombstones: enforcingTombstones,
            mergedTombstones: mergedTombstones,
            isBlockedByTombstone: isBlockedByTombstone,
            chapterCounts: &chapterCounts,
            importBlobStore: importBlobStore,
            txContext: txContext,
            sidecars: &sidecars,
            summary: &summary
        )

        func checkedProgress(_ friend: BookFriend?) -> BookFriend? {
            friend.map { $0.validatingRestoredProgress(chapterCount: chapterCounts[$0.bookID]) }
        }

        let linkedProfiles = try importProfilesAndShelfPositions(
            archive: archive,
            enforcingTombstones: enforcingTombstones,
            profileBase: profileBase,
            existingConversations: existingConversations,
            checkedProgress: checkedProgress,
            isBlockedByTombstone: isBlockedByTombstone,
            txContext: txContext,
            sidecars: &sidecars,
            summary: &summary
        )

        try importRequestsAndMemories(
            incomingRequests: incomingRequests,
            incomingMemories: archive.memories ?? [],
            enforcingTombstones: enforcingTombstones,
            recordsByID: &recordsByID,
            existingMemories: &existingMemories,
            memoriesByID: memoriesByID,
            isBlockedByTombstone: isBlockedByTombstone,
            txContext: txContext,
            sidecars: &sidecars,
            summary: &summary
        )

        try importProvidersAndPresets(
            archive: archive,
            localProviders: localProviders,
            localPresets: localPresets,
            existingProviders: &existingProviders,
            existingPresets: &existingPresets,
            enforcingTombstones: enforcingTombstones,
            profileBase: profileBase,
            localBindings: localBindings,
            providersAwaitingCredentials: providersAwaitingCredentials,
            profileScope: profileScope,
            isBlockedByTombstone: isBlockedByTombstone,
            txContext: txContext,
            sidecars: &sidecars,
            summary: &summary
        )

        try importConversations(
            archive: archive,
            enforcingTombstones: enforcingTombstones,
            linkedProfiles: linkedProfiles,
            recordsByID: recordsByID,
            latestByMessage: latestByMessage,
            existingConversations: existingConversations,
            existingMessages: &existingMessages,
            checkedProgress: checkedProgress,
            isBlockedByTombstone: isBlockedByTombstone,
            txContext: txContext,
            sidecars: &sidecars,
            summary: &summary
        )
        if !archive.conversations.isEmpty {
            // Include untouched local history and newly inserted messages before committing.
            var remaining = BackupArchiveValidator.maximumArchiveRevisions
            var messages = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.assistanceMetadataData != nil })
            messages.includePendingChanges = true
            for message in try txContext.fetch(messages) {
                let count = message.assistanceMetadata.revisions.count
                guard count <= BackupArchiveValidator.maximumRevisionsPerMessage, count <= remaining else {
                    throw BackupError.fileTooLarge
                }
                remaining -= count
            }
        }
        if !enforcingTombstones {
            summary.workspaceItems = try archive.restoreWorkspace(in: txContext)
        }
        sidecars.clearedTombstones.append(contentsOf: clearedTombstones)
    }
}
