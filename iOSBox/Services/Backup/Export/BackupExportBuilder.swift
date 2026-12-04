import Foundation
import FugueCore
import FugueLLM
import FuguePersistence
import os
import SwiftData

/// Snapshot and export pipeline building consistent `BackupArchive` and `EncryptedBackupFullPayload`
/// snapshots across SwiftData and sidecar stores without mixing saves.
enum BackupExportBuilder {
    struct SidecarSnapshot {
        let bindings: [String: [UUID]]
        let includeMemoryCollections: Bool
        let tombstones: [SyncTombstone]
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
        let blindCases: [BlindCase]? = isPersistent ? {
            let items = (try? BlindLibrary.read()) ?? []
            return items.isEmpty ? nil : items
        }() : nil
        let probes: [CapabilityProbe.Snapshot]? = isPersistent ? {
            let items = CapabilityProbe.exportAll()
            return items.isEmpty ? nil : items
        }() : nil
        let mcpServers: [MCPServerConfig]? = isPersistent ? {
            let items = MCPServerStore.shared.exportSanitizedServers()
            return items.isEmpty ? nil : items
        }() : nil
        return SidecarSnapshot(
            bindings: try knowledgeStore.readableBindings(),
            includeMemoryCollections: tombstoneStore == nil,
            tombstones: try tombstoneStore?.allTombstones() ?? [],
            english: isPersistent ? try CoachRuntime.shared.snapshotForBackup() : nil,
            friendMemories: try (friendMemoryStore ?? (isPersistent ? .shared : nil))?.exportState(),
            blindCases: blindCases,
            capabilityProbes: probes,
            mcpServers: mcpServers,
            hasDraft: hasDraft
        )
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

    static func payloadWithSecrets(archive: BackupArchive, context: ModelContext) throws -> EncryptedBackupFullPayload {
        let providers = try context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))

        let bundles: [BackupProviderSecretBundle] = providers.map { p in
            var headerSecrets: [String: String] = [:]
            for header in p.customHeaders {
                if header.isSecret {
                    let secret = KeychainService.shared.loadSecret(
                        account: KeychainService.headerAccount(providerID: p.credentialID, headerID: header.id)
                    )
                    if !secret.isEmpty {
                        headerSecrets[header.id.uuidString] = secret
                    }
                } else if CustomHeader.looksSensitive(header.key) && !header.value.isEmpty {
                    headerSecrets[header.id.uuidString] = header.value
                }
            }
            let extras = p.extraAPIKeys
            let customTimeout = p.idleTimeoutSeconds
            return BackupProviderSecretBundle(
                providerID: p.id,
                rawBaseURL: p.baseURL,
                isEnabled: p.isEnabled,
                apiKey: p.apiKey,
                extraAPIKeys: extras.isEmpty ? nil : extras,
                idleTimeoutSeconds: customTimeout > 0 ? customTimeout : nil,
                secretHeaders: headerSecrets
            )
        }

        let tavilyKey = KeychainService.shared.loadSecret(account: TavilySearchClient.keychainAccount)
        let extraSearch = WebSearchClient.exportExtraSearchSecrets()
        let searxngURL = WebSearchClient.searxngBaseURL()
        let isPersistent = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        let mcpTokens = isPersistent ? MCPServerStore.exportBearerTokens(for: archive.mcpServers ?? []) : [:]
        let s3Config: S3SyncConfig? = isPersistent && S3SyncCredentialsStore.isConfigured()
            ? S3SyncCredentialsStore.loadConfig()
            : nil
        let s3Secrets: [String: String]? = isPersistent ? S3SyncCredentialsStore.exportCredentialsForBackup() : nil
        return EncryptedBackupFullPayload(
            archive: archive,
            providerSecrets: bundles,
            tavilyAPIKey: tavilyKey,
            extraSearchSecrets: extraSearch.isEmpty ? nil : extraSearch,
            searxngBaseURL: searxngURL.isEmpty ? nil : searxngURL,
            mcpBearerTokens: mcpTokens.isEmpty ? nil : mcpTokens,
            s3SyncConfig: s3Config,
            s3SyncSecrets: s3Secrets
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
        try await stableSnapshot(in: context) { container in
            let sidecars = try captureSidecars(
                context: context,
                knowledgeStore: knowledgeStore,
                tombstoneStore: tombstoneStore,
                friendMemoryStore: nil
            )
            let worker = Task.detached(priority: .utility) {
                let reader = ModelContext(container)
                reader.autosaveEnabled = false
                var snapshot = try archive(context: reader, sidecars: sidecars, includeChapters: false, casStore: casStore)
                if includeSecrets { return try payloadWithSecrets(archive: snapshot, context: reader) }
                snapshot.removePrivateSubscriptionURLs()
                return EncryptedBackupFullPayload(archive: snapshot, providerSecrets: [], tavilyAPIKey: "")
            }
            var payload = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            if includeSecrets { payload.drafts = try await draftStore?.archiveSnapshots(for: payload.archive.conversations.map(\.id)) }
            try Task.checkCancellation()
            return payload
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
        let collections: [NamedMemoryCollection] = sidecars.includeMemoryCollections ? NamedMemoryCollection.read(bindings).map { group in
            var snapshot = group
            snapshot.memoryIDs = group.memoryIDs.filter { memoryIDs.contains($0) }
            return snapshot
        } : []
        var budget = BackupContentBudget(remaining: BackupArchiveValidator.maximumFileBytes)

        return BackupArchive(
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
                if forExport, let groupID = m.comparisonGroupID, digest != nil, ArenaSynthesis.isCurrent(m, in: messages) {
                    digest = ArenaSynthesis.digest(of: ArenaSynthesis.sources(in: messages, groupID: groupID), errorDescription: diagnostic)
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
        return data
    }

    static func writeToTemporaryFile(_ data: Data, now: Date = Date()) throws -> URL {
        try BackupArchiveValidator.validateFileSize(data.count)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Fugue_Backup_\(formatter.string(from: now)).json")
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
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Fugue-Backup-\(formatter.string(from: now))-\(UUID().uuidString).\(FugueV2Constants.backupFileExtension)")
        try await Task.detached(priority: .userInitiated) {
            try FugueV2Packager.writeStreamingArchiveFile(
                fullPayload: fullPayload,
                password: nil,
                to: url,
                casStore: .shared
            )
        }.value
        return url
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
        let payload = try await makeV2Payload(
            context: context,
            knowledgeStore: knowledgeStore,
            includeSecrets: true,
            draftStore: includeDrafts ? .shared : nil
        )
        return try await Task.detached(priority: .userInitiated) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let name = "Fugue-Encrypted-\(formatter.string(from: Date()))-\(UUID().uuidString).\(FugueV2Constants.backupFileExtension)"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try FugueV2Packager.writeStreamingArchiveFile(
                fullPayload: payload,
                password: password,
                to: url,
                casStore: .shared
            )
            return url
        }.value
    }
}
