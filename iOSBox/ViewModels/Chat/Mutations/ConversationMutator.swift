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
    private let persistMetadataEdit: (ModelContext) throws -> Void
    private let persistFinalTurn: (ModelContext) throws -> Void
    let searchIndexer: SearchIndexer
    let spotlightIndexer: SpotlightIndexService
    let rollingSummaryStore: RollingContextSummaryStore
    let cloudSync: CloudSyncRuntime

    /// Optional hooks wired by `ChatRuntime` to avoid cyclic dependencies with `PostTurnJobCoordinator`.
    var onCancelRollingSummary: (@MainActor (UUID) -> Void)?
    var onStopConversationIfActive: (@MainActor (UUID) async -> Void)?

    init(
        sessionStore: ConversationSessionStore = .shared,
        persistNewTurn: @escaping (ModelContext) throws -> Void = { try $0.save() },
        persistMetadataEdit: @escaping (ModelContext) throws -> Void = { try $0.save() },
        persistFinalTurn: @escaping (ModelContext) throws -> Void = { try $0.save() },
        searchIndexer: SearchIndexer = .shared,
        spotlightIndexer: SpotlightIndexService = .shared,
        rollingSummaryStore: RollingContextSummaryStore = .shared,
        cloudSync: CloudSyncRuntime = .shared
    ) {
        self.sessionStore = sessionStore
        self.persistNewTurn = persistNewTurn
        self.persistMetadataEdit = persistMetadataEdit
        self.persistFinalTurn = persistFinalTurn
        self.searchIndexer = searchIndexer
        self.spotlightIndexer = spotlightIndexer
        self.rollingSummaryStore = rollingSummaryStore
        self.cloudSync = cloudSync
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
            search: message.assistanceMetadata.search,
            requestedSearchQuery: message.assistanceMetadata.requestedSearchQuery,
            toolCalls: message.assistanceMetadata.toolCalls.isEmpty ? nil : message.assistanceMetadata.toolCalls,
            claimChecks: message.assistanceMetadata.claimChecks,
            createdAt: Date()
        )
    }

    func saveNewTurn(in context: ModelContext, revert: (() -> Void)? = nil) -> Bool {
        do {
            context.processPendingChanges()
            try persistNewTurn(context)
            return true
        } catch {
            if let revert {
                revert()
            } else {
                context.rollback()
            }
            return false
        }
    }

    // Keep the answer independently of SwiftData: a shared context can roll back to its
    // streaming placeholder between the failed commit and the user's retry.
    private struct UnsavedReply {
        let message: ChatMessage
        let id: UUID
        let wasInserted: Bool
        let role: MessageRole
        let sortIndex: Int
        let createdAt: Date
        let parentID: UUID?
        let comparisonGroupID: UUID?
        let selectedInGroup: Bool
        let content: String
        let reasoning: String
        let attachmentsData: Data
        let attachmentCount: Int
        let assistanceMetadataData: Data?
        let finishReason: String?
        let promptTokens: Int?
        let completionTokens: Int?
        let cachedTokens: Int?
        let latencyMs: Int?
        let thinkingDurationMs: Int?
        let providerID: UUID?
        let providerName: String
        let modelID: String
        let modelDisplayName: String
        let accentHex: String
        let error: String?

        @MainActor init(_ message: ChatMessage, insertedIDs: Set<UUID>) {
            self.message = message
            id = message.id
            wasInserted = insertedIDs.contains(id)
            role = message.role
            sortIndex = message.sortIndex
            createdAt = message.createdAt
            parentID = message.parentMessageID
            comparisonGroupID = message.comparisonGroupID
            selectedInGroup = message.isSelectedInGroup
            content = message.content
            reasoning = message.reasoningContent
            attachmentsData = message.attachmentsData
            attachmentCount = message.attachmentCount
            assistanceMetadataData = message.assistanceMetadataData
            finishReason = message.finishReason
            promptTokens = message.promptTokens
            completionTokens = message.completionTokens
            cachedTokens = message.cachedTokens
            latencyMs = message.latencyMs
            thinkingDurationMs = message.thinkingDurationMs
            providerID = message.providerID
            providerName = message.providerName
            modelID = message.modelID
            modelDisplayName = message.modelDisplayName
            accentHex = message.accentHex
            error = message.errorMessage
        }

        @MainActor func restoreIfRolledBack(in conversation: Conversation, context: ModelContext) throws {
            let row: ChatMessage
            if let existing = conversation.messages.first(where: { $0.id == id }) {
                // A finished row may already contain a later user edit.
                guard existing.isStreaming else { return }
                row = existing
            } else {
                // Only re-create an insert discarded by rollback. A deleted durable row stays deleted.
                guard wasInserted, !message.isDeleted else { throw CocoaError(.fileNoSuchFile) }
                let lookupID = id
                var descriptor = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.id == lookupID })
                descriptor.fetchLimit = 1
                guard try context.fetch(descriptor).isEmpty else { throw CocoaError(.fileWriteFileExists) }
                row = ChatMessage(id: id, role: role, comparisonGroupID: comparisonGroupID, isSelectedInGroup: selectedInGroup,
                                  sortIndex: sortIndex, createdAt: createdAt)
                row.parentMessageID = parentID
                context.insert(row)
                row.conversation = conversation
                if let parentID, conversation.activeLeafMessageID == parentID { conversation.activeLeafMessageID = id }
            }
            restoreValues(to: row)
        }

        @MainActor func restoreValues(to row: ChatMessage) {
            row.content = content
            row.reasoningContent = reasoning
            row.attachmentsData = attachmentsData
            row.attachmentCount = attachmentCount
            row.restoreMetadataBlob(assistanceMetadataData)
            row.finishReason = finishReason
            row.promptTokens = promptTokens
            row.completionTokens = completionTokens
            row.cachedTokens = cachedTokens
            row.latencyMs = latencyMs
            row.thinkingDurationMs = thinkingDurationMs
            row.providerID = providerID
            row.providerName = providerName
            row.modelID = modelID
            row.modelDisplayName = modelDisplayName
            row.accentHex = accentHex
            row.errorMessage = error
            row.isStreaming = false
        }
    }

    /// Restore only the reply being restarted; other unsaved edits in the context belong to the user.
    func replyStartRollback(for message: ChatMessage) -> () -> Void {
        let snapshot = UnsavedReply(message, insertedIDs: [])
        let wasStreaming = message.isStreaming
        return {
            snapshot.restoreValues(to: message)
            message.isStreaming = wasStreaming
        }
    }

    func hasUnsavedTurn(in conversationID: UUID) -> Bool {
        sessionStore.existingSession(for: conversationID)?.unsavedTurn != nil
    }

    @discardableResult
    func finishTurnLifecycle(
        conversation: Conversation,
        context: ModelContext,
        replies: [ChatMessage],
        appendedReply: ChatMessage? = nil
    ) -> Bool {
        guard ChatExecutionUtilities.isAlive(conversation) else { return false }
        let session = sessionStore.session(for: conversation.id)
        defer { sessionStore.finishAllSlots(in: conversation.id) }
        do {
            try saveConversationChanges(conversation, context: context, appendedReply: appendedReply)
            return true
        } catch {
            // Do not roll the answer back, mark it as a model error, or send it again.
            // On cancellation the last group slot may not yet be in the round's list.
            let ids = Set(replies.filter { ChatExecutionUtilities.isAlive($0) }.map(\.id))
                .union(session.streamingSlots.keys)
            let insertedIDs = Set(context.insertedModelsArray.compactMap { ($0 as? ChatMessage)?.id })
            let snapshots = conversation.sortedMessages
                .filter { ids.contains($0.id) }
                .map { UnsavedReply($0, insertedIDs: insertedIDs) }
            session.unsavedTurn = .init(
                answerText: snapshots.map(\.content)
                    .filter { !$0.isEmpty }.joined(separator: "\n\n"),
                retry: { [weak self] in
                    guard let self, ChatExecutionUtilities.isAlive(conversation) else { return false }
                    do {
                        for snapshot in snapshots { try snapshot.restoreIfRolledBack(in: conversation, context: context) }
                        try self.saveConversationChanges(conversation, context: context)
                        return true
                    } catch {
                        return false
                    }
                }
            )
            session.invalidateTimelineSnapshot()
            return false
        }
    }

    func saveConversationChanges(
        _ conversation: Conversation,
        context: ModelContext,
        appendedReply: ChatMessage? = nil,
        searchIndexer overrideIndexer: SearchIndexer? = nil
    ) throws {
        guard PersistenceController.canCommitUserData(in: context) else { throw CocoaError(.fileWriteNoPermission) }
        let indexer = overrideIndexer ?? searchIndexer
        let changedReply = appendedReply.flatMap { reply -> ChatMessage? in
            ChatExecutionUtilities.isAlive(reply) && conversation.finishLinearAppend(reply: reply) ? reply : nil
        }
        if changedReply == nil { conversation.recomputeSummary() }
        conversation.updatedAt = Date()
        try persistFinalTurn(context)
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
        guard !hasUnsavedTurn(in: conversation.id), PersistenceController.canCommitUserData(in: context) else { return .failure(.saveFailed) }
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
        let resolvedParentID = explicitParentID ?? nextTreeParent(in: conversation).parentID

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
            userMeta.quotedMaterials = ChatMaterial.validated(options.quotedMaterials, text: quote)
            userMeta.quotedExcerpt = ChatMaterial.excerpt(quote, items: userMeta.quotedMaterials)
            userMeta.quoteOrigin = options.quoteOrigin
            userMsg.assistanceMetadata = userMeta
        }
        userMsg.assistanceMetadata.historySelection = options.historySelection
        userMsg.assistanceMetadata.selectedMemoryIDs = options.selectedMemoryIDs
        userMsg.assistanceMetadata.omittedMemory = options.omitMemory
        if options.omitKnowledge { userMsg.assistanceMetadata.omittedKnowledge = true }
        attachMessage(userMsg, to: conversation, parentID: resolvedParentID, updateActiveLeaf: false, context: context)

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
        let tree = nextTreeParent(in: conversation)
        let msg = ChatMessage(role: .user, content: content, sortIndex: conversation.nextMessageSortIndex())
        if inheritedMeta.hasPersistedContent {
            msg.assistanceMetadata = inheritedMeta
        }
        let previousLeaf = conversation.activeLeafMessageID
        let previousUpdatedAt = conversation.updatedAt
        attachMessage(msg, to: conversation, parentID: tree.parentID, updateActiveLeaf: tree.usesTree, context: context)
        conversation.updatedAt = Date()
        let hasOtherActive = sessionStore.activeConversationIDs.contains { $0 != conversation.id }
        return saveNewTurn(in: context, revert: hasOtherActive ? {
            conversation.messages.removeAll { $0.id == msg.id }
            context.delete(msg)
            conversation.activeLeafMessageID = previousLeaf
            conversation.updatedAt = previousUpdatedAt
        } : nil)
    }

    private func nextTreeParent(in conversation: Conversation) -> (usesTree: Bool, parentID: UUID?) {
        let usesTree = ConversationTree.usesTree(conversation)
        let parentID = usesTree
            ? (ConversationTree.currentAnchorID(in: conversation) ?? ConversationTree.virtualRootID)
            : nil
        return (usesTree, parentID)
    }

    private func attachMessage(
        _ message: ChatMessage,
        to conversation: Conversation,
        parentID: UUID?,
        updateActiveLeaf: Bool,
        context: ModelContext
    ) {
        message.parentMessageID = parentID
        message.conversation = conversation
        conversation.messages.append(message)
        context.insert(message)
        if updateActiveLeaf {
            conversation.activeLeafMessageID = message.id
        }
    }

    private func persistMetadata(_ meta: AssistanceMetadata, on message: ChatMessage) {
        if meta.hasPersistedContent {
            message.assistanceMetadata = meta
        } else {
            message.restoreMetadataBlob(nil)
        }
    }

    // Establish a clean boundary before the synchronous edit. If the pre-save fails,
    // leave pending changes untouched. Only the second save may roll back this edit.
    private func beginMetadataMutation(_ context: ModelContext) throws {
        guard PersistenceController.canCommitUserData(in: context) else { throw CocoaError(.fileWriteNoPermission) }
        if context.hasChanges { try context.save() }
    }

    private func commitMetadataMutation(
        in conversation: Conversation?,
        context: ModelContext,
        updateTimestamp: Bool = false
    ) -> Bool {
        if updateTimestamp { conversation?.updatedAt = Date() }
        conversation?.recomputeSummary()
        do { try persistMetadataEdit(context) }
        catch { context.rollback(); return false }
        if let convID = conversation?.id {
            sessionStore.existingSession(for: convID)?.invalidateTimelineSnapshot()
            searchIndexer.markConversationDirty(convID, in: context.container)
        }
        return true
    }

    func cleanupInterruptedGroupTail(in conversation: Conversation, context: ModelContext) {
        guard PersistenceController.canCommitUserData(in: context) else { return }
        let active = ConversationTree.activeMessages(in: conversation)
        guard let last = active.last, last.role == .assistant, !last.isStreaming else { return }
        if last.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && last.reasoningContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && last.attachments.isEmpty {
            ConversationTree.detachBeforeDeleting(last, in: conversation)
            conversation.messages.removeAll { $0.id == last.id }
            context.delete(last)
        } else if last.errorMessage == String(localized: "已停止生成") {
            last.errorMessage = nil
        }
        do {
            try context.save()
        } catch {
            FugueLog.persistence.error("Failed to save post-stop message cleanup (code \((error as NSError).code))")
        }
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

    @discardableResult
    func insertContextDivider(in conversation: Conversation, context: ModelContext) -> Bool {
        guard (try? beginMetadataMutation(context)) != nil else { return false }
        guard !sessionStore.isGenerating(in: conversation.id) else { return false }
        let tree = nextTreeParent(in: conversation)
        let divider = ChatMessage(
            role: .system,
            content: String(localized: "已清除上文，以下开启新话题"),
            sortIndex: conversation.nextMessageSortIndex()
        )
        var meta = AssistanceMetadata()
        meta.isContextDivider = true
        divider.assistanceMetadata = meta
        attachMessage(divider, to: conversation, parentID: tree.parentID, updateActiveLeaf: tree.usesTree, context: context)
        guard commitMetadataMutation(in: conversation, context: context, updateTimestamp: true) else { return false }
        clearRollingSummary(for: conversation.id)
        return true
    }

    @discardableResult
    func toggleContextExclusion(for message: ChatMessage, context: ModelContext) -> Bool {
        guard (try? beginMetadataMutation(context)) != nil else { return false }
        var meta = message.assistanceMetadata
        meta.isExcludedFromContext.toggle()
        persistMetadata(meta, on: message)
        guard commitMetadataMutation(in: message.conversation, context: context) else { return false }
        if let chat = message.conversation { invalidateStaleRollingSummaryIfNeeded(in: chat) }
        return true
    }

    @discardableResult
    func toggleBookmark(for message: ChatMessage, context: ModelContext) -> Bool {
        guard (try? beginMetadataMutation(context)) != nil else { return false }
        var meta = message.assistanceMetadata
        meta.isBookmarked.toggle()
        meta.bookmarkedText = meta.isBookmarked && !message.isStreaming && !message.content.isEmpty ? message.content : nil
        meta.bookmarkUpdatedTimestamp = max(Date.now.timeIntervalSince1970, (meta.bookmarkUpdatedTimestamp ?? 0).nextUp)
        let isBookmarkedNow = meta.isBookmarked
        persistMetadata(meta, on: message)
        guard commitMetadataMutation(in: message.conversation, context: context) else { return false }
        if let conv = message.conversation {
            if !isBookmarkedNow {
                spotlightIndexer.removeMessage(conversationID: conv.id, messageID: message.id)
            }
            spotlightIndexer.indexConversation(conv)
        }
        return true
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
        guard PersistenceController.canCommitUserData(in: context),
              ChatExecutionUtilities.isAlive(conversation),
              ChatExecutionUtilities.isAlive(message) else { return }
        if let session = sessionStore.existingSession(for: conversation.id), session.unsavedTurn != nil {
            // The shared context save below must not discard another unsaved reply.
            guard session.retrySavingTurn() else { return }
        }
        let deletedID = message.id
        let convID = conversation.id
        if context.hasChanges {
            do {
                try context.save()
            } catch {
                FugueLog.persistence.error("Failed to flush pending changes before message delete (code \((error as NSError).code))")
                return
            }
        }
        MessagePresenceChange.recordDeletion([deletedID], in: conversation)
        if let stages = conversation.assistanceSettings.stageSummaries {
            conversation.assistanceSettings.stageSummaries = ConversationStage.merged(
                stages, nil, changes: conversation.backupState.messageChanges ?? [:])
        }
        ConversationTree.detachBeforeDeleting(message, in: conversation)
        conversation.messages.removeAll { $0.id == deletedID }
        context.delete(message)
        conversation.updatedAt = Date()
        conversation.recomputeSummary()
        do { try context.save() } catch { context.rollback(); return }
        sessionStore.existingSession(for: convID)?.invalidateTimelineSnapshot()
        searchIndexer.markConversationDirty(convID, in: context.container)
        invalidateStaleRollingSummaryIfNeeded(in: conversation)
        cloudSync.markWorkspaceChanged(in: context)
        spotlightIndexer.removeMessage(conversationID: convID, messageID: deletedID)
        spotlightIndexer.indexConversation(conversation)
    }

    @discardableResult
    func selectRevision(
        index targetIndex: Int,
        for assistantMessage: ChatMessage,
        context: ModelContext
    ) -> Bool {
        guard !assistantMessage.isStreaming else { return false }
        var meta = assistantMessage.assistanceMetadata
        if meta.activeRevisionIndex == nil,
           (!assistantMessage.content.isEmpty || !assistantMessage.reasoningContent.isEmpty || !assistantMessage.attachments.isEmpty) {
            meta.revisions.append(Self.snapshotRevision(of: assistantMessage))
        }
        guard meta.revisions.indices.contains(targetIndex), (try? beginMetadataMutation(context)) != nil else { return false }

        let chosen = meta.revisions[targetIndex]
        assistantMessage.applyRevision(chosen, metadata: &meta)

        if targetIndex == meta.revisions.count - 1 {
            meta.revisions.removeLast()
            meta.activeRevisionIndex = nil
        } else {
            meta.activeRevisionIndex = targetIndex
        }
        assistantMessage.assistanceMetadata = meta
        guard commitMetadataMutation(in: assistantMessage.conversation, context: context) else { return false }
        if let chat = assistantMessage.conversation { invalidateStaleRollingSummaryIfNeeded(in: chat) }
        return true
    }

    @discardableResult
    func forkConversation(
        upTo message: ChatMessage,
        in conversation: Conversation,
        context: ModelContext
    ) throws -> Conversation {
        try beginMetadataMutation(context)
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
            primaryTarget: conversation.primaryTarget
        )
        var forkSettings = conversation.assistanceSettings
        forkSettings.linkedFriendName = nil
        forkSettings.stageSummaries = nil
        forked.assistanceSettings = forkSettings
        forked.assistanceSettings.voicePractice = nil
        forked.assistanceSettings.studyCheckpoint = nil
        forked.folderTag = conversation.folderTag
        forked.isGroupMode = conversation.isGroupMode
        forked.groupMembers = conversation.groupMembers
        context.insert(forked)

        var copiedIDs: [UUID: UUID] = [:]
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
                if let original = meta.originalQuestionID {
                    // A missing source must remain unavailable, even after the fork.
                    meta.originalQuestionID = copiedIDs[original] ?? original
                }
                if case .selected(let ids) = meta.historySelection {
                    // Keep an empty selection restrictive when no referenced row was copied.
                    meta.historySelection = .selected(Set(ids.compactMap { copiedIDs[$0] }))
                }
                meta.revisions = []
                meta.arenaDecisions = nil
                meta.activeRevisionIndex = nil
                if meta.hasPersistedContent {
                    copy.assistanceMetadata = meta
                }
            }
            copiedIDs[src.id] = copy.id
            copy.conversation = forked
            forked.messages.append(copy)
            context.insert(copy)
        }
        forked.recomputeSummary()
        do { try persistMetadataEdit(context) }
        catch { context.rollback(); throw error }
        searchIndexer.markConversationDirty(forked.id, in: context.container)
        return forked
    }

    @discardableResult
    func acceptMemoryProposal(_ fact: String, on message: ChatMessage, context: ModelContext) -> Bool {
        guard PersistenceController.canCommitUserData(in: context) else { return false }
        let trimmed = fact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let existing = (try? context.fetch(FetchDescriptor<PersonalMemory>())) ?? []
        let alreadyStored = existing.contains(where: { $0.content.caseInsensitiveCompare(trimmed) == .orderedSame })
        var insertedMemory: PersonalMemory?
        if !alreadyStored {
            guard existing.count < PersonalMemory.maximumCount else {
                return false
            }
            let memory = PersonalMemory(content: String(trimmed.prefix(PersonalMemory.maximumCharacters)))
            context.insert(memory)
            insertedMemory = memory
        }
        let saved = dismissMemoryProposal(fact, on: message, context: context)
        if !saved, let insertedMemory {
            context.delete(insertedMemory)
        }
        return saved
    }

    @discardableResult
    func dismissMemoryProposal(_ fact: String, on message: ChatMessage, context: ModelContext) -> Bool {
        guard PersistenceController.canCommitUserData(in: context) else { return false }
        var meta = message.assistanceMetadata
        meta.proposedMemories.removeAll { $0 == fact }
        if !meta.handledMemories.contains(fact) {
            meta.handledMemories.append(fact)
        }
        let previous = message.assistanceMetadataData
        persistMetadata(meta, on: message)
        do {
            try context.save()
            return true
        } catch {
            message.restoreMetadataBlob(previous)
            FugueLog.persistence.error("Failed to save memory proposal dismissal (code \((error as NSError).code))")
            return false
        }
    }
}
