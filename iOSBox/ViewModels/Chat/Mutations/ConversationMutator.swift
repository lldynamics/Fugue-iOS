import Foundation
import FugueCore
import SwiftData

/// Owns all SwiftData conversation/message tree mutations, atomic turn commits,
/// snapshot invalidations, and indexing notifications.
@MainActor
final class ConversationMutator {
    struct AppendedUserTurn {
        let userMessage: ChatMessage
        let priorBranchMessages: [ChatMessage]
        let shouldUseTree: Bool
        let isFirstUserTurnOnBranch: Bool
        let nextSort: Int
    }

    enum AppendUserTurnResult {
        case success(AppendedUserTurn)
        case failure(SendOutcome)
    }

    let sessionStore: ConversationSessionStore
    let persistNewTurn: (ModelContext) throws -> Void
    let searchIndexer: SearchIndexer
    let spotlightIndexer: SpotlightIndexService
    let rollingSummaryStore: RollingContextSummaryStore
    let webDAVSync: WebDAVAutoSyncCoordinator

    /// Optional hooks wired by `ChatRuntime` to avoid cyclic dependencies with `PostTurnJobCoordinator`.
    var onCancelRollingSummary: (@MainActor (UUID) -> Void)?
    var onStopConversationIfActive: (@MainActor (UUID) async -> Void)?

    init(
        sessionStore: ConversationSessionStore = .shared,
        persistNewTurn: @escaping (ModelContext) throws -> Void = { try $0.save() },
        searchIndexer: SearchIndexer = .shared,
        spotlightIndexer: SpotlightIndexService = .shared,
        rollingSummaryStore: RollingContextSummaryStore = .shared,
        webDAVSync: WebDAVAutoSyncCoordinator = .shared
    ) {
        self.sessionStore = sessionStore
        self.persistNewTurn = persistNewTurn
        self.searchIndexer = searchIndexer
        self.spotlightIndexer = spotlightIndexer
        self.rollingSummaryStore = rollingSummaryStore
        self.webDAVSync = webDAVSync
    }

    static func snapshotRevision(of message: ChatMessage) -> MessageRevision {
        MessageRevision(
            content: message.content,
            reasoningContent: message.reasoningContent,
            attachments: message.attachments,
            providerID: message.providerID,
            providerName: message.providerName,
            modelID: message.modelID,
            modelDisplayName: message.modelDisplayName,
            accentHex: message.accentHex,
            promptTokens: message.promptTokens,
            completionTokens: message.completionTokens,
            cachedTokens: message.cachedTokens,
            latencyMs: message.latencyMs,
            thinkingDurationMs: message.thinkingDurationMs,
            finishReason: message.finishReason,
            isPersonaSimulation: message.assistanceMetadata.isPersonaSimulation,
            bookReply: message.assistanceMetadata.bookReply,
            personaExcerpts: message.assistanceMetadata.personaExcerpts,
            privateSpeaker: message.assistanceMetadata.privateSpeaker,
            knowledgeEvidence: message.assistanceMetadata.knowledgeEvidence,
            claimChecks: message.assistanceMetadata.claimChecks,
            createdAt: Date()
        )
    }

    func saveNewTurn(in context: ModelContext) -> Bool {
        do {
            context.processPendingChanges()
            try persistNewTurn(context)
            return true
        } catch {
            context.rollback()
            return false
        }
    }

    func finishTurnLifecycle(
        conversation: Conversation,
        context: ModelContext,
        appendedReply: ChatMessage? = nil
    ) {
        guard ChatExecutionUtilities.isAlive(conversation) else { return }
        sessionStore.finishAllSlots(in: conversation.id)
        try? saveConversationChanges(conversation, context: context, appendedReply: appendedReply)
    }

    func saveConversationChanges(
        _ conversation: Conversation,
        context: ModelContext,
        appendedReply: ChatMessage? = nil,
        searchIndexer overrideIndexer: SearchIndexer? = nil
    ) throws {
        let indexer = overrideIndexer ?? searchIndexer
        let changedReply = appendedReply.flatMap { reply -> ChatMessage? in
            ChatExecutionUtilities.isAlive(reply) && conversation.finishLinearAppend(reply: reply) ? reply : nil
        }
        if changedReply == nil { conversation.recomputeSummary() }
        conversation.updatedAt = Date()
        try context.save()
        sessionStore.existingSession(for: conversation.id)?.invalidateTimelineSnapshot()
        if let changedReply {
            indexer.markMessagesChanged([changedReply.id], conversationID: conversation.id, in: context.container)
        } else {
            indexer.markConversationDirty(conversation.id, in: context.container)
        }
        spotlightIndexer.indexConversation(conversation, changedMessages: changedReply.map { [$0] })
    }

    /// Appends a user message (optionally replacing or branching from an edited earlier user turn).
    /// Callers commit via `saveNewTurn(in:)` after optionally inserting assistant placeholder slots in the same transaction.
    func appendUserTurn(
        trimmedText: String,
        attachments: [MessageAttachment],
        in conversation: Conversation,
        context: ModelContext,
        options: GenerationOptions,
        editing original: ChatMessage? = nil,
        keepBranch: Bool = false
    ) -> AppendUserTurnResult {
        guard PersistenceController.canCommitUserData(in: context) else { return .failure(.saveFailed) }
        // Commit pre-existing edits first so rollback affects only this turn.
        do {
            if context.hasChanges { try context.save() }
        } catch {
            return .failure(.saveFailed)
        }

        var explicitParentID: UUID?
        if let original {
            if keepBranch {
                ConversationTree.ensureExplicitParentLinks(in: conversation)
                explicitParentID = original.parentMessageID ?? ConversationTree.virtualRootID
            } else if ConversationTree.usesTree(conversation) {
                let originalParent = original.parentMessageID ?? ConversationTree.virtualRootID
                let subtree = ConversationTree.descendantSubtree(from: original, in: conversation)
                guard !subtree.isEmpty else { return .failure(.emptyInput) }
                let removedIDs = Set(subtree.map(\.id))
                MessagePresenceChange.recordDeletion(subtree.map(\.id), in: conversation)
                conversation.messages.removeAll { removedIDs.contains($0.id) }
                for message in subtree {
                    context.delete(message)
                }
                explicitParentID = originalParent
                if let activeLeaf = conversation.activeLeafMessageID, removedIDs.contains(activeLeaf) {
                    conversation.activeLeafMessageID = originalParent == ConversationTree.virtualRootID ? nil : originalParent
                }
            } else {
                let sorted = ConversationTree.activeMessages(in: conversation)
                guard let index = sorted.firstIndex(where: { $0.id == original.id }) else { return .failure(.emptyInput) }
                MessagePresenceChange.recordDeletion(sorted[index...].map(\.id), in: conversation)
                for message in sorted[index...] {
                    conversation.messages.removeAll { $0.id == message.id }
                    context.delete(message)
                }
            }
        }

        let shouldUseTree = explicitParentID != nil || ConversationTree.usesTree(conversation)
        let resolvedParentID: UUID?
        if let explicitParentID {
            resolvedParentID = explicitParentID
        } else if shouldUseTree {
            resolvedParentID = ConversationTree.currentAnchorID(in: conversation) ?? ConversationTree.virtualRootID
        } else {
            resolvedParentID = nil
        }

        // Snapshot prior branch messages before appending when branching at an earlier parent.
        let priorBranchMessages: [ChatMessage]
        if let explicitParentID {
            if explicitParentID == ConversationTree.virtualRootID {
                priorBranchMessages = []
            } else {
                let savedLeaf = conversation.activeLeafMessageID
                conversation.activeLeafMessageID = explicitParentID
                priorBranchMessages = ConversationTree.activeMessages(in: conversation)
                conversation.activeLeafMessageID = savedLeaf
            }
        } else {
            priorBranchMessages = ConversationTree.activeMessages(in: conversation)
        }

        let nextSort = conversation.nextMessageSortIndex()
        let userMsg = ChatMessage(
            role: .user,
            content: trimmedText,
            attachments: attachments,
            sortIndex: nextSort
        )
        if let quote = options.quotedExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty {
            var userMeta = AssistanceMetadata()
            userMeta.quotedExcerpt = String(quote.prefix(1200))
            userMsg.assistanceMetadata = userMeta
        }
        userMsg.assistanceMetadata.selectedMemoryIDs = options.selectedMemoryIDs
        userMsg.assistanceMetadata.omittedMemory = options.omitMemory
        if options.omitKnowledge { userMsg.assistanceMetadata.omittedKnowledge = true }
        userMsg.parentMessageID = resolvedParentID
        userMsg.conversation = conversation
        conversation.messages.append(userMsg)
        context.insert(userMsg)

        let isFirstUserTurnOnBranch = !priorBranchMessages.contains(where: { $0.role == .user })
        if isFirstUserTurnOnBranch && Conversation.isDefaultTitle(conversation.title) {
            conversation.title = PromptAssembler.makeConversationTitle(from: trimmedText, attachments: attachments)
        }
        conversation.updatedAt = Date()
        if original != nil {
            invalidateStaleRollingSummaryIfNeeded(in: conversation, branchMessages: priorBranchMessages + [userMsg])
        }

        return .success(AppendedUserTurn(
            userMessage: userMsg,
            priorBranchMessages: priorBranchMessages,
            shouldUseTree: shouldUseTree,
            isFirstUserTurnOnBranch: isFirstUserTurnOnBranch,
            nextSort: nextSort
        ))
    }

    func appendHostGroupActionMessage(
        _ content: String,
        previousOptions: AssistanceMetadata,
        in conversation: Conversation,
        context: ModelContext
    ) -> Bool {
        do { if context.hasChanges { try context.save() } }
        catch { return false }
        var inheritedMeta = AssistanceMetadata()
        inheritedMeta.selectedMemoryIDs = previousOptions.selectedMemoryIDs
        inheritedMeta.omittedMemory = previousOptions.omittedMemory
        inheritedMeta.omittedKnowledge = previousOptions.omittedKnowledge
        let shouldUseTree = ConversationTree.usesTree(conversation)
        let parentID = shouldUseTree
            ? (ConversationTree.currentAnchorID(in: conversation) ?? ConversationTree.virtualRootID)
            : nil
        let nextSort = conversation.nextMessageSortIndex()
        let msg = ChatMessage(role: .user, content: content, sortIndex: nextSort)
        if inheritedMeta.hasPersistedContent {
            msg.assistanceMetadata = inheritedMeta
        }
        msg.parentMessageID = parentID
        msg.conversation = conversation
        conversation.messages.append(msg)
        context.insert(msg)
        if shouldUseTree {
            conversation.activeLeafMessageID = msg.id
        }
        conversation.updatedAt = Date()
        return saveNewTurn(in: context)
    }

    func cleanupInterruptedGroupTail(in conversation: Conversation, context: ModelContext) {
        let active = ConversationTree.activeMessages(in: conversation)
        guard let last = active.last, last.role == .assistant else { return }
        if last.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && last.reasoningContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && last.attachments.isEmpty {
            ConversationTree.detachBeforeDeleting(last, in: conversation)
            conversation.messages.removeAll { $0.id == last.id }
            context.delete(last)
        } else if last.errorMessage == String(localized: "已停止生成") {
            last.errorMessage = nil
        }
        try? context.save()
    }

    func invalidateStaleRollingSummaryIfNeeded(
        in conversation: Conversation,
        branchMessages: [ChatMessage]? = nil
    ) {
        guard let summary = rollingSummaryStore.summary(for: conversation.id) else { return }
        let active = branchMessages ?? ConversationTree.activeMessages(in: conversation)
        let latestDividerID = active.last(where: { $0.assistanceMetadata.isContextDivider })?.id
        let collapsed = PromptAssembler.eligiblePromptContext(active)
        let dropped = RollingContextSummaryStore.droppedMessages(from: collapsed, limit: conversation.contextMessageLimit)
        if !RollingContextSummaryStore.isSummaryValid(summary, dropped: dropped, latestContextDividerID: latestDividerID) {
            onCancelRollingSummary?(conversation.id)
            rollingSummaryStore.clear(for: conversation.id)
        }
    }

    func clearRollingSummary(for conversationID: UUID) {
        onCancelRollingSummary?(conversationID)
        rollingSummaryStore.clear(for: conversationID)
    }

    func insertContextDivider(in conversation: Conversation, context: ModelContext) {
        guard !sessionStore.isGenerating(in: conversation.id),
              PersistenceController.canCommitUserData(in: context) else { return }
        clearRollingSummary(for: conversation.id)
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
        conversation.updatedAt = Date()
        conversation.recomputeSummary()
        try? context.save()
        sessionStore.existingSession(for: conversation.id)?.invalidateTimelineSnapshot()
        searchIndexer.markConversationDirty(conversation.id, in: context.container)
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
            searchIndexer.markConversationDirty(convID, in: context.container)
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
            searchIndexer.markConversationDirty(conv.id, in: context.container)
            if !isBookmarkedNow {
                spotlightIndexer.removeMessage(conversationID: conv.id, messageID: message.id)
            }
            spotlightIndexer.indexConversation(conv)
        }
    }

    func deleteSingleMessage(
        _ message: ChatMessage,
        in conversation: Conversation,
        context: ModelContext
    ) async {
        if let stopHook = onStopConversationIfActive {
            await stopHook(conversation.id)
        } else if sessionStore.isGenerating(in: conversation.id) {
            await sessionStore.stopGenerationAndWait(for: conversation.id)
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
        conversation.updatedAt = Date()
        conversation.recomputeSummary()
        do { try context.save() } catch { context.rollback(); return }
        sessionStore.existingSession(for: convID)?.invalidateTimelineSnapshot()
        searchIndexer.markConversationDirty(convID, in: context.container)
        invalidateStaleRollingSummaryIfNeeded(in: conversation)
        webDAVSync.markWorkspaceChanged(in: context)
        spotlightIndexer.removeMessage(conversationID: convID, messageID: deletedID)
        spotlightIndexer.indexConversation(conversation)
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
            searchIndexer.markConversationDirty(convID, in: context.container)
        }
    }

    @discardableResult
    func forkConversation(
        upTo message: ChatMessage,
        in conversation: Conversation,
        context: ModelContext
    ) -> Conversation {
        let active = ConversationTree.activeMessages(in: conversation)
        let prefixSlice: [ChatMessage]
        if let idx = active.firstIndex(where: { $0.id == message.id }) {
            prefixSlice = Array(active[...idx]).filter { candidate in
                if candidate.isSynthesis && !ArenaSynthesis.isCurrent(candidate, in: active) { return false }
                if let gid = candidate.comparisonGroupID {
                    if candidate.id == message.id { return true }
                    if message.comparisonGroupID == gid { return false }
                    return candidate.isSelectedInGroup
                }
                return true
            }
        } else {
            prefixSlice = []
        }

        let forked = Conversation(
            title: String(localized: "\(conversation.title) · 分支"),
            isPinned: false,
            assistantID: conversation.assistantID,
            assistantEmoji: conversation.assistantEmoji,
            systemPrompt: conversation.systemPrompt,
            temperature: conversation.temperature,
            useCustomTemperature: conversation.useCustomTemperature,
            topP: conversation.topP,
            maxOutputTokens: conversation.maxOutputTokens,
            contextMessageLimit: conversation.contextMessageLimit,
            enableThinking: conversation.enableThinking,
            thinkingBudgetTokens: conversation.thinkingBudgetTokens,
            isArenaMode: false,
            primaryTarget: conversation.primaryTarget,
            arenaTargets: conversation.arenaTargets
        )
        forked.assistanceSettings = conversation.assistanceSettings
        forked.assistanceSettings.voicePractice = nil
        forked.assistanceSettings.studyCheckpoint = nil
        forked.folderTag = conversation.folderTag
        forked.isGroupMode = conversation.isGroupMode
        forked.groupMembers = conversation.groupMembers
        guard PersistenceController.canCommitUserData(in: context) else { return conversation }
        context.insert(forked)

        for (index, src) in prefixSlice.enumerated() {
            let copy = ChatMessage(
                role: src.role,
                content: src.content,
                reasoningContent: src.reasoningContent,
                attachments: src.attachments,
                comparisonGroupID: nil,
                isSelectedInGroup: true,
                isStreaming: false,
                sortIndex: index,
                createdAt: src.createdAt
            )
            copy.providerID = src.providerID
            copy.providerName = src.providerName
            copy.modelID = src.modelID
            copy.modelDisplayName = src.modelDisplayName
            copy.accentHex = src.accentHex
            copy.promptTokens = src.promptTokens
            copy.completionTokens = src.completionTokens
            copy.cachedTokens = src.cachedTokens
            copy.latencyMs = src.latencyMs
            copy.thinkingDurationMs = src.thinkingDurationMs
            copy.finishReason = src.finishReason
            if src.assistanceMetadataData != nil {
                var meta = src.assistanceMetadata
                meta.revisions = []
                meta.arenaDecisions = nil
                meta.activeRevisionIndex = nil
                if meta.hasPersistedContent {
                    copy.assistanceMetadata = meta
                }
            }
            copy.conversation = forked
            forked.messages.append(copy)
            context.insert(copy)
        }
        try? context.save()
        return forked
    }

    @discardableResult
    func acceptMemoryProposal(_ fact: String, on message: ChatMessage, context: ModelContext) -> Bool {
        let trimmed = fact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let existing = (try? context.fetch(FetchDescriptor<PersonalMemory>())) ?? []
        let alreadyStored = existing.contains(where: { $0.content.caseInsensitiveCompare(trimmed) == .orderedSame })
        if !alreadyStored {
            guard existing.count < PersonalMemory.maximumCount else {
                return false
            }
            context.insert(PersonalMemory(content: String(trimmed.prefix(PersonalMemory.maximumCharacters))))
        }
        dismissMemoryProposal(fact, on: message, context: context)
        return true
    }

    func dismissMemoryProposal(_ fact: String, on message: ChatMessage, context: ModelContext) {
        var meta = message.assistanceMetadata
        meta.proposedMemories.removeAll { $0 == fact }
        if !meta.handledMemories.contains(fact) {
            meta.handledMemories.append(fact)
        }
        if meta.hasPersistedContent {
            message.assistanceMetadata = meta
        } else {
            message.assistanceMetadataData = nil
        }
        try? context.save()
    }
}
