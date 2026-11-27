import Foundation
import SwiftData


extension BackupService {
    // MARK: Import

    static func decodeFile(at url: URL) throws -> DecodedBackup {
        if ZIPFoundationContainerReader.isZipFile(at: url) {
            let payload = try FugueV2Packager.readStreamingArchiveFile(at: url, password: nil, casStore: .shared)
            return .full(payload.archive)
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let fileSize = values.fileSize else {
            throw BackupError.unrecognizedFormat
        }
        try validateFileSize(fileSize)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumFileBytes + 1) ?? Data()
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> DecodedBackup {
        try validateFileSize(data.count)
        let decoder = makeDecoder()
        if var archive = try? decoder.decode(BackupArchive.self, from: data) {
            guard archive.formatVersion <= BackupArchive.currentFormatVersion else {
                throw BackupError.newerFormat(archive.formatVersion)
            }
            for index in archive.conversations.indices {
                archive.conversations[index].assistanceSettings = archive.conversations[index].assistanceSettings?.forPersonaBackup
            }
            return .full(archive)
        }
        if let legacy = try? decoder.decode([LegacyExportConversation].self, from: data) {
            return .legacy(legacy)
        }
        if let header = try? decoder.decode(FormatProbe.self, from: data),
           header.formatVersion > BackupArchive.currentFormatVersion {
            throw BackupError.newerFormat(header.formatVersion)
        }
        throw BackupError.unrecognizedFormat
    }

    struct FormatProbe: Decodable {
        let formatVersion: Int
    }

    struct PostCommitSidecarUpdates {
        var cachePrices: [UUID: CachePriceSnapshotStore.Pair] = [:]
        var presetKnowledgeBindings: [UUID: [UUID]] = [:]
        var presetMemoryBindings: [UUID: [UUID]] = [:]
        var updatedPresetKnowledgeBindings: [UUID: [UUID]] = [:]
        var updatedPresetMemoryBindings: [UUID: Set<UUID>?] = [:]
        var deletedConversationIDs: [UUID] = []
        var clearedHistoryIDs: [UUID] = []
        var enrichedBookIDs: [UUID] = []
        var deletedBookIDs: [UUID] = []
        var deletedPresetIDs: [UUID] = []
        var deletedMemoryIDs: [UUID] = []
        var survivingMemoryIDs = Set<UUID>()
        var deletedKeychainAccounts: [String] = []
        var incomingTombstones: [SyncTombstone] = []
        var clearedTombstones: [SyncTombstoneKey] = []
        var mergedTombstoneMap: [SyncTombstoneKey: Date] = [:]
        var manuallyRestoredItems: [(SyncEntityKind, UUID)] = []
    }

    @MainActor
    @discardableResult
    static func apply(
        _ backup: DecodedBackup,
        to context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstonePolicy: SyncTombstonePolicy = .ignore,
        friendMemoryStore: FriendMemoryStore? = nil,
        profileScope: String = "default"
    ) throws -> ImportSummary {
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        let isPersistent = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        try context.save()
        // All import work is synchronous on the main actor. Preserve earlier edits before
        // the transaction so a rollback affects only the incoming backup.
        var summary = ImportSummary()
        var sidecars = PostCommitSidecarUpdates()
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
                summary = try importData(backup, in: context, sidecars: &sidecars, tombstonePolicy: tombstonePolicy,
                                         profileBase: profileBase, localBindings: localBindings)
            }
        } catch {
            context.rollback()
            throw error
        }

        // Only mutate sidecar stores after the SwiftData transaction has committed cleanly.
        if !sidecars.cachePrices.isEmpty {
            CachePriceSnapshotStore.shared.setBatch(sidecars.cachePrices)
        }
        if case .full(let archive) = backup {
            let survivingPresetIDs = archive.presets.map(\.id).filter { !sidecars.deletedPresetIDs.contains($0) }
            do {
                for (presetID, volumes) in sidecars.updatedPresetKnowledgeBindings {
                    let memories = sidecars.updatedPresetMemoryBindings[presetID] ?? nil
                    try knowledgeStore.setBindings(volumes: volumes, memories: memories, for: presetID) {}
                }
                try knowledgeStore.restoreNewBindings(sidecars.presetKnowledgeBindings, memories: sidecars.presetMemoryBindings, retrying: Array(Set(survivingPresetIDs).union(sidecars.presetKnowledgeBindings.keys)))
            }
            catch { summary.knowledgeRestoreFailed = true }
            do {
                try knowledgeStore.removeFromMemoryCollections(Set(sidecars.deletedMemoryIDs))
                if case .ignore = tombstonePolicy {
                    summary.memoryCollections = try knowledgeStore.restoreMemoryCollections(archive.memoryCollections ?? [],
                                                                                           survivingIDs: sidecars.survivingMemoryIDs)
                }
            } catch { summary.memoryCollectionWriteFailed = true }
        }
        for presetID in sidecars.deletedPresetIDs {
            try? knowledgeStore.setBindings(volumes: [], memories: nil, for: presetID) {}
        }
        for bookID in sidecars.deletedBookIDs {
            try? knowledgeStore.removeVolume(bookID)
            Task {
                await ProjectKnowledgeSearch.shared.invalidate(volumeID: bookID)
                if isPersistent {
                    await FullTextSearchIndex.shared.removeBookVolume(volumeID: bookID)
                }
            }
        }
        for bookID in sidecars.enrichedBookIDs where isPersistent {
            Task {
                await ProjectKnowledgeSearch.shared.invalidate(volumeID: bookID)
                await BookReferenceSearch.shared.invalidate(bookID: bookID)
                try? await FullTextSearchIndex.shared.invalidateBookVolume(bookID)
            }
        }
        for id in sidecars.clearedHistoryIDs where isPersistent {
            RollingContextSummaryStore.shared.remove(for: id)
            SpotlightIndexService.shared.removeConversation(id: id)
        }
        for convID in sidecars.deletedConversationIDs {
            try? ChatDraftStore.shared.remove(convID)
            SpotlightIndexService.shared.removeConversation(id: convID)
            if isPersistent {
                RollingContextSummaryStore.shared.remove(for: convID)
                Task {
                    await FullTextSearchIndex.shared.removeConversation(convID)
                }
            }
        }
        for account in sidecars.deletedKeychainAccounts {
            KeychainService.shared.deleteSecret(account: account)
        }
        if case .full(let archive) = backup,
           let incomingEnglish = archive.englishCoach,
           !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            EnglishCoachStore.shared.mergeImported(incomingEnglish)
        }
        if case .full(let archive) = backup,
           let targetFriendStore = friendMemoryStore ?? (isPersistent ? FriendMemoryStore.shared : nil) {
            let enforcing: Bool
            if case .enforce = tombstonePolicy { enforcing = true } else { enforcing = false }
            let clearedSet = Set(sidecars.clearedTombstones)
            let activeTombstoneKeys = sidecars.mergedTombstoneMap.keys.filter { !clearedSet.contains($0) }
            let deletedPersonaIDs = Set(
                activeTombstoneKeys
                    .filter { $0.kind == .personaProfile }
                    .map(\.id)
            )
            let deletedBookIDs = Set(sidecars.deletedBookIDs).union(
                activeTombstoneKeys
                    .filter { $0.kind == .book }
                    .map(\.id)
            )
            if let incomingFriendMemories = archive.friendMemories {
                targetFriendStore.mergeImported(
                    incomingFriendMemories,
                    deletedPersonaIDs: deletedPersonaIDs,
                    deletedBookIDs: deletedBookIDs,
                    enforcingTombstones: enforcing
                )
            } else if enforcing && (!deletedPersonaIDs.isEmpty || !deletedBookIDs.isEmpty) {
                targetFriendStore.mergeImported(
                    FriendMemoryStore.PersistedState(),
                    deletedPersonaIDs: deletedPersonaIDs,
                    deletedBookIDs: deletedBookIDs,
                    enforcingTombstones: true
                )
            }
        }

        switch tombstonePolicy {
        case .enforce(let tombstoneStore):
            tombstoneStore.merge(sidecars.incomingTombstones, removing: sidecars.clearedTombstones)
            if let incomingProfileBase {
                guard !summary.knowledgeRestoreFailed else { throw BackupError.storageUnavailable }
                try tombstoneStore.profileBaselines.record(incomingProfileBase, scope: profileScope)
            }

        case .ignore:
            // Manual backup restore: clear stale local tombstones for items explicitly restored on persistent stores.
            if isPersistent && !sidecars.manuallyRestoredItems.isEmpty {
                SyncTombstoneStore.shared.removeTombstones(sidecars.manuallyRestoredItems)
            }
        }
        return summary
    }

    static func mergeExistingProvider(
        _ incoming: ProviderBackup,
        into local: ProviderConfig,
        enforcingTombstones: Bool
    ) -> Bool {
        var changed = false
        // Never overwrite baseURL, protocolRaw, or customHeaders on an existing local provider so
        // local Keychain credentials stay bound to their approved destination.
        if enforcingTombstones, let incomingUpdated = incoming.updatedAt, incomingUpdated > local.updatedAt {
            if local.name != incoming.name { local.name = incoming.name; changed = true }
            if local.iconSymbol != incoming.iconSymbol { local.iconSymbol = incoming.iconSymbol; changed = true }
            if local.accentHex != incoming.accentHex { local.accentHex = incoming.accentHex; changed = true }
            if local.sortOrder != incoming.sortOrder { local.sortOrder = incoming.sortOrder; changed = true }
            if local.notes != incoming.notes { local.notes = incoming.notes; changed = true }
            let deduplicatedIncoming = ProviderConfig.deduplicated(incoming.models)
            if local.models != deduplicatedIncoming {
                local.models = deduplicatedIncoming
                changed = true
            }
            if !incoming.isEnabled && local.isEnabled {
                local.isEnabled = false
                changed = true
            }
            local.updatedAt = incomingUpdated
            return changed
        }

        // Backfill missing pricing on matching models (and missing model entries during sync) non-destructively.
        let incomingByID = Dictionary(ProviderConfig.deduplicated(incoming.models).map { ($0.id, $0) },
                                      uniquingKeysWith: { first, _ in first })
        var updatedModels = local.models
        var modelsMutated = false
        for idx in updatedModels.indices {
            guard let remoteSpec = incomingByID[updatedModels[idx].id] else { continue }
            if updatedModels[idx].audioRates == nil, let rates = remoteSpec.audioRates,
               updatedModels[idx].priceCurrency == nil || updatedModels[idx].priceCurrency == remoteSpec.priceCurrency {
                updatedModels[idx].audioRates = rates
                updatedModels[idx].priceCurrency = remoteSpec.priceCurrency
                modelsMutated = true
            }
            let sameOrEmptyCurrency = updatedModels[idx].priceCurrency == nil || updatedModels[idx].priceCurrency == remoteSpec.priceCurrency
            if sameOrEmptyCurrency {
                if updatedModels[idx].inputPricePerMillion == nil, let price = remoteSpec.inputPricePerMillion {
                    updatedModels[idx].inputPricePerMillion = price
                    updatedModels[idx].priceCurrency = remoteSpec.priceCurrency
                    modelsMutated = true
                }
                if updatedModels[idx].outputPricePerMillion == nil, let price = remoteSpec.outputPricePerMillion {
                    updatedModels[idx].outputPricePerMillion = price
                    updatedModels[idx].priceCurrency = remoteSpec.priceCurrency
                    modelsMutated = true
                }
                if updatedModels[idx].cacheReadPricePerMillion == nil, let price = remoteSpec.cacheReadPricePerMillion {
                    updatedModels[idx].cacheReadPricePerMillion = price
                    updatedModels[idx].priceCurrency = remoteSpec.priceCurrency
                    modelsMutated = true
                }
                if updatedModels[idx].cacheWritePricePerMillion == nil, let price = remoteSpec.cacheWritePricePerMillion {
                    updatedModels[idx].cacheWritePricePerMillion = price
                    updatedModels[idx].priceCurrency = remoteSpec.priceCurrency
                    modelsMutated = true
                }
                if updatedModels[idx].longContextInputPricePerMillion == nil, let price = remoteSpec.longContextInputPricePerMillion {
                    updatedModels[idx].longContextInputPricePerMillion = price
                    updatedModels[idx].priceCurrency = remoteSpec.priceCurrency
                    modelsMutated = true
                }
                if updatedModels[idx].longContextOutputPricePerMillion == nil, let price = remoteSpec.longContextOutputPricePerMillion {
                    updatedModels[idx].longContextOutputPricePerMillion = price
                    updatedModels[idx].priceCurrency = remoteSpec.priceCurrency
                    modelsMutated = true
                }
                if updatedModels[idx].longContextCachedInputPricePerMillion == nil, let price = remoteSpec.longContextCachedInputPricePerMillion {
                    updatedModels[idx].longContextCachedInputPricePerMillion = price
                    updatedModels[idx].priceCurrency = remoteSpec.priceCurrency
                    modelsMutated = true
                }
                if updatedModels[idx].priceSource == nil, let source = remoteSpec.priceSource {
                    updatedModels[idx].priceSource = source
                    modelsMutated = true
                }
            }
        }
        if enforcingTombstones {
            let knownIDs = Set(updatedModels.map(\.id))
            for spec in ProviderConfig.deduplicated(incoming.models) where !knownIDs.contains(spec.id) {
                updatedModels.append(spec)
                modelsMutated = true
            }
        }
        if modelsMutated {
            let previousUpdatedAt = local.updatedAt
            local.models = updatedModels
            if !enforcingTombstones {
                local.updatedAt = previousUpdatedAt
            }
            changed = true
        }
        return changed
    }

    static func mergeExistingPreset(_ incoming: PresetBackup, into local: AssistantPreset) -> Bool {
        var changed = false
        if local.name != incoming.name { local.name = incoming.name; changed = true }
        if local.iconEmoji != incoming.iconEmoji { local.iconEmoji = incoming.iconEmoji; changed = true }
        if local.subtitle != incoming.subtitle { local.subtitle = incoming.subtitle; changed = true }
        if local.systemPrompt != incoming.systemPrompt { local.systemPrompt = incoming.systemPrompt; changed = true }
        if local.temperature != incoming.temperature { local.temperature = incoming.temperature; changed = true }
        if local.useCustomTemperature != incoming.useCustomTemperature { local.useCustomTemperature = incoming.useCustomTemperature; changed = true }
        if local.topP != incoming.topP { local.topP = incoming.topP; changed = true }
        if local.maxOutputTokens != incoming.maxOutputTokens { local.maxOutputTokens = incoming.maxOutputTokens; changed = true }
        if local.contextMessageLimit != incoming.contextMessageLimit { local.contextMessageLimit = incoming.contextMessageLimit; changed = true }
        if local.enableThinking != incoming.enableThinking { local.enableThinking = incoming.enableThinking; changed = true }
        if local.thinkingBudgetTokens != incoming.thinkingBudgetTokens { local.thinkingBudgetTokens = incoming.thinkingBudgetTokens; changed = true }
        if local.sortOrder != incoming.sortOrder { local.sortOrder = incoming.sortOrder; changed = true }
        return changed
    }

    static func mergePDFPages(_ incoming: BookVolume.Snapshot, into local: BookVolume) throws -> Int? {
        let incomingChapters = incoming.resolvedChapters()
        guard BookVolume.Snapshot.isPDFManuscript(incomingChapters) else { return nil }
        let existing = (try? local.loadChapters()) ?? []
        guard BookVolume.Snapshot.isPDFManuscript(existing) else { return nil }
        let localStyle = existing.first.flatMap { BackgroundPDFOCRQueue.PageTitleStyle.detect(from: $0.title) } ?? .simplifiedChinese
        var pages: [Int: BookChapter] = [:]
        for chapter in existing {
            if let page = BackgroundPDFOCRQueue.extractPageNumber(from: chapter.title), pages[page] == nil {
                pages[page] = chapter
            }
        }
        for chapter in incomingChapters {
            guard let page = BackgroundPDFOCRQueue.extractPageNumber(from: chapter.title) else { continue }
            if pages[page] == nil {
                var normalized = chapter
                normalized.title = localStyle.format(page: page)
                pages[page] = normalized
            }
        }
        guard pages.count != existing.count else { return nil }
        let merged = pages.sorted { $0.key < $1.key }.map(\.value)
        let data = try BookManuscript(title: local.title, chapters: merged).encoded()
        try local.setChapters(merged, canonicalByteCount: data.count)
        return merged.count
    }

    static func mergeOrganization(_ incoming: ConversationBackup, into local: Conversation) -> Bool {
        let remote = incoming.organizationEdits ?? .init()
        var edits = local.backupState.organizationEdits ?? .init()
        // Exports without per-field clocks can still be compared with the last common snapshot.
        // An untracked local edit wins a conflict; a newer remote edit wins if the field was untouched.
        let base = local.backupState.lastImportedOrganization
        let newer = incoming.updatedAt > local.updatedAt
        func accept(_ remote: TimeInterval?, _ localTime: TimeInterval?, unchanged: Bool) -> Bool {
            if let remote { return remote > (localTime ?? -.infinity) && (localTime != nil || base == nil || unchanged) }
            return localTime == nil && newer && unchanged
        }
        var changed = false
        if accept(remote.title, edits.title, unchanged: base.map { $0.title == local.title } ?? (local.messages.isEmpty || Conversation.isDefaultTitle(local.title))) {
            changed = local.title != incoming.title || edits.title != remote.title
            local.title = incoming.title
            edits.title = remote.title
        }
        if accept(remote.pin, edits.pin, unchanged: base.map { $0.isPinned == local.isPinned } ?? local.messages.isEmpty) {
            changed = changed || local.isPinned != incoming.isPinned || edits.pin != remote.pin
            local.isPinned = incoming.isPinned
            edits.pin = remote.pin
        }
        if accept(remote.tag, edits.tag, unchanged: base.map { $0.folderTag == local.folderTag } ?? local.messages.isEmpty) {
            changed = changed || local.folderTag != incoming.folderTag || edits.tag != remote.tag
            local.folderTag = incoming.folderTag
            edits.tag = remote.tag
        }
        if edits != .init(), edits != local.backupState.organizationEdits { local.backupState.organizationEdits = edits }
        if newer { local.backupState.lastImportedOrganization = incoming.organization }
        return changed
    }

    static func sanitizedRestoredMetadata(_ source: AssistanceMetadata) -> AssistanceMetadata {
        var metadata = source
        metadata.knowledgeEvidence = sanitized(source.knowledgeEvidence)
        metadata.bookReply = sanitized(source.bookReply)
        metadata.revisions = source.revisions.map { item in
            var revision = item
            revision.knowledgeEvidence = sanitized(item.knowledgeEvidence)
            revision.bookReply = sanitized(item.bookReply)
            revision.attachments = item.attachments.map(\.withBoundedImagePayload)
            revision.promptTokens = LLMUsage.valid(item.promptTokens)
            revision.completionTokens = LLMUsage.valid(item.completionTokens)
            revision.cachedTokens = LLMUsage.valid(item.cachedTokens)
            revision.latencyMs = LLMUsage.valid(item.latencyMs)
            revision.thinkingDurationMs = LLMUsage.valid(item.thinkingDurationMs)
            return revision
        }
        if let index = source.activeRevisionIndex, !source.revisions.indices.contains(index) { metadata.activeRevisionIndex = nil }
        return metadata
    }

    static func sanitized(_ source: KnowledgeEvidence?) -> KnowledgeEvidence? {
        guard var evidence = source else { return nil }
        for i in evidence.passages.indices {
            let original = evidence.passages[i]
            let location = ReadingCitation.validLocation(index: original.chapterIndex, offset: original.utf16Offset)
            evidence.passages[i].chapterIndex = location?.index
            evidence.passages[i].utf16Offset = location?.offset
        }
        return evidence
    }

    static func sanitized(_ source: BookReplyEvidence?) -> BookReplyEvidence? {
        guard let source else { return nil }
        let excerpts = source.excerpts.map { original in
            let location = ReadingCitation.validLocation(index: original.chapterIndex, offset: original.utf16Offset)
            var excerpt = original
            excerpt.chapterIndex = location?.index
            excerpt.utf16Offset = location?.offset
            return excerpt
        }
        return BookReplyEvidence(name: source.name, title: source.title, excerpts: excerpts)
    }

    @MainActor
    static func mergeReplies(_ incoming: MessageBackup, into local: ChatMessage,
                                     metadata: inout AssistanceMetadata, requests: [UUID: RequestRecord]) -> Bool {
        guard local.role == .assistant, incoming.role == local.roleRaw, !local.isStreaming else { return false }
        let remoteMeta = sanitizedRestoredMetadata(incoming.assistanceMetadata ?? AssistanceMetadata())
        let remote = MessageRevision(content: incoming.content, reasoningContent: incoming.reasoningContent,
                                     attachments: incoming.attachments.map(\.withBoundedImagePayload), providerID: incoming.providerID,
                                     providerName: incoming.providerName, modelID: incoming.modelID,
                                     modelDisplayName: incoming.modelDisplayName, accentHex: incoming.accentHex,
                                     promptTokens: LLMUsage.valid(incoming.promptTokens), completionTokens: LLMUsage.valid(incoming.completionTokens),
                                     cachedTokens: LLMUsage.valid(incoming.cachedTokens), latencyMs: LLMUsage.valid(incoming.latencyMs),
                                     thinkingDurationMs: LLMUsage.valid(incoming.thinkingDurationMs), finishReason: incoming.finishReason,
                                     isPersonaSimulation: remoteMeta.isPersonaSimulation, bookReply: remoteMeta.bookReply, personaExcerpts: remoteMeta.personaExcerpts,
                                     privateSpeaker: remoteMeta.privateSpeaker, knowledgeEvidence: remoteMeta.knowledgeEvidence,
                                     claimChecks: remoteMeta.claimChecks, createdAt: incoming.createdAt)
        let current = ChatEngine.snapshotRevision(of: local)
        let history = remoteMeta.revisions
        let promote = metadata.activeRevisionIndex == nil && remoteMeta.activeRevisionIndex == nil &&
            remote.hasContent && !current.representsSameReply(as: remote) &&
            (!current.hasContent || history.contains { $0.representsSameReply(as: current) })
        var added = false
        if let index = metadata.activeRevisionIndex, !metadata.revisions.indices.contains(index) {
            metadata.activeRevisionIndex = nil
            added = true
        }
        let selected = metadata.activeRevisionIndex
        var insertAt = selected == nil ? metadata.revisions.count : max(0, metadata.revisions.count - 1)
        for incomingVersion in history + [remote] {
            var version = incomingVersion
            if promote && current.representsSameReply(as: version) {
                version.claimChecks = ClaimCheckRecord.merging(current.claimChecks, version.claimChecks)
            }
            let isActive = (promote ? remote : current).representsSameReply(as: version)
            if !promote && isActive {
                let checks = ClaimCheckRecord.merging(metadata.claimChecks, version.claimChecks)
                if checks != metadata.claimChecks { metadata.claimChecks = checks; added = true }
            }
            if let index = metadata.revisions.firstIndex(where: { $0.id == version.id || $0.representsSameReply(as: version) }) {
                let checks = ClaimCheckRecord.merging(metadata.revisions[index].claimChecks, version.claimChecks)
                if checks != metadata.revisions[index].claimChecks { metadata.revisions[index].claimChecks = checks; added = true }
                continue
            }
            guard version.hasContent, !isActive else { continue }
            metadata.revisions.insert(version, at: insertAt)
            if let index = metadata.activeRevisionIndex, index >= insertAt { metadata.activeRevisionIndex = index + 1 }
            insertAt += 1
            added = true
        }
        if promote {
            local.applyRevision(remote, metadata: &metadata)
            local.errorMessage = incoming.errorMessage
            local.latestRequest = incoming.latestRequestID.flatMap { requests[$0] }
            metadata.knowledgeEvidence = remoteMeta.knowledgeEvidence
            metadata.search = remoteMeta.search
            metadata.toolCalls = remoteMeta.toolCalls
        }
        return added || promote
    }

    static func restoredConversation(_ c: ConversationBackup, exportedAt: Date) throws -> Conversation {
        let conversation = Conversation(
            id: c.id, title: c.title, isPinned: c.isPinned, assistantID: c.assistantID,
            assistantEmoji: c.assistantEmoji, systemPrompt: c.systemPrompt,
            temperature: c.temperature, useCustomTemperature: c.useCustomTemperature,
            topP: c.topP, maxOutputTokens: c.maxOutputTokens,
            contextMessageLimit: c.contextMessageLimit, enableThinking: c.enableThinking,
            thinkingBudgetTokens: c.thinkingBudgetTokens, isArenaMode: c.isArenaMode,
            primaryTarget: c.primaryTarget, arenaTargets: c.arenaTargets
        )
        if let settings = c.assistanceSettings {
            conversation.assistanceSettings = settings
        }
        conversation.backupState.organizationEdits = c.organizationEdits
        conversation.backupState.legacyImportID = c.legacyImportID
        conversation.backupState.messageChanges = c.messageChanges
        conversation.backupState.lastImportedOrganization = c.organization
        conversation.backupState.lastImportedSettings = .init(digest: try c.configurationDigest(), exportedAt: exportedAt)
        conversation.activeLeafMessageID = c.activeLeafMessageID
        conversation.folderTag = c.folderTag
        conversation.createdAt = c.createdAt
        conversation.updatedAt = c.updatedAt
        return conversation
    }
}
