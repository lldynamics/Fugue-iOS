import Foundation
import SwiftData


extension BackupService {
    // MARK: Import

    static func stageImportFile(from url: URL, maximumBytes: Int = maximumFileBytes) throws -> URL {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize else {
            throw BackupError.unrecognizedFormat
        }
        guard size <= maximumBytes else { throw BackupError.fileTooLarge }
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-import-\(UUID().uuidString).backup")
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: staged.path, contents: nil,
                                             attributes: [.protectionKey: FileProtectionType.complete]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let output = try FileHandle(forWritingTo: staged)
            defer { try? output.close() }
            var remaining = maximumBytes
            while let chunk = try input.read(upToCount: min(256 * 1024, remaining + 1)), !chunk.isEmpty {
                try Task.checkCancellation()
                guard chunk.count <= remaining else { throw BackupError.fileTooLarge }
                try output.write(contentsOf: chunk)
                remaining -= chunk.count
            }
            try Task.checkCancellation()
            return staged
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
    }

    static func decodeFile(at url: URL, staging: BackupBlobStaging? = nil) throws -> DecodedBackup {
        if ZIPFoundationContainerReader.isZipFile(at: url) {
            let payload = try FugueV2Packager.readStreamingArchiveFile(at: url, password: nil, casStore: staging?.store ?? .shared)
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
        // Count model records before JSONDecoder constructs the backup object graph.
        do {
            _ = try decoder.decode(JSONImportShape.self, from: data)
        } catch let error as BackupError {
            throw error
        } catch {
            throw BackupError.unrecognizedFormat
        }
        if var archive = try? decoder.decode(BackupArchive.self, from: data) {
            guard archive.formatVersion <= BackupArchive.currentFormatVersion else {
                throw BackupError.newerFormat(archive.formatVersion)
            }
            for index in archive.conversations.indices {
                archive.conversations[index].assistanceSettings = archive.conversations[index].assistanceSettings?.forPersonaBackup
            }
            var content = InlineContent(exportStore: nil, remaining: maximumFileBytes)
            try content.prepare(&archive)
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

    struct JSONImportShape: Decodable {
        enum Key: String, CodingKey {
            case archive, versionedArchive, formatVersion, conversations, hotConversations, messages, assistanceMetadata, revisions, attachments
            case providers, presets, requests, memories, books, annotations, tombstones
            case personaProfiles, shelfPositions, memoryCollections, blindCases, capabilityProbes, mcpServers
        }

        let recordsUsed: Int
        let revisionsUsed: Int

        init(from decoder: Decoder) throws {
            var records = maximumJSONImportRecords
            var revisionsLeft = maximumArchiveRevisions
            if let root = try? decoder.container(keyedBy: Key.self) {
                let archive: KeyedDecodingContainer<Key>
                if root.contains(.versionedArchive) {
                    archive = try root.nestedContainer(keyedBy: Key.self, forKey: .versionedArchive)
                } else if root.contains(.archive) {
                    archive = try root.nestedContainer(keyedBy: Key.self, forKey: .archive)
                } else {
                    archive = root
                }
                let version = try archive.decode(Int.self, forKey: .formatVersion)
                guard version <= BackupArchive.currentFormatVersion else { throw BackupError.newerFormat(version) }
                for key in [Key.providers, .presets, .requests, .memories, .books, .annotations, .tombstones,
                            .personaProfiles, .shelfPositions, .memoryCollections, .blindCases, .capabilityProbes, .mcpServers] {
                    if archive.contains(key), try !archive.decodeNil(forKey: key) {
                        let items = try archive.nestedUnkeyedContainer(forKey: key)
                        try Self.count(items, limit: records, budget: &records)
                    }
                }
                let key: Key = archive.contains(.hotConversations) ? .hotConversations : .conversations
                var conversations = try archive.nestedUnkeyedContainer(forKey: key)
                try Self.checkConversations(&conversations, records: &records, revisionsLeft: &revisionsLeft, legacy: false)
            } else {
                var conversations = try decoder.unkeyedContainer()
                try Self.checkConversations(&conversations, records: &records, revisionsLeft: &revisionsLeft, legacy: true)
            }
            recordsUsed = maximumJSONImportRecords - records
            revisionsUsed = maximumArchiveRevisions - revisionsLeft
        }

        private static func count(_ items: any UnkeyedDecodingContainer, limit: Int, budget: inout Int) throws {
            guard let count = items.count, count <= limit, count <= budget else { throw BackupError.fileTooLarge }
            budget -= count
        }

        private static func checkConversations(_ conversations: inout any UnkeyedDecodingContainer, records: inout Int,
                                               revisionsLeft: inout Int, legacy: Bool) throws {
            try count(conversations, limit: records, budget: &records)
            while !conversations.isAtEnd {
                let conversation = try conversations.nestedContainer(keyedBy: Key.self)
                var messages = try conversation.nestedUnkeyedContainer(forKey: .messages)
                guard (messages.count ?? Int.max) <= maximumImportedMessagesPerConversation else {
                    throw BackupError.conversationMessageLimit
                }
                try count(messages, limit: records, budget: &records)
                guard !legacy else { continue }
                while !messages.isAtEnd {
                    let message = try messages.nestedContainer(keyedBy: Key.self)
                    let attachments = try message.nestedUnkeyedContainer(forKey: .attachments)
                    try count(attachments, limit: AttachmentProcessor.maximumAttachmentCount, budget: &records)
                    if message.contains(.assistanceMetadata), try !message.decodeNil(forKey: .assistanceMetadata) {
                        let meta = try message.nestedContainer(keyedBy: Key.self, forKey: .assistanceMetadata)
                        if meta.contains(.revisions), try !meta.decodeNil(forKey: .revisions) {
                            var revisions = try meta.nestedUnkeyedContainer(forKey: .revisions)
                            try count(revisions, limit: maximumRevisionsPerMessage, budget: &revisionsLeft)
                            while !revisions.isAtEnd {
                                let revision = try revisions.nestedContainer(keyedBy: Key.self)
                                if revision.contains(.attachments), try !revision.decodeNil(forKey: .attachments) {
                                    let items = try revision.nestedUnkeyedContainer(forKey: .attachments)
                                    try count(items, limit: AttachmentProcessor.maximumAttachmentCount, budget: &records)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    struct PostCommitSidecarUpdates {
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
           let failure = EnglishCoachStore.shared.loadFailure { throw failure }
        try context.save()
        try LedgerPriceRecovery.prepareForRead(in: context.container)
        if isPersistent {
            switch tombstonePolicy {
            case .enforce(let store): try PendingSyncDeletions.flush(in: context.container, to: store, knowledgeStore: knowledgeStore)
            case .ignore: try PendingSyncDeletions.flush(in: context.container, to: .shared, knowledgeStore: knowledgeStore)
            }
        }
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
                                         profileBase: profileBase, localBindings: localBindings,
                                         importBlobStore: staging?.store ?? .shared,
                                         providersAwaitingCredentials: providersAwaitingCredentials, profileScope: profileScope)
                if isPersistent {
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
                if let staging, case .full(let archive) = backup {
                    try staging.commit(archive: archive, drafts: stagedDrafts, bookDigests: sidecars.restoredBookDigests)
                }
            }
        } catch {
            context.rollback()
            throw error
        }

        // Publish immutable originals only for books whose import committed.
        for (id, digest) in sidecars.originalPDFs {
            let store = staging?.store ?? CASBlobStore.shared
            guard let data = store.loadData(forDigest: digest, maximumBytes: BookImporter.maximumFileBytes) else {
                throw BackupError.unrecognizedFormat
            }
            try BookPDFSourceStore.shared.save(pdfData: data, for: id)
        }

        // Only mutate sidecar stores after the SwiftData transaction has committed cleanly.
        if !sidecars.cachePrices.isEmpty {
            try? LedgerPriceRecovery.publish(in: context.container, notify: false)
        }
        if summary.requests > 0 || !sidecars.cachePrices.isEmpty {
            NotificationCenter.default.post(name: .fugueLedgerPricesCommitted, object: context.container)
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
                if !isPersistent { try knowledgeStore.removeFromMemoryCollections(Set(sidecars.deletedMemoryIDs)) }
                if case .ignore = tombstonePolicy {
                    summary.memoryCollections = try knowledgeStore.restoreMemoryCollections(archive.memoryCollections ?? [],
                                                                                           survivingIDs: sidecars.survivingMemoryIDs)
                }
            } catch { summary.memoryCollectionWriteFailed = true }
        }
        for presetID in sidecars.deletedPresetIDs {
            try? knowledgeStore.setBindings(volumes: [], memories: nil, for: presetID) {}
        }
        if isPersistent {
            for (chat, message) in sidecars.removedBookmarks { SpotlightIndexService.shared.removeMessage(conversationID: chat, messageID: message) }
        }
        for bookID in sidecars.deletedBookIDs {
            BackgroundPDFOCRQueue.shared.cancel(bookID: bookID, in: context.container)
            BookPDFSourceStore.shared.remove(volumeID: bookID)
            try? knowledgeStore.removeVolume(bookID)
            Task {
                await ProjectKnowledgeSearch.shared.invalidate(volumeID: bookID)
                if isPersistent {
                    await FullTextSearchIndex.shared.removeBookVolume(volumeID: bookID)
                }
            }
        }
        for id in sidecars.clearedHistoryIDs where isPersistent {
            RollingContextSummaryStore.shared.remove(for: id)
            SpotlightIndexService.shared.removeConversation(id: id)
            LiveActivityCoordinator.shared.dismissForDeletion(id)
        }
        for convID in sidecars.deletedConversationIDs {
            try? ChatDraftStore.shared.remove(convID)
            SpotlightIndexService.shared.removeConversation(id: convID)
            if isPersistent {
                LiveActivityCoordinator.shared.dismissForDeletion(convID)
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
            do { try EnglishCoachStore.shared.mergeImported(incomingEnglish) }
            catch { summary.englishCoachWriteFailed = true }
        }
        if case .full(let archive) = backup, isPersistent {
            if let incomingBlind = archive.blindCases, !incomingBlind.isEmpty {
                _ = try? BlindLibrary.mergeImported(incomingBlind)
            }
            if let incomingProbes = archive.capabilityProbes, !incomingProbes.isEmpty {
                CapabilityProbe.mergeImported(incomingProbes)
            }
            if let incomingMCP = archive.mcpServers, !incomingMCP.isEmpty {
                MCPServerStore.shared.mergeImported(incomingMCP)
            }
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
            if archive.friendMemories != nil || (enforcing && (!deletedPersonaIDs.isEmpty || !deletedBookIDs.isEmpty)) {
                do {
                    try targetFriendStore.mergeImported(
                        archive.friendMemories ?? FriendMemoryStore.PersistedState(),
                        deletedPersonaIDs: deletedPersonaIDs,
                        deletedBookIDs: deletedBookIDs,
                        enforcingTombstones: enforcing
                    )
                } catch { summary.friendMemoryWriteFailed = true }
            }
        }

        switch tombstonePolicy {
        case .enforce(let tombstoneStore):
            if isPersistent, !sidecars.deletedMemoryIDs.isEmpty || !sidecars.deletedConversationIDs.isEmpty || !sidecars.deletedSyncEntities.isEmpty {
                try PendingSyncDeletions.flush(in: context.container, to: tombstoneStore, knowledgeStore: knowledgeStore)
            }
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
        metadata.requestedSearchQuery = nil
        var reactingMembers = Set<UUID>()
        metadata.groupReactions = source.groupReactions.prefix(2).filter { reactingMembers.insert($0.memberID).inserted }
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
        let current = ConversationMutator.snapshotRevision(of: local)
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
        let insertAt = selected == nil ? metadata.revisions.count : max(0, metadata.revisions.count - 1)
        let indexesByID = Dictionary(metadata.revisions.indices.map { (metadata.revisions[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        let indexesByContent = Dictionary(grouping: metadata.revisions.indices, by: { metadata.revisions[$0].content })
        var newVersions: [MessageRevision] = []
        for incomingVersion in history + [remote] {
            var version = incomingVersion
            if promote && current.representsSameReply(as: version), current.knowledgeEvidence == version.knowledgeEvidence {
                version.claimChecks = ClaimCheckRecord.merging(current.claimChecks, version.claimChecks)
            }
            let isActive = (promote ? remote : current).representsSameReply(as: version)
            if !promote && isActive, current.knowledgeEvidence == version.knowledgeEvidence {
                let checks = ClaimCheckRecord.merging(metadata.claimChecks, version.claimChecks)
                if checks != metadata.claimChecks { metadata.claimChecks = checks; added = true }
            }
            if let index = indexesByID[version.id] ?? indexesByContent[version.content]?.first(where: { metadata.revisions[$0].representsSameReply(as: version) }) {
                guard metadata.revisions[index].representsSameReply(as: version),
                      metadata.revisions[index].knowledgeEvidence == version.knowledgeEvidence else { continue }
                let checks = ClaimCheckRecord.merging(metadata.revisions[index].claimChecks, version.claimChecks)
                if checks != metadata.revisions[index].claimChecks { metadata.revisions[index].claimChecks = checks; added = true }
                continue
            }
            guard version.hasContent, !isActive else { continue }
            if let index = newVersions.firstIndex(where: { $0.id == version.id || $0.representsSameReply(as: version) }) {
                guard newVersions[index].representsSameReply(as: version),
                      newVersions[index].knowledgeEvidence == version.knowledgeEvidence else { continue }
                newVersions[index].claimChecks = ClaimCheckRecord.merging(newVersions[index].claimChecks, version.claimChecks)
            } else {
                newVersions.append(version)
            }
        }
        if !newVersions.isEmpty {
            metadata.revisions.insert(contentsOf: newVersions, at: insertAt)
            if let index = metadata.activeRevisionIndex, index >= insertAt { metadata.activeRevisionIndex = index + newVersions.count }
            added = true
        }
        if promote {
            local.applyRevision(remote, metadata: &metadata)
            local.errorMessage = incoming.errorMessage
            local.latestRequest = incoming.latestRequestID.flatMap { requests[$0] }.flatMap {
                $0.messageID == local.id && $0.conversationID == local.conversation?.id ? $0 : nil
            }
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
