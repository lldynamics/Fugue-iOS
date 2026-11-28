import Foundation
import SwiftData
import Observation

extension ChatEngine {
    func insertContextDivider(in conversation: Conversation, context: ModelContext) {
        guard !isGenerating(in: conversation.id),
              PersistenceController.canCommitUserData(in: context) else { return }
        activeSummaryJobs.removeValue(forKey: conversation.id)
        activeSummaryTasks.removeValue(forKey: conversation.id)?.cancel()
        RollingContextSummaryStore.shared.clear(for: conversation.id)
        updateBackgroundExecution()
        let useTree = ConversationTree.usesTree(conversation)
        let parentID = useTree
            ? (ConversationTree.currentAnchorID(in: conversation) ?? ConversationTree.virtualRootID)
            : nil
        let nextSort = conversation.nextMessageSortIndex()
        let divider = ChatMessage(
            role: .system,
            content: String(localized: "已清除上文，以下开启新话题"),
            sortIndex: nextSort
        )
        var meta = AssistanceMetadata()
        meta.isContextDivider = true
        divider.assistanceMetadata = meta
        divider.parentMessageID = parentID
        divider.conversation = conversation
        conversation.messages.append(divider)
        context.insert(divider)
        if useTree {
            conversation.activeLeafMessageID = divider.id
        }
        conversation.recomputeSummary()
        conversation.updatedAt = Date()
        conversation.recomputeSummary()
        try? context.save()
        sessionStore.existingSession(for: conversation.id)?.invalidateTimelineSnapshot()
        SearchIndexer.shared.markConversationDirty(conversation.id, in: context.container)
    }

    func toggleContextExclusion(for message: ChatMessage, context: ModelContext) {
        var meta = message.assistanceMetadata
        meta.isExcludedFromContext.toggle()
        if meta.hasPersistedContent {
            message.assistanceMetadata = meta
        } else {
            message.assistanceMetadataData = nil
        }
        message.conversation?.recomputeSummary()
        try? context.save()
        if let convID = message.conversation?.id {
            sessionStore.existingSession(for: convID)?.invalidateTimelineSnapshot()
            SearchIndexer.shared.markConversationDirty(convID, in: context.container)
        }
    }

    func toggleBookmark(for message: ChatMessage, context: ModelContext) {
        var meta = message.assistanceMetadata
        meta.isBookmarked.toggle()
        meta.bookmarkUpdatedTimestamp = Date().timeIntervalSince1970
        let isBookmarkedNow = meta.isBookmarked
        message.isBookmarked = isBookmarkedNow
        if meta.hasPersistedContent {
            message.assistanceMetadata = meta
        } else {
            message.assistanceMetadataData = nil
        }
        if let conv = message.conversation {
            conv.recomputeSummary()
        }
        try? context.save()
        if let conv = message.conversation {
            sessionStore.existingSession(for: conv.id)?.invalidateTimelineSnapshot()
            SearchIndexer.shared.markConversationDirty(conv.id, in: context.container)
            if !isBookmarkedNow {
                SpotlightIndexService.shared.removeMessage(conversationID: conv.id, messageID: message.id)
            }
            SpotlightIndexService.shared.indexConversation(conv)
        }
    }

    /// Updates an earlier user turn, optionally preserving the old branch as a sibling, and regenerates fresh answers.
    @discardableResult
    func editUserMessageAndResend(
        userMessage: ChatMessage,
        newText: String,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        keepBranch: Bool = false,
        authorizedGroupMentions: GroupDiscussionCoordinator.MentionParseResult? = nil,
        authorizationIsCurrent: () -> Bool = { true }
    ) async -> SendOutcome {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !userMessage.attachments.isEmpty else { return .emptyInput }
        await stopGenerationAndWait(for: conversation.id)

        let active = ConversationTree.activeMessages(in: conversation)
        guard let idx = active.firstIndex(where: { $0.id == userMessage.id }) else { return .emptyInput }

        guard authorizationIsCurrent() else { return .noAvailableModel }
        let attachmentsSnapshot = userMessage.attachments
        let nextAssistantMeta = active[(idx + 1)...].first(where: { $0.role == .assistant })?.assistanceMetadata
        let preservedOptions = GenerationOptions(
            selectedMemoryIDs: userMessage.assistanceMetadata.selectedMemoryIDs ?? nextAssistantMeta?.selectedMemoryIDs,
            omitMemory: userMessage.assistanceMetadata.omittedMemory || nextAssistantMeta?.omittedMemory == true,
            omitKnowledge: userMessage.assistanceMetadata.omittedKnowledge || nextAssistantMeta?.omittedKnowledge == true,
            searchQuery: nextAssistantMeta?.requestedSearchQuery,
            quotedExcerpt: userMessage.assistanceMetadata.quotedExcerpt,
            authorizedGroupMentions: authorizedGroupMentions
        )

        return sendUserMessageInternal(
            text: trimmed,
            attachments: attachmentsSnapshot,
            in: conversation,
            providers: providers,
            context: context,
            kind: .answer,
            options: preservedOptions,
            editing: userMessage,
            keepBranch: keepBranch
        )
    }

    func deleteSingleMessage(
        _ message: ChatMessage,
        in conversation: Conversation,
        context: ModelContext
    ) async {
        if isGenerating(in: conversation.id) || activeTitleTasks[conversation.id] != nil || activeSummaryTasks[conversation.id] != nil {
            await stopGenerationAndWait(for: conversation.id)
        }
        guard PersistenceController.canCommitUserData(in: context) else { return }
        let deletedID = message.id
        let convID = conversation.id
        if context.hasChanges {
            guard (try? context.save()) != nil else { return }
        }
        MessagePresenceChange.recordDeletion([deletedID], in: conversation)
        ConversationTree.detachBeforeDeleting(message, in: conversation)
        conversation.messages.removeAll { $0.id == deletedID }
        context.delete(message)
        conversation.recomputeSummary()
        conversation.updatedAt = Date()
        conversation.recomputeSummary()
        do { try context.save() } catch { context.rollback(); return }
        sessionStore.existingSession(for: convID)?.invalidateTimelineSnapshot()
        SearchIndexer.shared.markConversationDirty(convID, in: context.container)
        invalidateStaleRollingSummaryIfNeeded(in: conversation)
        WebDAVAutoSyncCoordinator.shared.markWorkspaceChanged(in: context)
        let spotlight = SpotlightIndexService.shared
        spotlight.removeMessage(conversationID: convID, messageID: deletedID)
        spotlight.indexConversation(conversation)
    }

    func selectRevision(
        index targetIndex: Int,
        for assistantMessage: ChatMessage,
        context: ModelContext
    ) {
        guard !assistantMessage.isStreaming else { return }
        var meta = assistantMessage.assistanceMetadata
        if meta.activeRevisionIndex == nil,
           (!assistantMessage.content.isEmpty || !assistantMessage.reasoningContent.isEmpty || !assistantMessage.attachments.isEmpty) {
            meta.revisions.append(Self.snapshotRevision(of: assistantMessage))
        }
        guard meta.revisions.indices.contains(targetIndex) else { return }

        let chosen = meta.revisions[targetIndex]
        assistantMessage.applyRevision(chosen, metadata: &meta)

        if targetIndex == meta.revisions.count - 1 {
            meta.revisions.removeLast()
            meta.activeRevisionIndex = nil
        } else {
            meta.activeRevisionIndex = targetIndex
        }
        assistantMessage.assistanceMetadata = meta
        assistantMessage.conversation?.recomputeSummary()
        try? context.save()
        if let convID = assistantMessage.conversation?.id {
            sessionStore.existingSession(for: convID)?.invalidateTimelineSnapshot()
            SearchIndexer.shared.markConversationDirty(convID, in: context.container)
        }
    }

    func replyTarget(_ message: ChatMessage, in conversation: Conversation, providers: [ProviderConfig]) -> ResolvedModelTarget? {
        guard let id = message.providerID else {
            return conversation.primaryTarget.flatMap { AssistancePolicy.resolve($0, providers: providers) }
        }
        guard let provider = providers.first(where: { $0.id == id && $0.isEnabled && !$0.isDeleted }),
              let model = provider.enabledModels.first(where: { $0.id == message.modelID }) else { return nil }
        return provider.makeTarget(for: model)
    }

    func replyPersona(for message: ChatMessage, in conversation: Conversation, target: ResolvedModelTarget) -> GroupMember? {
        let meta = message.assistanceMetadata
        if let id = meta.groupMemberID, var member = conversation.groupMembers.first(where: { $0.id == id }) {
            // An alternate model may keep the public role and AI attribution, but receives none of the bound samples.
            if member.target.id != target.id {
                member.persona = member.isSimulatedPersona ? GroupPersona() : nil
                member.bookFriend = nil
            }
            if member.persona == nil, meta.isPersonaSimulation { member.persona = GroupPersona() }
            return member
        }
        guard let name = meta.groupMemberName, !name.isEmpty else { return nil }
        var historical = GroupMember(id: meta.groupMemberID ?? UUID(), name: name, title: meta.groupMemberTitle ?? "",
                                     avatarEmoji: meta.groupMemberEmoji ?? "🤖", accentHex: message.accentHex,
                                     rolePrompt: "", target: target)
        if meta.isPersonaSimulation { historical.persona = GroupPersona() }
        return historical
    }

    func titleTarget(in conversation: Conversation, providers: [ProviderConfig]) -> ResolvedModelTarget? {
        if let utility = AppPreferences.shared.resolvedUtilityTarget(in: providers) {
            return utility
        }
        let target = conversation.primaryTarget
            ?? conversation.activeGroupMembers.first?.target
            ?? conversation.arenaTargets.first
            ?? availableTargets(from: providers).first
        return target.flatMap { AssistancePolicy.resolve($0, providers: providers) }
    }

    func replyFallbacks(for message: ChatMessage, after target: ResolvedModelTarget, in conversation: Conversation,
                        providers: [ProviderConfig], requiresVision: Bool = false) -> [ResolvedModelTarget] {
        guard !conversation.isGroupMode, !conversation.isArenaMode, !message.isSynthesis,
              message.comparisonGroupID == nil, message.assistanceMetadata.groupMemberID == nil,
              message.assistanceMetadata.groupMemberName?.isEmpty != false else { return [] }
        return AssistancePolicy.fallbacks(after: target, settings: conversation.assistanceSettings,
                                          providers: providers, requiresVision: requiresVision)
    }
}
