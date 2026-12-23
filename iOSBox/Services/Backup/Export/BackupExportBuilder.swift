import Foundation
import FugueCore
import FugueLLM
import FuguePersistence
import os
import SwiftData

/// Snapshot and export pipeline building consistent `BackupArchive` and `EncryptedBackupFullPayload`
/// snapshots across SwiftData and sidecar stores without mixing saves.
enum BackupExportBuilder {
    struct V2Snapshot {
        let payload: EncryptedBackupFullPayload
        let mcpGeneration: UInt64?
    }

    struct SidecarSnapshot {
        let bindings: [String: [UUID]]
        let memoryCollections: [NamedMemoryCollection]
        let includeMemoryCollections: Bool
        let tombstones: [SyncTombstone]
        let restorations: [SyncRestoration]
        let english: CoachPersistedState?
        let friendMemories: FriendMemoryStore.PersistedState?
        let blindCases: [BlindCase]?
        let capabilityProbes: [CapabilityProbe.Snapshot]?
        let mcpServers: [MCPServerConfig]?
        let hasDraft: @Sendable (UUID) -> Bool
    }

    static func presetSnapshot(_ p: AssistantPreset, bindings: [String: [UUID]]) -> PresetBackup {
        let volumes = bindings[p.id.uuidString] ?? []
        return PresetBackup(
            id: p.id, name: p.name, iconEmoji: p.iconEmoji, subtitle: p.subtitle,
            systemPrompt: p.systemPrompt, temperature: p.temperature,
            useCustomTemperature: p.useCustomTemperature, topP: p.topP,
            maxOutputTokens: p.maxOutputTokens, contextMessageLimit: p.contextMessageLimit,
            enableThinking: p.enableThinking, thinkingBudgetTokens: p.thinkingBudgetTokens,
            isBuiltIn: p.isBuiltIn, sortOrder: p.sortOrder,
            knowledgeVolumeIDs: volumes.isEmpty ? nil : volumes,
            memoryIDs: bindings[PresetKnowledgeStore.memoryKey(p.id)]?.sorted { $0.uuidString < $1.uuidString }
        )
    }

    @MainActor
    static func captureSidecars(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore,
        tombstoneStore: SyncTombstoneStore?,
        friendMemoryStore: FriendMemoryStore?
    ) throws -> SidecarSnapshot {
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        try LedgerPriceRecovery.prepareForRead(in: context.container)
        if let tombstoneStore {
            try PendingSyncDeletions.flush(in: context.container, to: tombstoneStore, knowledgeStore: knowledgeStore)
        }
        let isPersistent = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        let hasDraft: @Sendable (UUID) -> Bool
        if isPersistent {
            hasDraft = ChatDraftStore.shared.backupDraftPresence()
        } else {
            hasDraft = { _ in false }
        }
        if isPersistent { try MCPServerStore.shared.requireAvailableForBackup() }
        let includeCollections = tombstoneStore == nil
        return SidecarSnapshot(
            bindings: try knowledgeStore.readableBindings(),
            memoryCollections: includeCollections ? try knowledgeStore.memoryCollections() : [],
            includeMemoryCollections: includeCollections,
            tombstones: try tombstoneStore?.allTombstones() ?? [],
            restorations: try tombstoneStore?.activeRestorations() ?? [],
            english: isPersistent ? try CoachRuntime.shared.snapshotForBackup() : nil,
            friendMemories: try (friendMemoryStore ?? (isPersistent ? .shared : nil))?.exportState(),
            blindCases: isPersistent ? nonEmpty((try? LegacyModelEvaluations.read()) ?? []) : nil,
            capabilityProbes: isPersistent ? nonEmpty(CapabilityProbe.exportAll()) : nil,
            mcpServers: isPersistent ? nonEmpty(MCPServerStore.shared.exportSanitizedServers()) : nil,
            hasDraft: hasDraft
        )
    }

    private static func nonEmpty<T>(_ items: [T]) -> [T]? {
        items.isEmpty ? nil : items
    }

    @MainActor
    static func makeArchive(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstoneStore: SyncTombstoneStore? = nil,
        friendMemoryStore: FriendMemoryStore? = nil
    ) throws -> BackupArchive {
        let sidecars = try captureSidecars(
            context: context,
            knowledgeStore: knowledgeStore,
            tombstoneStore: tombstoneStore,
            friendMemoryStore: friendMemoryStore
        )
        return try archive(context: context, sidecars: sidecars, includeChapters: true, casStore: .shared)
    }

    static func payloadWithSecrets(archive: BackupArchive, context: ModelContext,
                                   mcpTokensSnapshot: [String: String]? = nil,
                                   read: (String) -> KeychainService.SecretReadState = KeychainService.shared.readSecretState(account:)) throws -> EncryptedBackupFullPayload {
        func secret(_ account: String) throws -> String {
            switch read(account) {
            case .value(let value): return value
            case .missing: return ""
            case .unavailable: throw BackupError.credentialsUnavailable
            }
        }

        let providers = try context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))

        let bundles: [BackupProviderSecretBundle] = try providers.map { p in
            var headerSecrets: [String: String] = [:]
            for header in p.customHeaders {
                if header.isSecret {
                    let secret = try secret(
                        KeychainService.headerAccount(providerID: p.credentialID, headerID: header.id)
                    )
                    if !secret.isEmpty {
                        headerSecrets[header.id.uuidString] = secret
                    }
                } else if CustomHeader.looksSensitive(header.key) && !header.value.isEmpty {
                    headerSecrets[header.id.uuidString] = header.value
                }
            }
            let key = p.usesChatGPTPlan ? "" : try secret(p.credentialID.uuidString)
            let raw = try secret(KeychainService.extraKeysAccount(providerID: p.credentialID))
            let extras: [String]
            do { extras = try KeychainService.decodeExtraAPIKeys(raw).filter(p.matchesIssuer) }
            catch { throw BackupError.credentialsUnavailable }
            let customTimeout = p.idleTimeoutSeconds
            return BackupProviderSecretBundle(
                providerID: p.id,
                rawBaseURL: p.baseURL,
                isEnabled: p.isEnabled,
                apiKey: p.matchesIssuer(key) ? key : "",
                extraAPIKeys: extras.isEmpty ? nil : extras,
                idleTimeoutSeconds: customTimeout > 0 ? customTimeout : nil,
                secretHeaders: headerSecrets
            )
        }

        let tavilyKey = try secret(TavilySearchClient.keychainAccount)
        let extraSearch = try WebSearchClient.exportExtraSearchSecrets(read: secret)
        let searxngURL = WebSearchClient.searxngBaseURL()
        let isPersistent = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        let mcpTokens = isPersistent ? try (mcpTokensSnapshot ?? MCPServerStore.exportBearerTokens(for: archive.mcpServers ?? [])) : [:]
        return EncryptedBackupFullPayload(
            archive: archive,
            providerSecrets: bundles,
            tavilyAPIKey: tavilyKey,
            extraSearchSecrets: extraSearch.isEmpty ? nil : extraSearch,
            searxngBaseURL: searxngURL.isEmpty ? nil : searxngURL,
            mcpBearerTokens: mcpTokens.isEmpty ? nil : mcpTokens
        )
    }

    @MainActor
    static func makeExportPayload(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstoneStore: SyncTombstoneStore? = nil,
        draftStore: ChatDraftStore? = nil
    ) throws -> EncryptedBackupFullPayload {
        let archive = try makeArchive(
            context: context,
            knowledgeStore: knowledgeStore,
            tombstoneStore: tombstoneStore
        )
        var payload = try payloadWithSecrets(archive: archive, context: context)
        payload.drafts = try draftStore?.snapshots(for: archive.conversations.map(\.id))
        return payload
    }

    @MainActor
    static func makeV2Payload(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstoneStore: SyncTombstoneStore? = nil,
        includeSecrets: Bool,
        draftStore: ChatDraftStore? = nil,
        casStore: CASBlobStore = .shared
    ) async throws -> EncryptedBackupFullPayload {
        try await makeV2Snapshot(context: context, knowledgeStore: knowledgeStore, tombstoneStore: tombstoneStore,
                                 includeSecrets: includeSecrets, draftStore: draftStore, casStore: casStore).payload
    }

    @MainActor
    static func makeV2Snapshot(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstoneStore: SyncTombstoneStore? = nil,
        includeSecrets: Bool,
        draftStore: ChatDraftStore? = nil,
        casStore: CASBlobStore = .shared
    ) async throws -> V2Snapshot {
        try await stableSnapshot(in: context) { container in
            let sidecars = try captureSidecars(
                context: context,
                knowledgeStore: knowledgeStore,
                tombstoneStore: tombstoneStore,
                friendMemoryStore: nil
            )
            let isPersistent = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
            let mcpGeneration = isPersistent && includeSecrets ? MCPServerStore.shared.authorizationGeneration : nil
            let mcpTokens = isPersistent && includeSecrets
                ? try MCPServerStore.exportBearerTokens(for: sidecars.mcpServers ?? []) : [:]
            let worker = Task.detached(priority: .utility) {
                let reader = ModelContext(container)
                reader.autosaveEnabled = false
                var snapshot = try archive(context: reader, sidecars: sidecars, includeChapters: false, casStore: casStore)
                if includeSecrets {
                    if sidecars.includeMemoryCollections { try snapshot.captureWorkspace(in: reader) }
                    return try payloadWithSecrets(archive: snapshot, context: reader, mcpTokensSnapshot: mcpTokens)
                }
                snapshot.removePrivateSubscriptionURLs()
                return EncryptedBackupFullPayload(archive: snapshot, providerSecrets: [], tavilyAPIKey: "")
            }
            var payload = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            if let mcpGeneration, MCPServerStore.shared.authorizationGeneration != mcpGeneration {
                throw AppCompliance.RequestChanged()
            }
            if includeSecrets { payload.drafts = try await draftStore?.archiveSnapshots(for: payload.archive.conversations.map(\.id)) }
            if let mcpGeneration, MCPServerStore.shared.authorizationGeneration != mcpGeneration {
                throw AppCompliance.RequestChanged()
            }
            try Task.checkCancellation()
            return V2Snapshot(payload: payload, mcpGeneration: mcpGeneration)
        }
    }

    /// A save in this container can change relationships between fetches. Retry the complete
    /// value snapshot (including its sidecars) instead of publishing rows from different saves.
    @MainActor
    static func stableSnapshot<T>(in context: ModelContext, build: @MainActor (ModelContainer) async throws -> T) async throws -> T {
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        let container = context.container
        for _ in 0..<3 {
            try Task.checkCancellation()
            if context.hasChanges { try context.save() }
            let changed = OSAllocatedUnfairLock(initialState: false)
            let saves = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { note in
                if let writer = note.object as? ModelContext, writer.container === container {
                    changed.withLock { $0 = true }
                }
            }
            defer { NotificationCenter.default.removeObserver(saves) }
            do {
                let value = try await build(container)
                if !changed.withLock({ $0 }) { return value }
            } catch {
                try Task.checkCancellation()
                if error is CancellationError || !changed.withLock({ $0 }) { throw error }
            }
        }
        throw BackupError.snapshotChanged
    }

    static func archive(
        context: ModelContext,
        sidecars: SidecarSnapshot,
        includeChapters: Bool,
        casStore: CASBlobStore
    ) throws -> BackupArchive {
        let providers = try context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))
        let presets = try context.fetch(FetchDescriptor<AssistantPreset>(sortBy: [SortDescriptor(\.sortOrder)]))
        func rows<T: PersistentModel>(_ descriptor: FetchDescriptor<T>, batchSize: Int) throws -> AnySequence<T> {
            guard !context.hasChanges else { return AnySequence(try context.fetch(descriptor)) }
            var committed = descriptor
            committed.includePendingChanges = false
            return AnySequence(try context.fetch(committed, batchSize: batchSize))
        }
        let conversations = try rows(FetchDescriptor<Conversation>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]), batchSize: 32)
        let requests = try rows(FetchDescriptor<RequestRecord>(sortBy: [SortDescriptor(\.startedAt)]), batchSize: 128)
        let memories = try context.fetch(FetchDescriptor<PersonalMemory>(sortBy: [SortDescriptor(\.createdAt)]))
        let bindings = sidecars.bindings
        let memoryIDs = Set(memories.map(\.id))
        let collections: [NamedMemoryCollection] = sidecars.includeMemoryCollections ? sidecars.memoryCollections.map { group in
            var snapshot = group
            snapshot.memoryIDs = group.memoryIDs.filter { memoryIDs.contains($0) }
            return snapshot
        } : []
        var budget = BackupContentBudget(remaining: BackupArchiveValidator.maximumFileBytes)

        var result = BackupArchive(
            formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: Date(),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            providers: providers.map { p in
                ProviderBackup(
                    id: p.id, name: p.name, protocolRaw: p.protocolRaw,
                    baseURL: BackupArchiveValidator.portableBaseURL(p.baseURL),
                    iconSymbol: p.iconSymbol, accentHex: p.accentHex, isEnabled: p.isEnabled,
                    sortOrder: p.sortOrder, models: p.models,
                    customHeaders: p.customHeaders.map(BackupArchiveValidator.portableHeader),
                    notes: p.notes,
                    updatedAt: p.updatedAt
                )
            },
            presets: presets.map { presetSnapshot($0, bindings: bindings) },
            conversations: try conversations.map {
                try Task.checkCancellation()
                var chat = snapshot($0, forExport: true)
                if chat.messages.isEmpty, chat.organizationEdits?.title == nil, sidecars.hasDraft(chat.id) {
                    chat.title = String(localized: "分享草稿")
                }
                try budget.count(chat)
                return chat
            },
            requests: requests.map(\.snapshot),
            memories: memories.map(\.snapshot),
            books: try context.fetch(FetchDescriptor<BookVolume>()).map {
                let book = try $0.snapshot(includeChapters: includeChapters, casStore: casStore)
                if includeChapters { try budget.count(book) } else {
                    for chapter in book.chapterManifest ?? [] { try budget.countBytes(chapter.byteSize) }
                }
                return book
            },
            personaProfiles: try context.fetch(FetchDescriptor<PersonaProfile>()).map { try $0.member().portableProfile },
            shelfPositions: try context.fetch(FetchDescriptor<ShelfReadingState>()).map(\.position),
            tombstones: sidecars.tombstones.isEmpty ? nil : sidecars.tombstones,
            englishCoach: sidecars.english,
            annotations: try context.fetch(FetchDescriptor<ReadingAnnotation>()).map(\.snapshot),
            memoryCollections: collections.isEmpty ? nil : collections,
            friendMemories: sidecars.friendMemories,
            blindCases: sidecars.blindCases,
            capabilityProbes: sidecars.capabilityProbes,
            mcpServers: sidecars.mcpServers
        )
        result.restorations = nonEmpty(result.restorationsWithContent(sidecars.restorations))
        return result
    }

    static func snapshot(_ c: Conversation, forExport: Bool = false, includeMessages: Bool = true) -> ConversationBackup {
        let messages = includeMessages ? c.sortedMessages : []
        let exportedError = String(localized: "请求失败，详细错误仅保留在原设备。")
        func diagnostic(_ message: ChatMessage) -> String? {
            forExport ? message.errorMessage.map { _ in exportedError } : message.errorMessage
        }
        var assistanceSettings = c.assistanceSettings
        if forExport {
            assistanceSettings.groupMembers = c.groupMembers
            assistanceSettings = assistanceSettings.forPersonaBackup
        }
        let messagesByGroupID: [UUID: [ChatMessage]] = forExport
            ? Dictionary(grouping: messages.filter { $0.comparisonGroupID != nil }, by: { $0.comparisonGroupID! })
            : [:]
        return ConversationBackup(
            id: c.id, title: c.title, isPinned: c.isPinned, assistantID: c.assistantID,
            assistantEmoji: c.assistantEmoji, systemPrompt: c.systemPrompt,
            temperature: c.temperature, useCustomTemperature: c.useCustomTemperature,
            topP: c.topP, maxOutputTokens: c.maxOutputTokens,
            contextMessageLimit: c.contextMessageLimit, enableThinking: c.enableThinking,
            thinkingBudgetTokens: c.thinkingBudgetTokens, isArenaMode: c.isArenaMode,
            primaryTarget: c.primaryTarget, arenaTargets: c.arenaTargets,
            assistanceSettings: assistanceSettings,
            activeLeafMessageID: c.activeLeafMessageID,
            folderTag: c.folderTag,
            createdAt: c.createdAt, updatedAt: c.updatedAt,
            messages: messages.map { m in
                var metadata = m.assistanceMetadataData != nil ? m.assistanceMetadata : nil
                if forExport, var value = metadata {
                    for index in value.toolCalls.indices where !value.toolCalls[index].succeeded {
                        value.toolCalls[index].resultSummary = exportedError
                    }
                    metadata = value
                }
                var digest = m.synthesisSourceDigest
                if forExport, let groupID = m.comparisonGroupID, digest != nil {
                    let groupMessages = messagesByGroupID[groupID]?.filter { $0.parentMessageID == m.parentMessageID } ?? []
                    if ArenaSynthesis.isCurrent(m, in: groupMessages) {
                        digest = ArenaSynthesis.digest(of: ArenaSynthesis.sources(in: groupMessages, groupID: groupID), errorDescription: diagnostic)
                    }
                }
                return MessageBackup(
                    id: m.id, role: m.roleRaw, content: m.content,
                    reasoningContent: m.reasoningContent, attachments: m.attachments,
                    providerID: m.providerID, providerName: m.providerName,
                    modelID: m.modelID, modelDisplayName: m.modelDisplayName,
                    accentHex: m.accentHex, comparisonGroupID: m.comparisonGroupID,
                    isSelectedInGroup: m.isSelectedInGroup, errorMessage: diagnostic(m),
                    finishReason: m.finishReason, promptTokens: m.promptTokens,
                    completionTokens: m.completionTokens, cachedTokens: m.cachedTokens,
                    latencyMs: m.latencyMs,
                    thinkingDurationMs: m.thinkingDurationMs,
                    synthesisSourceDigest: digest,
                    latestRequestID: m.latestRequest?.id,
                    assistanceMetadata: metadata,
                    parentMessageID: m.parentMessageID,
                    sortIndex: m.sortIndex,
                    createdAt: m.createdAt
                )
            },
            organizationEdits: c.backupState.organizationEdits,
            legacyImportID: c.backupState.legacyImportID,
            messageChanges: c.backupState.messageChanges
        )
    }

    static func encode(_ archive: BackupArchive, casStore: CASBlobStore = .shared) throws -> Data {
        var archive = archive
        archive.removePrivateSubscriptionURLs()
        var content = BackupInlineContentResolver(exportStore: casStore, remaining: BackupArchiveValidator.maximumFileBytes)
        try content.prepare(&archive)
        try BackupArchiveValidator.checkContentSize(archive, limit: BackupArchiveValidator.maximumFileBytes)
        let data = try BackupArchiveValidator.makeEncoder().encode(archive)
        try BackupArchiveValidator.validateFileSize(data.count)
        _ = try BackupArchiveValidator.makeDecoder().decode(BackupJSONImportShape.self, from: data)
        return data
    }

    private nonisolated static func exportTimestamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    static func writeToTemporaryFile(_ data: Data, now: Date = Date()) throws -> URL {
        try BackupArchiveValidator.validateFileSize(data.count)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Fugue_Backup_\(exportTimestamp(now)).json")
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    @MainActor
    static func exportPlainV2TemporaryFile(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        now: Date = Date()
    ) async throws -> URL {
        let fullPayload = try await makeV2Payload(context: context, knowledgeStore: knowledgeStore, includeSecrets: false)
        return try await writeStreamingV2TemporaryFile(payload: fullPayload, password: nil, filenamePrefix: "Fugue-Backup", now: now)
    }

    @MainActor
    static func exportEncryptedTemporaryFile(
        context: ModelContext,
        password: String,
        knowledgeStore: PresetKnowledgeStore = .shared,
        includeDrafts: Bool = false
    ) async throws -> URL {
        guard EncryptedBackupEnvelopeCrypto.isValidExportPassword(password) else {
            throw EncryptedBackupError.emptyPassword
        }
        let snapshot = try await makeV2Snapshot(
            context: context,
            knowledgeStore: knowledgeStore,
            includeSecrets: true,
            draftStore: includeDrafts ? .shared : nil
        )
        if let generation = snapshot.mcpGeneration, MCPServerStore.shared.authorizationGeneration != generation {
            throw AppCompliance.RequestChanged()
        }
        let url = try await writeStreamingV2TemporaryFile(payload: snapshot.payload, password: password, filenamePrefix: "Fugue-Encrypted")
        if let generation = snapshot.mcpGeneration, MCPServerStore.shared.authorizationGeneration != generation {
            try? FileManager.default.removeItem(at: url)
            throw AppCompliance.RequestChanged()
        }
        return url
    }

    @MainActor
    private static func writeStreamingV2TemporaryFile(
        payload: EncryptedBackupFullPayload,
        password: String?,
        filenamePrefix: String,
        now: Date = Date()
    ) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(filenamePrefix)-\(exportTimestamp(now))-\(UUID().uuidString).\(FugueV2Constants.backupFileExtension)")
        let writer = Task.detached(priority: .userInitiated) {
            try FugueV2Packager.writeStreamingArchiveFile(
                fullPayload: payload,
                password: password,
                to: url,
                casStore: .shared
            )
        }
        try await withTaskCancellationHandler { try await writer.value } onCancel: { writer.cancel() }
        return url
    }
}
