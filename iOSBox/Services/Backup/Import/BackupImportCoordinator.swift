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
        let enforcingTombstones: Bool
        if case .enforce(let store) = tombstonePolicy {
            enforcingTombstones = true
            mergedTombstones = try store.readableMap()
            let cutoff = Date().addingTimeInterval(-SyncTombstoneStore.retentionInterval)
            let incoming = (archive.tombstones ?? []).filter { $0.kind.retainsDeletion(at: $0.deletedAt, cutoff: cutoff) }
            sidecars.incomingTombstones = incoming
            for mark in incoming {
                if let existing = mergedTombstones[mark.key], existing >= mark.deletedAt { continue }
                mergedTombstones[mark.key] = mark.deletedAt
            }
            sidecars.mergedTombstoneMap = mergedTombstones
        } else {
            enforcingTombstones = false
        }

        var clearedTombstones: [SyncTombstoneKey] = []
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
        sidecars.clearedTombstones.append(contentsOf: clearedTombstones)
    }

    private static func validateArchiveBeforeMutation(
        _ archive: BackupArchive,
        existingConversations: [UUID: Conversation],
        existingMessages: [UUID: ChatMessage],
        importBlobStore: CASBlobStore
    ) throws {
        func unique(_ ids: [UUID]) -> Bool { Set(ids).count == ids.count }
        guard archive.conversations.allSatisfy({ $0.messages.count <= BackupArchiveValidator.maximumImportedMessagesPerConversation }) else {
            throw BackupError.conversationMessageLimit
        }
        let incomingMessages = archive.conversations.flatMap(\.messages)
        var remainingRevisionBudget = BackupArchiveValidator.maximumArchiveRevisions
        for message in incomingMessages {
            try BackupArchiveValidator.countRevisions(in: message, remaining: &remainingRevisionBudget)
            guard MessageAttachment.encodedPayloadSize(message.attachments, in: importBlobStore) != nil else {
                throw AttachmentError.limit
            }
            if let meta = message.assistanceMetadata {
                guard meta.revisions.allSatisfy({ MessageAttachment.encodedPayloadSize($0.attachments, in: importBlobStore) != nil }),
                      (meta.arenaDecisions ?? []).allSatisfy({ decision in
                          decision.answers.allSatisfy { MessageAttachment.encodedPayloadSize($0.attachments, in: importBlobStore) != nil }
                      }) else { throw AttachmentError.limit }
            }
        }
        let incomingRequests = archive.requests ?? []
        let incomingMemories = archive.memories ?? []
        let incomingBooks = archive.books ?? []
        if let learning = archive.englishCoach {
            guard learning.memory.weakWords.count <= 50, learning.memory.grammarBlindspots.count <= 40,
                  learning.memory.seenChunks.count <= 120, learning.recentTopicTitles.count <= 20 else {
                throw BackupError.unrecognizedFormat
            }
        }
        for record in (archive.friendMemories?.records ?? [:]).values {
            let range = 0..<BookManuscript.maximumChapters
            guard record.entries.count <= FriendMemoryStore.maximumEntriesPerFriend,
                  record.summaryThroughChapter.map(range.contains) != false,
                  record.entries.allSatisfy({ $0.throughChapter.map(range.contains) != false }) else {
                throw BackupError.unrecognizedFormat
            }
        }
        let collections = archive.memoryCollections ?? []
        guard unique(collections.map(\.id)), collections.allSatisfy(\.isValid) else { throw BackupError.unrecognizedFormat }
        let annotations = archive.annotations ?? []
        guard unique(annotations.map(\.id)), annotations.allSatisfy(\.isValid) else { throw BackupError.unrecognizedFormat }
        let blindCases = archive.blindCases ?? []
        guard blindCases.count <= BlindLibrary.maximumCases,
              unique(blindCases.map(\.id)),
              blindCases.allSatisfy({ $0.rounds.count <= BlindLibrary.maximumRoundsPerCase && MessageAttachment.encodedPayloadSize($0.attachments, in: importBlobStore) != nil }) else {
            throw BackupError.unrecognizedFormat
        }
        let capabilityProbes = archive.capabilityProbes ?? []
        guard capabilityProbes.count <= CapabilityProbe.maximumExportedProbes,
              capabilityProbes.allSatisfy(\.isValid) else {
            throw BackupError.unrecognizedFormat
        }
        let incomingMCPServers = archive.mcpServers ?? []
        guard incomingMCPServers.count <= MCPServerStore.maximumServers,
              unique(incomingMCPServers.map(\.id)) else {
            throw BackupError.unrecognizedFormat
        }

        guard unique(archive.providers.map(\.id)),
              unique(archive.presets.map(\.id)),
              unique(archive.conversations.map(\.id)),
              archive.conversations.allSatisfy({ unique($0.assistanceSettings?.groupMembers.map(\.id) ?? []) }),
              unique(incomingMessages.map(\.id)),
              unique(incomingRequests.map(\.id)),
              unique(incomingMemories.map(\.id)),
              unique(incomingBooks.map(\.id)) else {
            throw BackupError.conflictingIDs
        }

        guard incomingMemories.count <= PersonalMemory.maximumMergedCount else { throw BackupError.personalMemoryLimit }
        for mem in incomingMemories {
            let trimmed = mem.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, mem.content.count <= PersonalMemory.maximumCharacters else {
                throw BackupError.unrecognizedFormat
            }
        }

        for conversation in archive.conversations {
            var groupParents: [UUID: UUID] = [:]
            for msg in existingConversations[conversation.id]?.messages ?? [] {
                if let group = msg.comparisonGroupID { groupParents[group] = msg.parentMessageID ?? ConversationTree.virtualRootID }
            }
            for incoming in conversation.messages {
                if let group = incoming.comparisonGroupID {
                    let parent = incoming.parentMessageID ?? ConversationTree.virtualRootID
                    if let existing = groupParents[group], existing != parent { throw BackupError.conflictingIDs }
                    groupParents[group] = parent
                }
                if let local = existingMessages[incoming.id], local.conversation?.id != conversation.id {
                    throw BackupError.conflictingIDs
                }
            }
        }
    }

    private static func applyTombstoneDeletions(
        archive: BackupArchive,
        localProviders: [ProviderConfig],
        localPresets: [AssistantPreset],
        localMemories: [PersonalMemory],
        existingProviders: inout Set<UUID>,
        existingPresets: inout Set<UUID>,
        existingMemories: inout Set<UUID>,
        existingConversations: inout [UUID: Conversation],
        existingMessages: inout [UUID: ChatMessage],
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws {
        for localBook in try txContext.fetch(FetchDescriptor<BookVolume>()) {
            if isBlockedByTombstone(.book, localBook.id, localBook.importedAt) {
                if let state = try ShelfReadingState.find(localBook.id, in: txContext) {
                    txContext.delete(state)
                }
                txContext.delete(localBook)
                sidecars.deletedBookIDs.append(localBook.id)
                sidecars.deletedSyncEntities.insert(.init(kind: .book, id: localBook.id))
                summary.deleted += 1
            }
        }
        for savedProfile in try txContext.fetch(FetchDescriptor<PersonaProfile>()) {
            if isBlockedByTombstone(.personaProfile, savedProfile.id, nil) {
                txContext.delete(savedProfile)
                sidecars.deletedSyncEntities.insert(.init(kind: .personaProfile, id: savedProfile.id))
                summary.deleted += 1
            }
        }
        for localMem in localMemories {
            if isBlockedByTombstone(.memory, localMem.id, localMem.updatedTimestamp.map(Date.init(timeIntervalSince1970:)) ?? localMem.createdAt) {
                txContext.delete(localMem)
                existingMemories.remove(localMem.id)
                sidecars.deletedMemoryIDs.append(localMem.id)
                summary.deleted += 1
            }
        }
        let incomingProviderDates = Dictionary(uniqueKeysWithValues: archive.providers.compactMap { p in p.updatedAt.map { (p.id, $0) } })
        for localProvider in localProviders {
            if isBlockedByTombstone(.provider, localProvider.id, max(localProvider.updatedAt, incomingProviderDates[localProvider.id] ?? .distantPast)) {
                let credID = localProvider.credentialID
                sidecars.deletedKeychainAccounts.append(credID.uuidString)
                sidecars.deletedKeychainAccounts.append(KeychainService.extraKeysAccount(providerID: credID))
                for header in localProvider.customHeaders where header.isSecret {
                    sidecars.deletedKeychainAccounts.append(KeychainService.headerAccount(providerID: credID, headerID: header.id))
                }
                txContext.delete(localProvider)
                if let activation = try PendingProviderActivation.find(localProvider.id, in: txContext) { txContext.delete(activation) }
                sidecars.deletedSyncEntities.insert(.init(kind: .provider, id: localProvider.id))
                existingProviders.remove(localProvider.id)
                summary.deleted += 1
            }
        }
        for localPreset in localPresets {
            if isBlockedByTombstone(.preset, localPreset.id, nil) {
                txContext.delete(localPreset)
                existingPresets.remove(localPreset.id)
                sidecars.deletedPresetIDs.append(localPreset.id)
                sidecars.deletedSyncEntities.insert(.init(kind: .preset, id: localPreset.id))
                summary.deleted += 1
            }
        }
        let incomingConversationDates = Dictionary(
            archive.conversations.map { ($0.id, $0.updatedAt) },
            uniquingKeysWith: { max($0, $1) }
        )
        for (convID, localConv) in existingConversations {
            let effectiveTimestamp = max(localConv.updatedAt, incomingConversationDates[convID] ?? .distantPast)
            if isBlockedByTombstone(.conversation, convID, effectiveTimestamp) {
                for msg in localConv.messages { existingMessages.removeValue(forKey: msg.id) }
                txContext.delete(localConv)
                existingConversations.removeValue(forKey: convID)
                sidecars.deletedConversationIDs.append(convID)
                summary.deleted += 1
            }
        }
    }

    private static func importAnnotationsAndBooks(
        archive: BackupArchive,
        enforcingTombstones: Bool,
        mergedTombstones: [SyncTombstoneKey: Date],
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        chapterCounts: inout [UUID: Int],
        importBlobStore: CASBlobStore,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws {
        let annotations = archive.annotations ?? []
        if !annotations.isEmpty || mergedTombstones.keys.contains(where: { $0.kind == .readingAnnotation }) {
            var saved = Dictionary(uniqueKeysWithValues: try txContext.fetch(FetchDescriptor<ReadingAnnotation>()).map { ($0.id, $0) })
            for (id, item) in saved where isBlockedByTombstone(.readingAnnotation, id, item.updatedAt) {
                saved.removeValue(forKey: id)
                txContext.delete(item)
                sidecars.deletedSyncEntities.insert(.init(kind: .readingAnnotation, id: id))
                summary.deleted += 1
            }
            for item in annotations {
                if isBlockedByTombstone(.readingAnnotation, item.id, item.effectiveUpdatedAt) { continue }
                if let local = saved[item.id] {
                    guard enforcingTombstones && item.effectiveUpdatedAt > local.updatedAt else { continue }
                    local.apply(item)
                } else {
                    txContext.insert(ReadingAnnotation(item))
                }
                if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.readingAnnotation, item.id)) }
                summary.annotations += 1
            }
        }

        for book in archive.books ?? [] {
            let prepared = try book.validatedManuscript(casStore: importBlobStore)
            if isBlockedByTombstone(.book, book.id, book.importedAt) { continue }
            if book.originalPDFDigest != nil || book.originalPDFData != nil {
                let bytes = book.originalPDFData ?? book.originalPDFDigest.flatMap {
                    importBlobStore.loadData(forDigest: $0, maximumBytes: BookImporter.maximumFileBytes)
                }
                guard let bytes, bytes.count <= BookImporter.maximumFileBytes,
                      UUID(contentOf: bytes) == book.id,
                      bytes.prefix(1024).range(of: Data("%PDF-".utf8)) != nil else {
                    throw BackupError.unrecognizedFormat
                }
                if let digest = book.originalPDFDigest {
                    guard CASBlobStore.sha256Hex(of: bytes) == digest else { throw BackupError.unrecognizedFormat }
                    sidecars.originalPDFs[book.id] = digest
                } else {
                    sidecars.originalPDFs[book.id] = try importBlobStore.storeData(bytes)
                }
            }
            if let local = try BookLibrary.find(book.id, in: txContext) {
                if prepared.id != local.id, prepared.chapterManifest != local.chapterManifest,
                   try BookLibrary.find(prepared.id, in: txContext) == nil {
                    txContext.insert(BookVolume(
                        id: prepared.id,
                        title: book.title,
                        chapterManifest: prepared.chapterManifest,
                        byteCount: prepared.data.count,
                        importedAt: book.importedAt
                    ))
                    sidecars.restoredBookDigests.formUnion(prepared.chapterManifest.map(\.blobDigest))
                    chapterCounts[prepared.id] = prepared.chapterTitles.count
                    summary.books += 1
                    if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.book, prepared.id)) }
                }
            } else {
                txContext.insert(BookVolume(
                    id: book.id,
                    title: book.title,
                    chapterManifest: prepared.chapterManifest,
                    byteCount: prepared.data.count,
                    importedAt: book.importedAt
                ))
                sidecars.restoredBookDigests.formUnion(prepared.chapterManifest.map(\.blobDigest))
                chapterCounts[book.id] = prepared.chapterTitles.count
                summary.books += 1
                if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.book, book.id)) }
            }
        }
    }

    private static func importProfilesAndShelfPositions(
        archive: BackupArchive,
        enforcingTombstones: Bool,
        profileBase: SyncProfileBaseline?,
        existingConversations: [UUID: Conversation],
        checkedProgress: (BookFriend?) -> BookFriend?,
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws -> [UUID: GroupMember] {
        let profiles = archive.personaProfiles ?? []
        let positions = archive.shelfPositions ?? []
        guard Set(profiles.map(\.id)).count == profiles.count,
              Set(positions.map(\.bookID)).count == positions.count else {
            throw BackupError.conflictingIDs
        }
        var linkedProfiles: [UUID: GroupMember] = [:]
        var updatedProfileIDs = Set<UUID>()
        if !profiles.isEmpty || archive.conversations.contains(where: { chat in
            chat.assistanceSettings?.privatePersona?.profileID != nil ||
                chat.assistanceSettings?.groupMembers.contains { $0.profileID != nil } == true
        }) {
            var savedProfilesByID: [UUID: PersonaProfile] = [:]
            for saved in try txContext.fetch(FetchDescriptor<PersonaProfile>()) {
                savedProfilesByID[saved.id] = saved
                linkedProfiles[saved.id] = try saved.member()
            }
            for var member in profiles {
                guard member.profileID == member.id, !member.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw BackupError.unrecognizedFormat
                }
                if isBlockedByTombstone(.personaProfile, member.id, nil) { continue }
                member.bookFriend = checkedProgress(member.bookFriend)
                var portable = member.portableProfile
                if let existingSaved = savedProfilesByID[member.id] {
                    guard enforcingTombstones, let local = linkedProfiles[member.id]?.portableProfile, local != portable else { continue }
                    if let merged = try SyncProfileBaseline.merged(local, incoming: portable, base: profileBase?.people[member.id]) {
                        if merged != portable { summary.keptLocalProfileChanges = true }
                        if merged != local {
                            existingSaved.name = merged.name
                            existingSaved.memberData = try JSONEncoder().encode(merged)
                            linkedProfiles[member.id] = merged
                            updatedProfileIDs.insert(member.id)
                            summary.restoredProfiles += 1
                        }
                        continue
                    }
                    let copyID = try SyncProfileBaseline.conflictID(for: portable)
                    summary.keptLocalProfileChanges = true
                    guard savedProfilesByID[copyID] == nil, !isBlockedByTombstone(.personaProfile, copyID, nil) else { continue }
                    portable.id = copyID
                    portable.profileID = copyID
                    portable.name = String(localized: "\(portable.name)（同步副本）")
                    summary.profileConflictCopies += 1
                }
                let saved = try PersonaProfile(portable)
                txContext.insert(saved)
                savedProfilesByID[saved.id] = saved
                linkedProfiles[saved.id] = portable
                updatedProfileIDs.insert(saved.id)
                summary.restoredProfiles += 1
                if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.personaProfile, member.id)) }
            }
        }
        if !updatedProfileIDs.isEmpty {
            for (_, localConv) in existingConversations {
                var settings = localConv.assistanceSettings
                var touched = false
                for i in settings.groupMembers.indices {
                    let member = settings.groupMembers[i]
                    if let pid = member.profileID, updatedProfileIDs.contains(pid), let updated = linkedProfiles[pid] {
                        var merged = updated.inRoom(replacing: member)
                        merged.target = member.target
                        merged.bookFriend = member.bookFriend
                        settings.groupMembers[i] = merged
                        touched = true
                    }
                }
                if let old = settings.privatePersona, let pid = old.profileID, updatedProfileIDs.contains(pid), let updated = linkedProfiles[pid] {
                    var mergedPersona = updated.preservingRedactedFeedAddresses(from: old)
                    mergedPersona.target = old.target
                    mergedPersona.bookFriend = old.bookFriend
                    settings.privatePersona = mergedPersona
                    if localConv.title == old.name { localConv.title = updated.name }
                    localConv.assistantEmoji = updated.avatarEmoji
                    touched = true
                }
                if touched { localConv.assistanceSettings = settings }
            }
        }
        for point in positions {
            guard let book = try BookLibrary.find(point.bookID, in: txContext),
                  book.chapterTitles.indices.contains(point.chapter), point.paragraph >= 0 else { continue }
            let existing = try ShelfReadingState.find(point.bookID, in: txContext)
            if let existing {
                guard enforcingTombstones, let timestamp = point.updatedTimestamp,
                      timestamp > (existing.updatedTimestamp ?? 0) else { continue }
            }
            let state = existing ?? ShelfReadingState(bookID: point.bookID)
            state.conversationID = point.conversationID
            state.chapter = point.chapter
            state.paragraph = point.paragraph
            state.updatedTimestamp = point.updatedTimestamp
            if existing == nil { txContext.insert(state) }
        }
        return linkedProfiles
    }

    private static func importRequestsAndMemories(
        incomingRequests: [RequestRecord.Snapshot],
        incomingMemories: [PersonalMemory.Snapshot],
        enforcingTombstones: Bool,
        recordsByID: inout [UUID: RequestRecord],
        existingMemories: inout Set<UUID>,
        memoriesByID: [UUID: PersonalMemory],
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws {
        for snapshot in incomingRequests {
            if let local = recordsByID[snapshot.id] {
                if try RequestLedger.mergeMissingPrices(from: snapshot, into: local, in: txContext, supplemental: &sidecars.cachePrices) {
                    summary.requests += 1
                }
                continue
            }
            let record = RequestRecord(snapshot: snapshot, persistCachePrices: false)
            txContext.insert(record)
            if record.kind.usesAudioPricing, let meter = snapshot.practiceMeter {
                try PracticeMeterRecord.restoreMeter(meter, for: record.id, in: txContext)
            }
            recordsByID[record.id] = record
            if let pair = snapshot.cachePricePair {
                sidecars.cachePrices[snapshot.id] = pair
            }
            summary.requests += 1
        }

        for mem in incomingMemories {
            if isBlockedByTombstone(.memory, mem.id, mem.updatedTimestamp.map(Date.init(timeIntervalSince1970:)) ?? mem.createdAt) { continue }
            if existingMemories.contains(mem.id), let local = memoriesByID[mem.id] {
                guard enforcingTombstones, let timestamp = mem.updatedTimestamp,
                      timestamp > (local.updatedTimestamp ?? 0) else { continue }
                local.content = mem.content
                local.isEnabled = mem.isEnabled
                local.updatedTimestamp = timestamp
                continue
            }
            guard existingMemories.count < PersonalMemory.maximumMergedCount else { throw BackupError.personalMemoryLimit }
            let memory = PersonalMemory(
                id: mem.id,
                content: mem.content,
                isEnabled: mem.isEnabled,
                createdAt: mem.createdAt
            )
            memory.updatedTimestamp = mem.updatedTimestamp
            txContext.insert(memory)
            existingMemories.insert(mem.id)
            summary.memories += 1
            if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.memory, mem.id)) }
        }
        sidecars.survivingMemoryIDs = existingMemories
        sidecars.deletedMemoryIDs.removeAll { existingMemories.contains($0) }
    }

    private static func importProvidersAndPresets(
        archive: BackupArchive,
        localProviders: [ProviderConfig],
        localPresets: [AssistantPreset],
        existingProviders: inout Set<UUID>,
        existingPresets: inout Set<UUID>,
        enforcingTombstones: Bool,
        profileBase: SyncProfileBaseline?,
        localBindings: [String: [UUID]],
        providersAwaitingCredentials: Set<UUID>,
        profileScope: String,
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws {
        let localProvidersByID = Dictionary(uniqueKeysWithValues: localProviders.filter { existingProviders.contains($0.id) }.map { ($0.id, $0) })
        let localPresetsByID = Dictionary(uniqueKeysWithValues: localPresets.filter { existingPresets.contains($0.id) }.map { ($0.id, $0) })

        for p in archive.providers {
            if isBlockedByTombstone(.provider, p.id, p.updatedAt) { continue }
            if existingProviders.contains(p.id) {
                if let local = localProvidersByID[p.id],
                   BackupEntityMergers.mergeExistingProvider(p, into: local, enforcingTombstones: enforcingTombstones) {
                    summary.providers += 1
                } else {
                    summary.skipped += 1
                }
                continue
            }
            let provider = ProviderConfig(
                id: p.id, name: p.name,
                protocolType: APIProtocolType(rawValue: p.protocolRaw) ?? .openAICompatible,
                baseURL: p.baseURL, iconSymbol: p.iconSymbol, accentHex: p.accentHex,
                isEnabled: false,
                sortOrder: p.sortOrder, models: p.models,
                customHeaders: p.customHeaders.map(BackupArchiveValidator.portableHeader), notes: p.notes, isRestored: true
            )
            if let incomingUpdated = p.updatedAt { provider.updatedAt = incomingUpdated }
            txContext.insert(provider)
            if enforcingTombstones, p.isEnabled, providersAwaitingCredentials.contains(p.id) {
                txContext.insert(PendingProviderActivation(provider: provider, profileScope: profileScope))
            }
            existingProviders.insert(p.id)
            summary.providers += 1
            if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.provider, p.id)) }
        }

        for var p in archive.presets {
            p.thinkingBudgetTokens = min(max(0, p.thinkingBudgetTokens), 32768)
            if isBlockedByTombstone(.preset, p.id, nil) { continue }
            if existingPresets.contains(p.id) {
                guard enforcingTombstones, let local = localPresetsByID[p.id] else { summary.skipped += 1; continue }
                let current = BackupExportBuilder.presetSnapshot(local, bindings: localBindings)
                guard current != p else { summary.skipped += 1; continue }
                if let merged = try SyncProfileBaseline.merged(current, incoming: p, base: profileBase?.presets[p.id]) {
                    if merged != p { summary.keptLocalProfileChanges = true }
                    let scalarChanged = BackupEntityMergers.mergeExistingPreset(merged, into: local)
                    if merged.knowledgeVolumeIDs != current.knowledgeVolumeIDs || merged.memoryIDs != current.memoryIDs {
                        sidecars.updatedPresetKnowledgeBindings[p.id] = merged.knowledgeVolumeIDs ?? []
                        sidecars.updatedPresetMemoryBindings[p.id] = merged.memoryIDs.map(Set.init)
                        summary.presets += 1
                    } else if scalarChanged {
                        summary.presets += 1
                    } else { summary.skipped += 1 }
                    continue
                }
                let copyID = try SyncProfileBaseline.conflictID(for: p)
                summary.keptLocalProfileChanges = true
                guard !existingPresets.contains(copyID), !isBlockedByTombstone(.preset, copyID, nil) else { continue }
                p.id = copyID
                p.isBuiltIn = false
                p.name = String(localized: "\(p.name)（同步副本）")
                summary.profileConflictCopies += 1
            }
            sidecars.presetKnowledgeBindings[p.id] = p.knowledgeVolumeIDs ?? []
            sidecars.presetMemoryBindings[p.id] = p.memoryIDs
            txContext.insert(AssistantPreset(
                id: p.id, name: p.name, iconEmoji: p.iconEmoji, subtitle: p.subtitle,
                systemPrompt: p.systemPrompt, temperature: p.temperature,
                useCustomTemperature: p.useCustomTemperature, topP: p.topP,
                maxOutputTokens: p.maxOutputTokens, contextMessageLimit: p.contextMessageLimit,
                enableThinking: p.enableThinking, thinkingBudgetTokens: p.thinkingBudgetTokens,
                isBuiltIn: p.isBuiltIn, sortOrder: p.sortOrder
            ))
            existingPresets.insert(p.id)
            summary.presets += 1
            if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.preset, p.id)) }
        }
    }

    private static func importConversations(
        archive: BackupArchive,
        enforcingTombstones: Bool,
        linkedProfiles: [UUID: GroupMember],
        recordsByID: [UUID: RequestRecord],
        latestByMessage: [UUID: UUID],
        existingConversations: [UUID: Conversation],
        existingMessages: inout [UUID: ChatMessage],
        checkedProgress: (BookFriend?) -> BookFriend?,
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws {
        for var c in archive.conversations {
            c.thinkingBudgetTokens = min(max(0, c.thinkingBudgetTokens), 32768)
            var seenTargets = Set<String>()
            c.arenaTargets = Array(c.arenaTargets.filter { seenTargets.insert($0.id).inserted }.prefix(4))
            if isBlockedByTombstone(.conversation, c.id, c.updatedAt) { continue }
            c.resolveLinkedPersonas(linkedProfiles)
            if var settings = c.assistanceSettings {
                let validCallSeconds = PracticeMeter.validSeconds(settings.voicePractice?.callSeconds)
                settings.voicePractice?.callSeconds = validCallSeconds
                settings.bookFriend = checkedProgress(settings.bookFriend)
                if var persona = settings.privatePersona {
                    persona.bookFriend = checkedProgress(persona.bookFriend)
                    settings.privatePersona = persona
                }
                for index in settings.groupMembers.indices {
                    settings.groupMembers[index].bookFriend = checkedProgress(settings.groupMembers[index].bookFriend)
                }
                c.assistanceSettings = settings
            }
            let localChat = existingConversations[c.id]
            var changes = localChat?.backupState.messageChanges ?? [:]
            if enforcingTombstones {
                for (id, remote) in c.messageChanges ?? [:] where remote.supersedes(changes[id]) {
                    changes[id] = remote
                }
                c.messages.removeAll { changes[$0.id]?.deleted == true }
                if let leaf = c.activeLeafMessageID, changes[leaf]?.deleted == true { c.activeLeafMessageID = nil }
                if let localChat {
                    let removed = localChat.messages.filter { changes[$0.id]?.deleted == true }
                    let removedIDs = Set(removed.map(\.id))
                    if !removed.isEmpty {
                        let remoteParents = Dictionary(uniqueKeysWithValues: c.messages.map { ($0.id, $0.parentMessageID) })
                        var removedParents = Dictionary(uniqueKeysWithValues: removed.map { ($0.id, $0.parentMessageID ?? ConversationTree.virtualRootID) })
                        for message in localChat.messages where !removedIDs.contains(message.id) {
                            guard let parent = message.parentMessageID, removedIDs.contains(parent) else { continue }
                            if let remoteParent = remoteParents[message.id] ?? nil,
                               !removedIDs.contains(remoteParent), remoteParent != message.id,
                               remoteParent == ConversationTree.virtualRootID || existingMessages[remoteParent]?.conversation?.id == c.id {
                                message.parentMessageID = remoteParent
                            } else {
                                var anchor = parent
                                var path = Set<UUID>()
                                while let next = removedParents[anchor] {
                                    guard path.insert(anchor).inserted else { anchor = ConversationTree.virtualRootID; break }
                                    anchor = next
                                }
                                if anchor == message.id { anchor = ConversationTree.virtualRootID }
                                for id in path { removedParents[id] = anchor }
                                message.parentMessageID = anchor
                            }
                        }
                        localChat.messages.removeAll { removedIDs.contains($0.id) }
                        if let leaf = localChat.activeLeafMessageID, removedIDs.contains(leaf) {
                            localChat.activeLeafMessageID = localChat.sortedMessages.last?.id
                        }
                        for message in removed {
                            existingMessages.removeValue(forKey: message.id)
                            txContext.delete(message)
                        }
                        sidecars.clearedHistoryIDs.append(localChat.id)
                        summary.deleted += removed.count
                    }
                }
                for index in c.messages.indices {
                    if let parent = c.messages[index].parentMessageID, changes[parent]?.deleted == true {
                        c.messages[index].parentMessageID = ConversationTree.virtualRootID
                    }
                }
            } else {
                let restoredIDs = c.messages.map(\.id).filter { changes[$0]?.deleted == true }
                MessagePresenceChange.record(restoredIDs, deleted: false, in: &changes)
            }
            c.messageChanges = changes.isEmpty ? nil : changes
            if let localChat, localChat.backupState.messageChanges != c.messageChanges {
                localChat.backupState.messageChanges = c.messageChanges
            }
            let missing = c.messages.filter { existingMessages[$0.id] == nil }
            let conversation: Conversation
            let localIDs: Set<UUID>
            if let local = existingConversations[c.id] {
                if !missing.isEmpty, missing.count > BackupArchiveValidator.maximumImportedMessagesPerConversation - local.messages.count {
                    throw BackupError.conversationMessageLimit
                }
                var updatedExisting = BackupEntityMergers.mergeOrganization(c, into: local)
                let checkpoint = StudyCheckpoint.newest(local.assistanceSettings.studyCheckpoint, c.assistanceSettings?.studyCheckpoint)
                let version = local.backupState.lastImportedSettings
                let localConfiguration = BackupExportBuilder.snapshot(local, includeMessages: false)
                c.preserveLocalRecipients(from: localConfiguration)
                let incomingDigest = try c.configurationDigest()
                let currentDigest = try localConfiguration.configurationDigest()
                let acceptConfiguration = version.map {
                    archive.exportedAt >= $0.exportedAt && currentDigest == $0.digest
                } ?? (c.updatedAt > local.updatedAt)
                if acceptConfiguration && incomingDigest != currentDigest {
                    local.assistantID = c.assistantID
                    local.assistantEmoji = c.assistantEmoji
                    local.systemPrompt = c.systemPrompt
                    local.temperature = c.temperature
                    local.useCustomTemperature = c.useCustomTemperature
                    local.topP = c.topP
                    local.maxOutputTokens = c.maxOutputTokens
                    local.contextMessageLimit = c.contextMessageLimit
                    local.enableThinking = c.enableThinking
                    local.thinkingBudgetTokens = c.thinkingBudgetTokens
                    if let incomingSettings = c.assistanceSettings { local.assistanceSettings = incomingSettings }
                    updatedExisting = true
                }
                if local.assistanceSettings.studyCheckpoint != checkpoint {
                    local.assistanceSettings.studyCheckpoint = checkpoint
                    updatedExisting = true
                }
                if acceptConfiguration || currentDigest == incomingDigest,
                   archive.exportedAt >= (version?.exportedAt ?? .distantPast) {
                    local.backupState.lastImportedSettings = .init(digest: incomingDigest, exportedAt: archive.exportedAt)
                }
                if c.updatedAt > local.updatedAt { local.updatedAt = c.updatedAt; updatedExisting = true }
                for incomingMsg in c.messages {
                    guard let localMsg = existingMessages[incomingMsg.id] else { continue }
                    let incomingMeta = BackupEntityMergers.sanitizedRestoredMetadata(incomingMsg.assistanceMetadata ?? AssistanceMetadata())
                    var localMeta = localMsg.assistanceMetadata
                    var metaMutated = BackupEntityMergers.mergeReplies(incomingMsg, into: localMsg, metadata: &localMeta, requests: recordsByID)
                    if localMsg.role == .user, incomingMsg.role == localMsg.roleRaw,
                       let card = incomingMeta.practiceCard, card.messageID == localMsg.id,
                       localMsg.content.contains(card.quote), card.updatedAt > (localMeta.practiceCard?.updatedAt ?? .distantPast) {
                        localMeta.practiceCard = card
                        metaMutated = true
                    }
                    if enforcingTombstones, let timestamp = incomingMeta.bookmarkUpdatedTimestamp,
                       timestamp > (localMeta.bookmarkUpdatedTimestamp ?? 0) {
                        if !incomingMeta.isBookmarked { sidecars.removedBookmarks.append((c.id, localMsg.id)) }
                        localMeta.isBookmarked = incomingMeta.isBookmarked
                        localMeta.bookmarkUpdatedTimestamp = timestamp
                        metaMutated = true
                    } else if incomingMsg.role == localMsg.roleRaw && incomingMsg.content == localMsg.content &&
                                incomingMeta.isBookmarked && !localMeta.isBookmarked &&
                                localMeta.bookmarkUpdatedTimestamp == nil && incomingMeta.bookmarkUpdatedTimestamp == nil {
                        localMeta.isBookmarked = true
                        metaMutated = true
                    }
                    if let incoming = incomingMeta.arenaDecisions, !incoming.isEmpty {
                        let saved = localMeta.arenaDecisions ?? []
                        let savedIDs = Set(saved.map(\.id))
                        let allowed = incoming.filter {
                            $0.selectedID == localMsg.id && $0.groupID == localMsg.comparisonGroupID &&
                                (enforcingTombstones || ($0.isDeleted != true && !savedIDs.contains($0.id)))
                        }
                        let decisions = ArenaDecision.merged(saved, allowed)
                        if decisions != localMeta.arenaDecisions {
                            localMeta.arenaDecisions = decisions
                            metaMutated = true
                        }
                    }
                    for reaction in incomingMeta.groupReactions {
                        guard localMeta.groupReactions.count < 2,
                              !localMeta.groupReactions.contains(where: { $0.memberID == reaction.memberID }) else { continue }
                        localMeta.groupReactions.append(reaction)
                        metaMutated = true
                    }
                    if metaMutated {
                        localMsg.assistanceMetadata = localMeta
                        updatedExisting = true
                    }
                }

                if missing.isEmpty {
                    if updatedExisting { summary.restoredConversations += 1 } else { summary.skipped += 1 }
                    continue
                }
                conversation = local
                localIDs = Set(local.messages.map(\.id))
                summary.restoredConversations += 1
            } else {
                c.assistanceSettings?.usePersonalMemory = false
                c.assistanceSettings?.automaticRouting = false
                c.assistanceSettings?.fallbackEnabled = false
                c.assistanceSettings?.autoGenerateTitle = false
                if !enforcingTombstones {
                    c.assistanceSettings?.enableAgentTools = false
                    c.assistanceSettings?.enableNativeGrounding = false
                }
                conversation = try BackupEntityMergers.restoredConversation(c, exportedAt: archive.exportedAt)
                txContext.insert(conversation)
                localIDs = []
                summary.conversations += 1
                if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.conversation, c.id)) }
            }

            let archiveIDs = Set(c.messages.map(\.id))
            let divergentTails = c.messages.last.map { !localIDs.contains($0.id) } == true
                && conversation.sortedMessages.last.map { !archiveIDs.contains($0.id) } == true
            let needsTree = !localIDs.isEmpty && (ConversationTree.usesTree(conversation)
                || c.messages.contains { $0.parentMessageID != nil }
                || divergentTails)
            if needsTree { ConversationTree.ensureExplicitParentLinks(in: conversation) }
            if localIDs.isEmpty { conversation.activeLeafMessageID = c.activeLeafMessageID }
            let groupsWithLocalSelection = Set(conversation.messages.filter(\.isSelectedInGroup).compactMap(\.comparisonGroupID))
            var restoredByID: [UUID: ChatMessage] = [:]

            for m in missing {
                let message = ChatMessage(
                    id: m.id,
                    role: MessageRole(rawValue: m.role) ?? .user,
                    content: m.content,
                    reasoningContent: m.reasoningContent,
                    attachments: m.attachments.map(\.withBoundedImagePayload),
                    comparisonGroupID: m.comparisonGroupID,
                    isSelectedInGroup: m.isSelectedInGroup,
                    isStreaming: false,
                    sortIndex: m.sortIndex,
                    createdAt: m.createdAt
                )
                message.providerID = m.providerID
                message.providerName = m.providerName
                message.modelID = m.modelID
                message.modelDisplayName = m.modelDisplayName
                message.accentHex = m.accentHex
                message.errorMessage = m.errorMessage
                message.finishReason = m.finishReason
                message.promptTokens = LLMUsage.valid(m.promptTokens)
                message.completionTokens = LLMUsage.valid(m.completionTokens)
                message.cachedTokens = LLMUsage.valid(m.cachedTokens)
                message.latencyMs = LLMUsage.valid(m.latencyMs)
                message.thinkingDurationMs = LLMUsage.valid(m.thinkingDurationMs)
                message.synthesisSourceDigest = m.synthesisSourceDigest
                message.parentMessageID = m.parentMessageID
                if let originalMeta = m.assistanceMetadata {
                    message.assistanceMetadata = BackupEntityMergers.sanitizedRestoredMetadata(originalMeta)
                }
                if let reqID = m.latestRequestID, let linked = recordsByID[reqID],
                   linked.conversationID == c.id, linked.messageID == m.id {
                    message.latestRequest = linked
                } else if let latestID = latestByMessage[m.id], let fallbackLinked = recordsByID[latestID],
                          fallbackLinked.conversationID == c.id, fallbackLinked.messageID == m.id {
                    message.latestRequest = fallbackLinked
                }
                if let group = m.comparisonGroupID, groupsWithLocalSelection.contains(group) {
                    message.isSelectedInGroup = false
                }
                message.conversation = conversation
                txContext.insert(message)
                restoredByID[m.id] = message
                summary.messages += 1
            }
            conversation.normalizeMessageOrderIfNeeded()
            if needsTree {
                let archiveOrder = c.messages.compactMap { restoredByID[$0.id] ?? existingMessages[$0.id] }
                _ = ConversationTree.linkHistory(archiveOrder, preserving: localIDs)
            }
            conversation.recomputeSummary()
        }
    }
}
