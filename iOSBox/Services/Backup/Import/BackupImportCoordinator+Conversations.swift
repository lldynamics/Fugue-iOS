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
        var addedMembers: [Conversation] = []
        var affectedProjects = Set<UUID>()
        for var c in archive.conversations {
            c.thinkingBudgetTokens = min(max(0, c.thinkingBudgetTokens), 32768)
            var seenTargets = Set<String>()
            c.arenaTargets = Array(c.arenaTargets.filter { seenTargets.insert($0.id).inserted }.prefix(4))
            if isBlockedByTombstone(.conversation, c.id, c.updatedAt) { continue }
            if let project = c.assistanceSettings?.project, project.isValid { affectedProjects.insert(project.id) }
            c.resolveLinkedPersonas(linkedProfiles)
            if var settings = c.assistanceSettings {
                if let project = settings.project, !project.isValid { settings.project = nil }
                settings.studyCheckpoint = settings.studyCheckpoint?.sanitized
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
            var removedMessages = false
            if enforcingTombstones {
                for (id, remote) in c.messageChanges ?? [:] where remote.supersedes(changes[id]) {
                    changes[id] = remote
                }
                var removedParents: [UUID: UUID] = [:]
                for message in localChat?.messages ?? [] where changes[message.id]?.deleted == true {
                    removedParents[message.id] = message.parentMessageID ?? ConversationTree.virtualRootID
                }
                for message in c.messages where changes[message.id]?.deleted == true {
                    removedParents[message.id] = message.parentMessageID ?? removedParents[message.id] ?? ConversationTree.virtualRootID
                }
                c.messages.removeAll { changes[$0.id]?.deleted == true }
                for index in c.messages.indices {
                    guard var parent = c.messages[index].parentMessageID, changes[parent]?.deleted == true else { continue }
                    var path = Set<UUID>()
                    while changes[parent]?.deleted == true {
                        guard path.insert(parent).inserted else { throw BackupError.conflictingIDs }
                        parent = removedParents[parent] ?? ConversationTree.virtualRootID
                    }
                    guard parent != c.messages[index].id else { throw BackupError.conflictingIDs }
                    for id in path { removedParents[id] = parent }
                    c.messages[index].parentMessageID = parent
                }
                if let leaf = c.activeLeafMessageID, changes[leaf]?.deleted == true { c.activeLeafMessageID = nil }
                if let localChat {
                    removedMessages = pruneTombstonedLocalMessages(
                        in: localChat,
                        incoming: c,
                        changes: changes,
                        existingMessages: &existingMessages,
                        txContext: txContext,
                        sidecars: &sidecars,
                        summary: &summary
                    )
                }
            } else {
                let restoredIDs = c.messages.map(\.id).filter { changes[$0]?.deleted == true }
                MessagePresenceChange.record(restoredIDs, deleted: false, in: &changes)
            }
            c.messageChanges = changes.isEmpty ? nil : changes
            if localChat == nil, let stages = c.assistanceSettings?.stageSummaries {
                c.assistanceSettings?.stageSummaries = ConversationStage.merged(stages, nil, changes: changes)
            }
            if let localChat, localChat.backupState.messageChanges != c.messageChanges {
                localChat.backupState.messageChanges = c.messageChanges
            }
            let missing = c.messages.filter { existingMessages[$0.id] == nil }
            let conversation: Conversation
            let localIDs: Set<UUID>
            if let local = localChat {
                if !missing.isEmpty, missing.count > BackupArchiveValidator.maximumImportedMessagesPerConversation - local.messages.count {
                    throw BackupError.conversationMessageLimit
                }
                let merged = try mergeExistingConversation(
                    c, into: local, archiveExportedAt: archive.exportedAt, enforcingTombstones: enforcingTombstones,
                    recordsByID: recordsByID, existingMessages: existingMessages, sidecars: &sidecars
                )
                if missing.isEmpty {
                    if removedMessages {
                        var parents = [UUID: UUID]()
                        for message in local.messages { parents[message.id] = message.parentMessageID }
                        try validateParents(parents)
                    }
                    if removedMessages || merged.messagesChanged { local.recomputeSummary() }
                    if merged.updated { summary.restoredConversations += 1 } else { summary.skipped += 1 }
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
                if conversation.assistanceSettings.project != nil { addedMembers.append(conversation) }
                localIDs = []
                summary.conversations += 1
                if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.conversation, c.id)) }
            }

            try insertMissingMessages(missing, from: c, into: conversation, localIDs: localIDs, recordsByID: recordsByID,
                                  latestByMessage: latestByMessage, existingMessages: existingMessages, txContext: txContext, summary: &summary)
        }
        // Partial restores can update just one member. Persist the winning project
        // document on every member without applying its defaults to existing chats.
        if !affectedProjects.isEmpty {
            let members = existingConversations.values.filter {
                guard let project = $0.assistanceSettings.project else { return false }
                return affectedProjects.contains(project.id)
            } + addedMembers
            let supportsRecords = txContext.container.schema.entities.contains { $0.name == "WorkspaceRecord" }
            let independent = supportsRecords ? try txContext.fetch(FetchDescriptor<WorkspaceRecord>(predicate: #Predicate { $0.kind == "project" })).filter { affectedProjects.contains($0.id) } : []
            for group in ChatProject.groups(in: members, stored: independent) where !group.members.isEmpty {
                if supportsRecords {
                    let data = try JSONEncoder().encode(group.project)
                    if let stored = independent.first(where: { $0.id == group.id }) {
                        if stored.project != group.project { stored.data = data; stored.updated = .now }
                    } else {
                        txContext.insert(WorkspaceRecord(id: group.id, kind: .project, data: data))
                    }
                }
                for chat in group.members where chat.assistanceSettings.project != group.project {
                    let prior = chat.assistanceSettings.project
                    if chat.folderTag == prior?.name { chat.folderTag = group.project.name }
                    chat.assistanceSettings.project = group.project
                }
            }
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
    ) -> Bool {
        guard changes.values.contains(where: \.deleted) else { return false }
        let removed = localChat.messages.filter { changes[$0.id]?.deleted == true }
        guard !removed.isEmpty else { return false }
        let removedIDs = Set(removed.map(\.id))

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
        return true
    }

    private static func mergeExistingConversation(
        _ incoming: ConversationBackup,
        into local: Conversation,
        archiveExportedAt: Date,
        enforcingTombstones: Bool,
        recordsByID: [UUID: RequestRecord],
        existingMessages: [UUID: ChatMessage],
        sidecars: inout BackupPostCommitSidecarUpdates
    ) throws -> (updated: Bool, messagesChanged: Bool) {
        var c = incoming
        var updatedExisting = BackupEntityMergers.mergeOrganization(c, into: local)
        let settings = local.assistanceSettings
        var merged = settings
        let version = local.backupState.lastImportedSettings
        let localConfiguration = BackupExportBuilder.snapshot(local, includeMessages: false)
        c.preserveLocalRecipients(from: localConfiguration)
        let incomingDigest = try c.configurationDigest()
        let currentDigest = try localConfiguration.configurationDigest()
        let acceptConfiguration = try version.map { baseline in
            guard archiveExportedAt >= baseline.exportedAt else { return false }
            if currentDigest == baseline.digest { return true }
            guard baseline.portableDigest != true else { return false }
            // Upgrade only a matching old baseline. Never overwrite an unverified local edit.
            return try localConfiguration.configurationDigest(legacy: true) == baseline.digest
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
            merged = c.assistanceSettings ?? settings
            updatedExisting = true
        }
        merged.project = ChatProject.merged(settings.project, c.assistanceSettings?.project)
        merged.studyCheckpoint = StudyCheckpoint.newest(settings.studyCheckpoint, c.assistanceSettings?.studyCheckpoint)
        merged.stageSummaries = ConversationStage.merged(settings.stageSummaries, c.assistanceSettings?.stageSummaries,
                                                          changes: c.messageChanges ?? [:])
        if merged != settings {
            try local.setAssistanceSettings(merged)
            updatedExisting = true
        }
        if acceptConfiguration || currentDigest == incomingDigest,
           archiveExportedAt >= (version?.exportedAt ?? .distantPast) {
            let applied = BackupExportBuilder.snapshot(local, includeMessages: false)
            local.backupState.lastImportedSettings = .init(digest: try applied.configurationDigest(),
                                                          exportedAt: archiveExportedAt, portableDigest: true)
        }
        if c.updatedAt > local.updatedAt { local.updatedAt = c.updatedAt; updatedExisting = true }
        var messagesChanged = false
        for incomingMsg in c.messages {
            guard let localMsg = existingMessages[incomingMsg.id] else { continue }
            let incomingMeta = BackupEntityMergers.sanitizedRestoredMetadata(incomingMsg.assistanceMetadata ?? AssistanceMetadata())
            var localMeta = localMsg.assistanceMetadata
            var metaMutated = try BackupEntityMergers.mergeReplies(incomingMsg, into: localMsg, metadata: &localMeta, requests: recordsByID)
            if localMsg.role == .user, incomingMsg.role == localMsg.roleRaw,
               let card = incomingMeta.practiceCard, card.messageID == localMsg.id,
               localMsg.content.contains(card.quote), card.updatedAt > (localMeta.practiceCard?.updatedAt ?? .distantPast) {
                localMeta.practiceCard = card
                metaMutated = true
            }
            if enforcingTombstones, let timestamp = incomingMeta.bookmarkUpdatedTimestamp,
               timestamp > (localMeta.bookmarkUpdatedTimestamp ?? 0) ||
                (timestamp == localMeta.bookmarkUpdatedTimestamp && !incomingMeta.isBookmarked && localMeta.isBookmarked) {
                if !incomingMeta.isBookmarked { sidecars.removedBookmarks.append((c.id, localMsg.id)) }
                localMeta.isBookmarked = incomingMeta.isBookmarked
                localMeta.bookmarkUpdatedTimestamp = timestamp
                localMeta.bookmarkedText = incomingMeta.isBookmarked ? incomingMeta.bookmarkedText : nil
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
                messagesChanged = true
            }
        }
        return (updatedExisting || messagesChanged, messagesChanged)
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
    ) throws {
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
            message.latestRequest = [m.latestRequestID, latestByMessage[m.id]]
                .compactMap { $0.flatMap { recordsByID[$0] } }
                .first { $0.conversationID == c.id && $0.messageID == m.id }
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
            // Linear legacy links can complete a cycle only after merging.
            var parents = [UUID: UUID]()
            for message in conversation.messages { parents[message.id] = message.parentMessageID }
            try validateParents(parents)
        }
        conversation.recomputeSummary()
    }
}
