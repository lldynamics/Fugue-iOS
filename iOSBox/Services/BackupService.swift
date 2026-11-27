import Foundation
import SwiftData


// MARK: - Service

enum BackupService {
    static let maximumFileBytes = 256 * 1024 * 1024
    static let maximumImportedMessagesPerConversation = 50_000

    static func validateFileSize(_ bytes: Int) throws {
        guard bytes <= maximumFileBytes else { throw BackupError.fileTooLarge }
    }

    // These strings are present verbatim or escaped in JSON. Their UTF-8 lengths give a lower
    // bound before encoding the entire archive. The final size check includes all other fields.
    struct ContentBudget {
        var remaining: Int

        mutating func count(_ value: String?) throws {
            let size = value?.utf8.count ?? 0
            guard size <= remaining else { throw BackupError.fileTooLarge }
            remaining -= size
        }

        mutating func countBytes(_ byteCount: Int) throws {
            guard byteCount <= remaining else { throw BackupError.fileTooLarge }
            remaining -= byteCount
        }

        mutating func countAttachment(_ attachment: MessageAttachment) throws {
            try count(attachment.dataBase64)
            try count(attachment.extractedText)
            for version in attachment.editedVersions ?? [] {
                try count(version.instruction)
                let base64Estimate = (version.png.count / 3 + 1) * 4
                try countBytes(base64Estimate)
            }
        }

        mutating func count(_ chat: ConversationBackup) throws {
            for message in chat.messages {
                try count(message.content)
                try count(message.reasoningContent)
                for decision in message.assistanceMetadata?.arenaDecisions ?? [] {
                    try count(decision.question)
                    try count(decision.reason)
                    for tag in decision.tags { try count(tag) }
                    for answer in decision.answers {
                        try count(answer.content)
                        for attachment in answer.attachments {
                            try countAttachment(attachment)
                        }
                    }
                }
                for revision in message.assistanceMetadata?.revisions ?? [] {
                    try count(revision.content)
                    try count(revision.reasoningContent)
                    for attachment in revision.attachments {
                        try countAttachment(attachment)
                    }
                }
                for attachment in message.attachments {
                    try countAttachment(attachment)
                }
            }
        }

        mutating func count(_ book: BookVolume.Snapshot) throws {
            for chapter in book.resolvedChapters() { try count(chapter.text) }
        }
    }

    static func checkContentSize(_ archive: BackupArchive, limit: Int) throws {
        var budget = ContentBudget(remaining: limit)
        for chat in archive.conversations { try budget.count(chat) }
        for book in archive.books ?? [] { try budget.count(book) }
    }

    enum DecodedBackup {
        case full(BackupArchive)
        case legacy([LegacyExportConversation])
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: Export

    /// Only conventional API paths can be carried verbatim. A custom relay can put a
    /// credential anywhere in its path, even without a recognizable key prefix.
    static func portableBaseURL(_ raw: String) -> String {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URLComponents(string: address),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil,
              url.fragment == nil || url.fragment == "" else { return "" }
        let paths: Set<String> = ["", "v1", "v2", "v3", "v4", "v1beta", "api/v1",
                                  "openai/v1", "anthropic/v1", "chat/completions", "v1/chat/completions",
                                  "messages", "v1/messages"]
        let path = url.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return paths.contains(path) ? address : ""
    }

    @MainActor
    static func presetSnapshot(_ p: AssistantPreset, bindings: [String: [UUID]]) -> PresetBackup {
        let volumes = bindings[p.id.uuidString] ?? []
        return PresetBackup(
            id: p.id, name: p.name, iconEmoji: p.iconEmoji, subtitle: p.subtitle,
            systemPrompt: p.systemPrompt, temperature: p.temperature,
            useCustomTemperature: p.useCustomTemperature, topP: p.topP,
            maxOutputTokens: p.maxOutputTokens, contextMessageLimit: p.contextMessageLimit,
            enableThinking: p.enableThinking, thinkingBudgetTokens: p.thinkingBudgetTokens,
            isBuiltIn: p.isBuiltIn, sortOrder: p.sortOrder, knowledgeVolumeIDs: volumes.isEmpty ? nil : volumes,
            memoryIDs: bindings[PresetKnowledgeStore.memoryKey(p.id)]?.sorted { $0.uuidString < $1.uuidString }
        )
    }

    @MainActor
    static func makeArchive(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstoneStore: SyncTombstoneStore? = nil,
        friendMemoryStore: FriendMemoryStore? = nil
    ) throws -> BackupArchive {
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        let providers = try context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))
        let presets = try context.fetch(FetchDescriptor<AssistantPreset>(sortBy: [SortDescriptor(\.sortOrder)]))
        let conversations = try context.fetch(
            FetchDescriptor<Conversation>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        )
        let requests = try context.fetch(FetchDescriptor<RequestRecord>(sortBy: [SortDescriptor(\.startedAt)]))
        let memories = try context.fetch(FetchDescriptor<PersonalMemory>(sortBy: [SortDescriptor(\.createdAt)]))
        let bindings = try knowledgeStore.readableBindings()
        let memoryIDs = Set(memories.map(\.id))
        let collections: [NamedMemoryCollection] = tombstoneStore == nil ? NamedMemoryCollection.read(bindings).map { group in
            var snapshot = group
            snapshot.memoryIDs = group.memoryIDs.filter { memoryIDs.contains($0) }
            return snapshot
        } : []
        let tombstones = tombstoneStore?.allTombstones() ?? []
        let isPersistent = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        let englishSnapshot = isPersistent ? EnglishCoachStore.shared.snapshotForBackup() : nil
        let effectiveFriendStore = friendMemoryStore ?? (isPersistent ? FriendMemoryStore.shared : nil)
        let friendMemoriesSnapshot = effectiveFriendStore?.exportState()
        var budget = ContentBudget(remaining: maximumFileBytes)

        return BackupArchive(
            formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: Date(),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            providers: providers.map { p in
                ProviderBackup(
                    id: p.id, name: p.name, protocolRaw: p.protocolRaw, baseURL: portableBaseURL(p.baseURL),
                    iconSymbol: p.iconSymbol, accentHex: p.accentHex, isEnabled: p.isEnabled,
                    sortOrder: p.sortOrder, models: p.models,
                    customHeaders: p.customHeaders.map { header in
                        var copy = header
                        if copy.isSecret || CustomHeader.looksSensitive(copy.key) {
                            copy.isSecret = true
                            copy.value = ""
                        }
                        return copy
                    },
                    notes: p.notes,
                    updatedAt: p.updatedAt
                )
            },
            presets: presets.map { presetSnapshot($0, bindings: bindings) },
            conversations: try conversations.map {
                let chat = snapshot($0, forExport: true)
                try budget.count(chat)
                return chat
            },
            requests: requests.map(\.snapshot),
            memories: memories.map(\.snapshot),
            books: try context.fetch(FetchDescriptor<BookVolume>()).map {
                let book = try $0.snapshot()
                try budget.count(book)
                return book
            },
            personaProfiles: try context.fetch(FetchDescriptor<PersonaProfile>()).map { try $0.member().portableProfile },
            shelfPositions: try context.fetch(FetchDescriptor<ShelfReadingState>()).map(\.position),
            tombstones: tombstones.isEmpty ? nil : tombstones,
            englishCoach: englishSnapshot,
            annotations: try context.fetch(FetchDescriptor<ReadingAnnotation>()).map(\.snapshot),
            memoryCollections: collections.isEmpty ? nil : collections,
            friendMemories: friendMemoriesSnapshot
        )
    }

    @MainActor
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
            organizationEdits: c.backupState.organizationEdits, legacyImportID: c.backupState.legacyImportID,
            messageChanges: c.backupState.messageChanges
        )
    }

    /// The caller waits for streaming to stop before taking this one-conversation undo snapshot.
    @MainActor
    static func clearMessages(in conversation: Conversation, context: ModelContext) throws -> ConversationBackup {
        try context.save()
        let saved = snapshot(conversation)
        do {
            MessagePresenceChange.recordDeletion(saved.messages.map(\.id), in: conversation)
            for message in conversation.messages { context.delete(message) }
            conversation.messages.removeAll()
            conversation.activeLeafMessageID = nil
            conversation.recomputeSummary()
            try context.save()
            SearchIndexer.shared.markConversationDirty(conversation.id, in: context.container)
            WebDAVAutoSyncCoordinator.shared.markWorkspaceChanged(in: context)
            if !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
                RollingContextSummaryStore.shared.remove(for: conversation.id)
            }
            return saved
        } catch {
            context.rollback()
            throw error
        }
    }

    @MainActor
    static func undoClear(_ saved: ConversationBackup, in context: ModelContext) throws {
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: Date(),
                                    appVersion: "", providers: [], presets: [], conversations: [saved])
        try apply(.full(archive), to: context)
        WebDAVAutoSyncCoordinator.shared.markWorkspaceChanged(in: context)
    }

    static func encode(_ archive: BackupArchive) throws -> Data {
        try checkContentSize(archive, limit: maximumFileBytes)
        let data = try makeEncoder().encode(archive)
        try validateFileSize(data.count)
        return data
    }

    static func writeToTemporaryFile(_ data: Data, now: Date = Date()) throws -> URL {
        try validateFileSize(data.count)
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
        let archive = try makeArchive(context: context, knowledgeStore: knowledgeStore)
        let fullPayload = EncryptedBackupService.FullPayload(
            archive: archive,
            providerSecrets: [],
            tavilyAPIKey: "",
            drafts: nil
        )
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Fugue-Backup-\(formatter.string(from: now)).\(FugueV2Constants.backupFileExtension)")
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
}
