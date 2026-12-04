import Foundation
import FugueCore
import SwiftData

/// Pure and entity-scoped merge helpers for providers, presets, conversation organization clocks,
/// reply revisions, restored metadata sanitization, and legacy conversation array imports.
enum BackupEntityMergers {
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
        let incomingByID = Dictionary(
            ProviderConfig.deduplicated(incoming.models).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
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
    ) -> Bool {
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
