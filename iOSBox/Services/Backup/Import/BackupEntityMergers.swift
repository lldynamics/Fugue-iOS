import Foundation
import FugueCore
import SwiftData

/// Pure and entity-scoped merge helpers for providers, presets, conversation organization clocks,
/// reply revisions, restored metadata sanitization, and legacy conversation array imports.
enum BackupEntityMergers {
    private static func assign<Root, Value: Equatable>(_ target: Root, _ keyPath: ReferenceWritableKeyPath<Root, Value>,
                                                     _ value: Value, changed: inout Bool) {
        guard target[keyPath: keyPath] != value else { return }
        target[keyPath: keyPath] = value
        changed = true
    }

    static func mergeExistingProvider(
        _ incoming: ProviderBackup,
        into local: ProviderConfig,
        enforcingTombstones: Bool
    ) -> Bool {
        var changed = false
        let deduplicatedIncoming = ProviderConfig.deduplicated(incoming.models)
        // Never overwrite baseURL, protocolRaw, or customHeaders on an existing local provider so
        // local Keychain credentials stay bound to their approved destination.
        if enforcingTombstones, let incomingUpdated = incoming.updatedAt, incomingUpdated > local.updatedAt {
            assign(local, \.name, incoming.name, changed: &changed)
            assign(local, \.iconSymbol, incoming.iconSymbol, changed: &changed)
            assign(local, \.accentHex, incoming.accentHex, changed: &changed)
            assign(local, \.sortOrder, incoming.sortOrder, changed: &changed)
            assign(local, \.notes, incoming.notes, changed: &changed)
            assign(local, \.models, deduplicatedIncoming, changed: &changed)
            if !incoming.isEnabled && local.isEnabled {
                local.setEnabled(false)
                changed = true
            }
            local.updatedAt = incomingUpdated
            return changed
        }

        // Backfill missing pricing on matching models (and missing model entries during sync) non-destructively.
        let incomingByID = Dictionary(deduplicatedIncoming.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var updatedModels = local.models
        var modelsMutated = false
        for idx in updatedModels.indices {
            guard let remoteSpec = incomingByID[updatedModels[idx].id],
                  updatedModels[idx].priceCurrency == nil || updatedModels[idx].priceCurrency == remoteSpec.priceCurrency else { continue }
            func backfill<T>(_ keyPath: WritableKeyPath<ModelSpec, T?>, setCurrency: Bool = true) {
                guard updatedModels[idx][keyPath: keyPath] == nil, let value = remoteSpec[keyPath: keyPath] else { return }
                updatedModels[idx][keyPath: keyPath] = value
                if setCurrency { updatedModels[idx].priceCurrency = remoteSpec.priceCurrency }
                modelsMutated = true
            }
            backfill(\.audioRates)
            backfill(\.inputPricePerMillion)
            backfill(\.outputPricePerMillion)
            backfill(\.cacheReadPricePerMillion)
            backfill(\.cacheWritePricePerMillion)
            backfill(\.longContextInputPricePerMillion)
            backfill(\.longContextOutputPricePerMillion)
            backfill(\.longContextCachedInputPricePerMillion)
            backfill(\.priceSource, setCurrency: false)
        }
        if enforcingTombstones {
            let knownIDs = Set(updatedModels.map(\.id))
            for spec in deduplicatedIncoming where !knownIDs.contains(spec.id) {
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
        assign(local, \.name, incoming.name, changed: &changed)
        assign(local, \.iconEmoji, incoming.iconEmoji, changed: &changed)
        assign(local, \.subtitle, incoming.subtitle, changed: &changed)
        assign(local, \.systemPrompt, incoming.systemPrompt, changed: &changed)
        assign(local, \.temperature, incoming.temperature, changed: &changed)
        assign(local, \.useCustomTemperature, incoming.useCustomTemperature, changed: &changed)
        assign(local, \.topP, incoming.topP, changed: &changed)
        assign(local, \.maxOutputTokens, incoming.maxOutputTokens, changed: &changed)
        assign(local, \.contextMessageLimit, incoming.contextMessageLimit, changed: &changed)
        assign(local, \.enableThinking, incoming.enableThinking, changed: &changed)
        assign(local, \.thinkingBudgetTokens, incoming.thinkingBudgetTokens, changed: &changed)
        assign(local, \.sortOrder, incoming.sortOrder, changed: &changed)
        return changed
    }

    static func mergeOrganization(_ incoming: ConversationBackup, into local: Conversation) -> Bool {
        let remote = incoming.organizationEdits ?? .init()
        var edits = local.backupState.organizationEdits ?? .init()
        let base = local.backupState.lastImportedOrganization
        let newer = incoming.updatedAt > local.updatedAt
        var changed = false
        // Equal edit times must pick the same value regardless of which device imports first.
        func mergeField<V: Equatable>(_ field: ReferenceWritableKeyPath<Conversation, V>, _ value: V,
                                      _ key: WritableKeyPath<ConversationOrganizationEdits, TimeInterval?>,
                                      unchanged: @autoclosure () -> Bool, winsTie: @autoclosure () -> Bool) {
            let remoteTime = remote[keyPath: key], localTime = edits[keyPath: key]
            if let remoteTime {
                if let localTime {
                    guard remoteTime > localTime || (remoteTime == localTime && winsTie()) else { return }
                } else if base != nil && !unchanged() { return }
            } else if localTime != nil || !newer || !unchanged() { return }
            guard local[keyPath: field] != value || localTime != remoteTime else { return }
            local[keyPath: field] = value
            edits[keyPath: key] = remoteTime
            changed = true
        }
        mergeField(\.title, incoming.title, \.title,
                   unchanged: base.map { $0.title == local.title } ?? (local.messages.isEmpty || Conversation.isDefaultTitle(local.title)),
                   winsTie: incoming.title > local.title)
        mergeField(\.isPinned, incoming.isPinned, \.pin, unchanged: base.map { $0.isPinned == local.isPinned } ?? local.messages.isEmpty,
                   winsTie: incoming.isPinned)
        mergeField(\.folderTag, incoming.folderTag, \.tag, unchanged: base.map { $0.folderTag == local.folderTag } ?? local.messages.isEmpty,
                   winsTie: incoming.folderTag == nil || (local.folderTag != nil && (incoming.folderTag ?? "") > (local.folderTag ?? "")))
        if edits != .init(), edits != local.backupState.organizationEdits { local.backupState.organizationEdits = edits }
        if newer { local.backupState.lastImportedOrganization = incoming.organization }
        return changed
    }

    static func sanitizedRestoredMetadata(_ source: AssistanceMetadata) -> AssistanceMetadata {
        var metadata = source
        // Keep the original query with completed evidence, never revive a pending request.
        if metadata.search == nil { metadata.requestedSearchQuery = nil }
        var reactingMembers = Set<UUID>()
        metadata.groupReactions = source.groupReactions.prefix(2).filter { reactingMembers.insert($0.memberID).inserted }
        metadata.knowledgeEvidence = sanitized(source.knowledgeEvidence)
        metadata.bookReply = sanitized(source.bookReply)
        metadata.toolCalls = source.toolCalls.map { $0.sanitizedForPersistence(coerceActiveToCancelled: true) }
        metadata.revisions = source.revisions.map { item in
            var revision = item
            if revision.search == nil { revision.requestedSearchQuery = nil }
            revision.knowledgeEvidence = sanitized(item.knowledgeEvidence)
            revision.bookReply = sanitized(item.bookReply)
            revision.toolCalls = item.toolCalls?.map { $0.sanitizedForPersistence(coerceActiveToCancelled: true) }
            revision.attachments = item.attachments.map(\.withBoundedImagePayload)
            revision.promptTokens = LLMUsage.valid(item.promptTokens)
            revision.completionTokens = LLMUsage.valid(item.completionTokens)
            revision.cachedTokens = LLMUsage.valid(item.cachedTokens)
            revision.latencyMs = LLMUsage.valid(item.latencyMs)
            revision.thinkingDurationMs = LLMUsage.valid(item.thinkingDurationMs)
            return revision
        }
        if let index = source.activeRevisionIndex, !source.revisions.indices.contains(index) {
            metadata.activeRevisionIndex = nil
        }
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
    static func mergeReplies(
        _ incoming: MessageBackup,
        into local: ChatMessage,
        metadata: inout AssistanceMetadata,
        requests: [UUID: RequestRecord]
    ) throws -> Bool {
        guard local.role == .assistant, incoming.role == local.roleRaw, !local.isStreaming else { return false }
        let remoteMeta = sanitizedRestoredMetadata(incoming.assistanceMetadata ?? AssistanceMetadata())
        let remote = MessageRevision(
            content: incoming.content,
            reasoningContent: incoming.reasoningContent,
            attachments: incoming.attachments.map(\.withBoundedImagePayload),
            providerID: incoming.providerID,
            providerName: incoming.providerName,
            modelID: incoming.modelID,
            modelDisplayName: incoming.modelDisplayName,
            accentHex: incoming.accentHex,
            promptTokens: LLMUsage.valid(incoming.promptTokens),
            completionTokens: LLMUsage.valid(incoming.completionTokens),
            cachedTokens: LLMUsage.valid(incoming.cachedTokens),
            latencyMs: LLMUsage.valid(incoming.latencyMs),
            thinkingDurationMs: LLMUsage.valid(incoming.thinkingDurationMs),
            finishReason: incoming.finishReason,
            isPersonaSimulation: remoteMeta.isPersonaSimulation,
            bookReply: remoteMeta.bookReply,
            personaExcerpts: remoteMeta.personaExcerpts,
            privateSpeaker: remoteMeta.privateSpeaker,
            knowledgeEvidence: remoteMeta.knowledgeEvidence,
            search: remoteMeta.search,
            requestedSearchQuery: remoteMeta.requestedSearchQuery,
            toolCalls: remoteMeta.toolCalls.isEmpty ? nil : remoteMeta.toolCalls,
            claimChecks: remoteMeta.claimChecks,
            createdAt: incoming.createdAt
        )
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
            guard metadata.revisions.count <= BackupArchiveValidator.maximumRevisionsPerMessage - newVersions.count else {
                throw BackupError.fileTooLarge
            }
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
        conversation.backupState.lastImportedSettings = .init(digest: try BackupExportBuilder.snapshot(conversation, includeMessages: false).configurationDigest(),
                                                                  exportedAt: exportedAt, portableDigest: true)
        conversation.activeLeafMessageID = c.activeLeafMessageID
        conversation.folderTag = c.folderTag
        conversation.createdAt = c.createdAt
        conversation.updatedAt = c.updatedAt
        return conversation
    }

    @MainActor
    static func importLegacyConversations(
        _ conversations: [LegacyExportConversation],
        in txContext: ModelContext,
        summary: inout ImportSummary
    ) throws {
        guard conversations.allSatisfy({ $0.messages.count <= BackupArchiveValidator.maximumImportedMessagesPerConversation }) else {
            throw BackupError.conversationMessageLimit
        }
        let existing = try txContext.fetch(FetchDescriptor<Conversation>())
        var importedIDs = Set(existing.map(\.id) + existing.compactMap { $0.backupState.legacyImportID })
        var recognized = Set<UUID>()
        let byDate = Dictionary(grouping: existing, by: \.updatedAt)
        var occurrences: [UUID: Int] = [:]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for legacy in conversations {
            let digest = UUID(contentOf: try encoder.encode(legacy))
            let ordinal = occurrences[digest, default: 0]
            occurrences[digest] = ordinal + 1
            let id = UUID(contentOf: Data("iosbox.legacy.chat/\(digest)/\(ordinal)".utf8))
            guard importedIDs.insert(id).inserted else { summary.skipped += 1; continue }
            if let prior = byDate[legacy.updatedAt]?.first(where: {
                !recognized.contains($0.id) && $0.backupState.legacyImportID == nil &&
                $0.id != id && legacy.matches($0)
            }) {
                prior.backupState.legacyImportID = id
                recognized.insert(prior.id)
                summary.skipped += 1
                continue
            }
            let conversation = Conversation(id: id, title: legacy.title, systemPrompt: legacy.systemPrompt)
            conversation.backupState.legacyImportID = id
            conversation.updatedAt = legacy.updatedAt
            conversation.createdAt = legacy.messages.first?.createdAt ?? legacy.updatedAt
            txContext.insert(conversation)
            for (index, m) in legacy.messages.enumerated() {
                let message = ChatMessage(
                    id: UUID(contentOf: Data("iosbox.legacy.message/\(id)/\(index)".utf8)),
                    role: MessageRole(rawValue: m.role) ?? .user,
                    content: m.content,
                    reasoningContent: m.reasoning,
                    sortIndex: index,
                    createdAt: m.createdAt
                )
                message.modelID = m.model
                message.modelDisplayName = m.model
                message.providerName = m.provider
                message.conversation = conversation
                txContext.insert(message)
                summary.messages += 1
            }
            summary.conversations += 1
            conversation.recomputeSummary()
        }
    }
}
