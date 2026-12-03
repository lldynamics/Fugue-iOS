import Foundation
import FugueCore
import FugueLLM
import FuguePersistence
import SwiftData
import os


// MARK: - Service

enum BackupService {
    static let maximumFileBytes = 256 * 1024 * 1024
    static let maximumImportedMessagesPerConversation = 50_000
    static let maximumRevisionsPerMessage = 256
    static let maximumArchiveRevisions = 50_000
    static let maximumJSONImportRecords = 300_000

    static func validateRestoredAttachments(archive: BackupArchive, drafts: [UUID: ChatDraft]?, store: CASBlobStore) throws {
        func validate(_ items: [MessageAttachment]) throws {
            guard MessageAttachment.encodedPayloadSize(items, in: store) != nil else { throw AttachmentError.limit }
        }
        for conversation in archive.conversations {
            for message in conversation.messages {
                try validate(message.attachments)
                for revision in message.assistanceMetadata?.revisions ?? [] { try validate(revision.attachments) }
                for decision in message.assistanceMetadata?.arenaDecisions ?? [] {
                    for answer in decision.answers { try validate(answer.attachments) }
                }
            }
        }
        for draft in drafts?.values ?? [:].values { try validate(draft.attachments) }
        for item in archive.blindCases ?? [] { try validate(item.attachments) }
    }

    static func countRevisions(in message: MessageBackup, remaining: inout Int) throws {
        let count = message.assistanceMetadata?.revisions.count ?? 0
        guard count <= maximumRevisionsPerMessage, count <= remaining else { throw BackupError.fileTooLarge }
        remaining -= count
    }

    static func portableHeader(_ header: CustomHeader) -> CustomHeader {
        var copy = header
        if copy.isSecret || CustomHeader.looksSensitive(copy.key) {
            copy.isSecret = true
            copy.value = ""
        }
        return copy
    }

    static func validateFileSize(_ bytes: Int) throws {
        guard bytes <= maximumFileBytes else { throw BackupError.fileTooLarge }
    }

    // These strings are present verbatim or escaped in JSON. Their UTF-8 lengths give a lower
    // bound before encoding the entire archive. The final size check includes all other fields.
    struct ContentBudget {
        var remaining: Int
        var remainingRevisions = BackupService.maximumArchiveRevisions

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
                try BackupService.countRevisions(in: message, remaining: &remainingRevisions)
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
        for item in archive.blindCases ?? [] {
            try budget.count(item.prompt)
            try budget.count(item.rubric)
            for attachment in item.attachments { try budget.countAttachment(attachment) }
            for round in item.rounds {
                try budget.count(round.vote)
                for answer in round.answers {
                    try budget.count(answer.model)
                    try budget.count(answer.text)
                }
            }
        }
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

    private struct SidecarSnapshot {
        let bindings: [String: [UUID]]
        let includeMemoryCollections: Bool
        let tombstones: [SyncTombstone]
        let english: EnglishCoachStore.PersistedState?
        let friendMemories: FriendMemoryStore.PersistedState?
        let blindCases: [BlindCase]?
        let capabilityProbes: [CapabilityProbe.Snapshot]?
        let mcpServers: [MCPServerConfig]?
        let hasDraft: @Sendable (UUID) -> Bool
    }

    @MainActor
    private static func captureSidecars(context: ModelContext, knowledgeStore: PresetKnowledgeStore,
                                        tombstoneStore: SyncTombstoneStore?, friendMemoryStore: FriendMemoryStore?) throws -> SidecarSnapshot {
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        try LedgerPriceRecovery.prepareForRead(in: context.container)
        if let tombstoneStore {
            try PendingSyncDeletions.flush(in: context.container, to: tombstoneStore, knowledgeStore: knowledgeStore)
        }
        let isPersistent = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        let hasDraft: @Sendable (UUID) -> Bool
        if isPersistent { hasDraft = ChatDraftStore.shared.backupDraftPresence() } else { hasDraft = { _ in false } }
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
        return SidecarSnapshot(bindings: try knowledgeStore.readableBindings(),
                               includeMemoryCollections: tombstoneStore == nil,
                               tombstones: try tombstoneStore?.allTombstones() ?? [],
                               english: isPersistent ? try EnglishCoachStore.shared.snapshotForBackup() : nil,
                               friendMemories: try (friendMemoryStore ?? (isPersistent ? .shared : nil))?.exportState(),
                               blindCases: blindCases,
                               capabilityProbes: probes,
                               mcpServers: mcpServers,
                               hasDraft: hasDraft)
    }

    @MainActor
    static func makeArchive(
        context: ModelContext, knowledgeStore: PresetKnowledgeStore = .shared,
        tombstoneStore: SyncTombstoneStore? = nil, friendMemoryStore: FriendMemoryStore? = nil
    ) throws -> BackupArchive {
        let sidecars = try captureSidecars(context: context, knowledgeStore: knowledgeStore, tombstoneStore: tombstoneStore,
                                           friendMemoryStore: friendMemoryStore)
        return try archive(context: context, sidecars: sidecars, includeChapters: true, casStore: .shared)
    }

    @MainActor
    static func makeV2Payload(context: ModelContext, knowledgeStore: PresetKnowledgeStore = .shared,
                              tombstoneStore: SyncTombstoneStore? = nil, includeSecrets: Bool,
                              draftStore: ChatDraftStore? = nil, casStore: CASBlobStore = .shared) async throws -> EncryptedBackupService.FullPayload {
        try await stableSnapshot(in: context) { container in
            let sidecars = try captureSidecars(context: context, knowledgeStore: knowledgeStore, tombstoneStore: tombstoneStore,
                                               friendMemoryStore: nil)
            let worker = Task.detached(priority: .utility) {
                let reader = ModelContext(container)
                reader.autosaveEnabled = false
                var snapshot = try archive(context: reader, sidecars: sidecars, includeChapters: false, casStore: casStore)
                if includeSecrets { return try EncryptedBackupService.payloadWithSecrets(archive: snapshot, context: reader) }
                snapshot.removePrivateSubscriptionURLs()
                return EncryptedBackupService.FullPayload(archive: snapshot, providerSecrets: [], tavilyAPIKey: "")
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

    private static func archive(context: ModelContext, sidecars: SidecarSnapshot, includeChapters: Bool, casStore: CASBlobStore) throws -> BackupArchive {
        let providers = try context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))
        let presets = try context.fetch(FetchDescriptor<AssistantPreset>(sortBy: [SortDescriptor(\.sortOrder)]))
        func rows<T: PersistentModel>(_ descriptor: FetchDescriptor<T>, batchSize: Int) throws -> AnySequence<T> {
            // Legacy synchronous callers can supply a context with unsaved edits.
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
                    customHeaders: p.customHeaders.map(portableHeader),
                    notes: p.notes,
                    updatedAt: p.updatedAt
                )
            },
            presets: presets.map { presetSnapshot($0, bindings: bindings) },
            conversations: try conversations.map {
                try Task.checkCancellation()
                var chat = snapshot($0, forExport: true)
                // Pre-fix share drafts copied the source title to the otherwise empty conversation.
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
        var archive = archive
        archive.removePrivateSubscriptionURLs()
        var content = InlineContent(exportStore: .shared, remaining: maximumFileBytes)
        try content.prepare(&archive)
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
}

extension BackupService {
    /// Legacy JSON files carry their own bytes. Only a local export may resolve a CAS reference.
    struct InlineContent {
        let exportStore: CASBlobStore?
        var remaining: Int

        private mutating func bytes(_ digest: String, inline: Data?, base64: Bool) throws -> Data {
            let data: Data
            if let inline {
                data = inline
            } else if let exportStore {
                let file = try exportStore.fileURL(forDigest: digest)
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                let limit = base64 ? remaining / 4 * 3 : remaining
                guard try handle.seekToEnd() <= UInt64(limit) else { throw BackupError.fileTooLarge }
                try handle.seek(toOffset: 0)
                data = try handle.read(upToCount: limit + 1) ?? Data()
            } else {
                throw BackupError.unrecognizedFormat
            }
            let size = base64 ? ((data.count + 2) / 3) * 4 : data.count
            guard size <= remaining else { throw BackupError.fileTooLarge }
            remaining -= size
            guard CASBlobStore.sha256Hex(of: data) == digest.lowercased() else { throw BackupError.unrecognizedFormat }
            return data
        }

        mutating func attachment(_ item: MessageAttachment) throws -> MessageAttachment {
            var copy = item
            if let digest = copy.blobDigest {
                let inline = copy.dataBase64.flatMap { Data(base64Encoded: $0) }
                copy.dataBase64 = try bytes(digest, inline: inline, base64: true).base64EncodedString()
                copy.blobDigest = nil
            }
            copy.thumbnailDigest = nil
            if let digest = copy.extractedTextDigest {
                let raw = try bytes(digest, inline: copy.extractedText.map { Data($0.utf8) }, base64: false)
                guard let text = String(data: raw, encoding: .utf8) else { throw BackupError.unrecognizedFormat }
                copy.extractedText = text
                copy.extractedTextDigest = nil
            }
            if var versions = copy.editedVersions {
                for i in versions.indices {
                    if let digest = versions[i].blobDigest {
                        versions[i].png = try bytes(digest, inline: versions[i].png.isEmpty ? nil : versions[i].png, base64: true)
                        versions[i].blobDigest = nil
                    }
                }
                copy.editedVersions = versions
            }
            return copy
        }

        mutating func prepare(_ archive: inout BackupArchive) throws {
            for ci in archive.conversations.indices {
                for mi in archive.conversations[ci].messages.indices {
                    var msg = archive.conversations[ci].messages[mi]
                    msg.attachments = try msg.attachments.map { try attachment($0) }
                    if var meta = msg.assistanceMetadata {
                        for ri in meta.revisions.indices {
                            meta.revisions[ri].attachments = try meta.revisions[ri].attachments.map { try attachment($0) }
                        }
                        if var decisions = meta.arenaDecisions {
                            for di in decisions.indices {
                                for ai in decisions[di].answers.indices {
                                    decisions[di].answers[ai].attachments = try decisions[di].answers[ai].attachments.map { try attachment($0) }
                                }
                            }
                            meta.arenaDecisions = decisions
                        }
                        msg.assistanceMetadata = meta
                    }
                    archive.conversations[ci].messages[mi] = msg
                }
            }
            if var books = archive.books {
                for i in books.indices {
                    if let digest = books[i].originalPDFDigest {
                        books[i].originalPDFData = try bytes(digest, inline: books[i].originalPDFData, base64: true)
                        books[i].originalPDFDigest = nil
                    }
                    guard let manifest = books[i].chapterManifest, !manifest.isEmpty else { continue }
                    guard manifest.count <= BookManuscript.maximumChapters else { throw BackupError.fileTooLarge }
                    if books[i].chapters.isEmpty {
                        guard exportStore != nil else { throw BackupError.unrecognizedFormat }
                        var chapterBudget = BookManuscript.maximumTextBytes
                        for meta in manifest {
                            let raw = try bytes(meta.blobDigest, inline: nil, base64: false)
                            guard raw.count <= chapterBudget, let text = String(data: raw, encoding: .utf8) else { throw BackupError.fileTooLarge }
                            chapterBudget -= raw.count
                            books[i].chapters.append(BookChapter(title: meta.title, text: text))
                        }
                    }
                    books[i].chapterManifest = nil
                }
                archive.books = books
            }
            if var blindCases = archive.blindCases {
                for i in blindCases.indices {
                    blindCases[i].attachments = try blindCases[i].attachments.map { try attachment($0) }
                }
                archive.blindCases = blindCases
            }
        }

        mutating func prepare(_ payload: inout EncryptedBackupService.FullPayload) throws {
            try prepare(&payload.archive)
            if var drafts = payload.drafts {
                for id in drafts.keys {
                    guard var draft = drafts[id] else { continue }
                    draft.attachments = try draft.attachments.map { try attachment($0) }
                    drafts[id] = draft
                }
                payload.drafts = drafts
            }
        }
    }
}
