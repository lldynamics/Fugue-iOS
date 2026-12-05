import Foundation
import FugueCore
import SwiftData

extension BackupImportCoordinator {
    static func importConversations(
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
                    pruneTombstonedLocalMessages(
                        in: localChat,
                        incoming: c,
                        changes: changes,
                        existingMessages: &existingMessages,
                        txContext: txContext,
                        sidecars: &sidecars,
                        summary: &summary
                    )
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
                let updatedExisting = try mergeExistingConversation(
                    c,
                    into: local,
                    archiveExportedAt: archive.exportedAt,
                    enforcingTombstones: enforcingTombstones,
                    recordsByID: recordsByID,
                    existingMessages: existingMessages,
                    sidecars: &sidecars
                )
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

            insertMissingMessages(
                missing,
                from: c,
                into: conversation,
                localIDs: localIDs,
                recordsByID: recordsByID,
                latestByMessage: latestByMessage,
                existingMessages: existingMessages,
                txContext: txContext,
                summary: &summary
            )
        }
    }

    private static func pruneTombstonedLocalMessages(
        in localChat: Conversation,
        incoming c: ConversationBackup,
        changes: [UUID: MessagePresenceChange],
        existingMessages: inout [UUID: ChatMessage],
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) {
        let removed = localChat.messages.filter { changes[$0.id]?.deleted == true }
        let removedIDs = Set(removed.map(\.id))
        guard !removed.isEmpty else { return }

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

    private static func mergeExistingConversation(
        _ incoming: ConversationBackup,
        into local: Conversation,
        archiveExportedAt: Date,
        enforcingTombstones: Bool,
        recordsByID: [UUID: RequestRecord],
        existingMessages: [UUID: ChatMessage],
        sidecars: inout BackupPostCommitSidecarUpdates
    ) throws -> Bool {
        var c = incoming
        var updatedExisting = BackupEntityMergers.mergeOrganization(c, into: local)
        let checkpoint = StudyCheckpoint.newest(local.assistanceSettings.studyCheckpoint, c.assistanceSettings?.studyCheckpoint)
        let version = local.backupState.lastImportedSettings
        let localConfiguration = BackupExportBuilder.snapshot(local, includeMessages: false)
        c.preserveLocalRecipients(from: localConfiguration)
        let incomingDigest = try c.configurationDigest()
        let currentDigest = try localConfiguration.configurationDigest()
        let acceptConfiguration = version.map {
            archiveExportedAt >= $0.exportedAt && currentDigest == $0.digest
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
           archiveExportedAt >= (version?.exportedAt ?? .distantPast) {
            local.backupState.lastImportedSettings = .init(digest: incomingDigest, exportedAt: archiveExportedAt)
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
            if let incomingDecisions = incomingMeta.arenaDecisions, !incomingDecisions.isEmpty {
                let saved = localMeta.arenaDecisions ?? []
                let savedIDs = Set(saved.map(\.id))
                let allowed = incomingDecisions.filter {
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
        return updatedExisting
    }

    private static func insertMissingMessages(
        _ missing: [MessageBackup],
        from c: ConversationBackup,
        into conversation: Conversation,
        localIDs: Set<UUID>,
        recordsByID: [UUID: RequestRecord],
        latestByMessage: [UUID: UUID],
        existingMessages: [UUID: ChatMessage],
        txContext: ModelContext,
        summary: inout ImportSummary
    ) {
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
