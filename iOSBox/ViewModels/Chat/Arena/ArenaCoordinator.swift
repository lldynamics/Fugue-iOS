import Foundation
import FugueCore
import SwiftData

/// Handles Arena comparison promotion, synthesis invocation, and context-reply switching.
@MainActor
final class ArenaCoordinator {
    let sessionStore: ConversationSessionStore
    let mutator: ConversationMutator
    let slotRunner: SlotStreamRunner

    init(
        sessionStore: ConversationSessionStore,
        mutator: ConversationMutator,
        slotRunner: SlotStreamRunner
    ) {
        self.sessionStore = sessionStore
        self.mutator = mutator
        self.slotRunner = slotRunner
    }

    func compareWithAnotherModel(
        assistantMessage: ChatMessage,
        secondTarget: ResolvedModelTarget,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) {
        guard !sessionStore.isGenerating(in: conversation.id), !mutator.hasUnsavedTurn(in: conversation.id),
              PersistenceController.canCommitUserData(in: context),
              assistantMessage.role == .assistant,
              assistantMessage.comparisonGroupID == nil,
              let resolvedSecond = AssistancePolicy.resolve(secondTarget, providers: providers) else {
            return
        }

        let active = ConversationTree.activeMessages(in: conversation)
        guard let targetIdx = active.firstIndex(where: { $0.id == assistantMessage.id }) else { return }

        let priorMessages = Array(active[..<targetIdx])
        let historySnapshot = PromptAssembler.buildPromptHistory(
            messages: priorMessages,
            limit: conversation.contextMessageLimit,
            conversation: conversation
        )
        guard !historySnapshot.isEmpty else { return }

        let groupID = UUID()
        conversation.normalizeMessageOrderIfNeeded()
        assistantMessage.comparisonGroupID = groupID
        assistantMessage.isSelectedInGroup = true

        let secondReply = ChatMessage(
            role: .assistant,
            target: resolvedSecond,
            comparisonGroupID: groupID,
            isSelectedInGroup: false,
            isStreaming: true,
            sortIndex: assistantMessage.sortIndex + 1,
            createdAt: assistantMessage.createdAt.addingTimeInterval(0.001)
        )
        appendReply(secondReply, parentID: assistantMessage.parentMessageID, to: conversation, context: context)

        let meta = SendTargetPlanner.replyMetadata(for: assistantMessage, prior: priorMessages)
        secondReply.assistanceMetadata.selectedMemoryIDs = meta.selectedMemoryIDs
        secondReply.assistanceMetadata.omittedMemory = meta.omittedMemory
        if meta.omittedKnowledge { secondReply.assistanceMetadata.omittedKnowledge = true }
        let topic = PromptAssembler.bookQuestion(in: priorMessages)
        let memoryInfo = PromptAssembler.prepareMemory(
            conversation: conversation, omitMemory: meta.omittedMemory,
            selectedIDs: meta.selectedMemoryIDs, topic: topic, context: context
        )
        secondReply.assistanceMetadata.memoryCount = memoryInfo.count

        var slot = StreamSlot(
            message: secondReply, candidates: [resolvedSecond], kind: .answer,
            systemPromptOverride: memoryInfo.systemPrompt,
            bookTurn: conversation.activeBookFriend.map { BookTurn(friend: $0, question: topic) }
        )
        slot.validateMemory = PromptAssembler.memoryValidator(conversation: conversation, omitMemory: meta.omittedMemory,
            selectedIDs: meta.selectedMemoryIDs, topic: topic, expected: memoryInfo, context: context)
        launchSlot(slot, history: historySnapshot, in: conversation, providers: providers, context: context)
    }

    func synthesize(
        groupID: UUID,
        target: ResolvedModelTarget,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) -> SynthesisOutcome {
        guard !sessionStore.isGenerating(in: conversation.id) else { return .busy }
        guard !mutator.hasUnsavedTurn(in: conversation.id) else { return .unsavedTurn }
        guard PersistenceController.canCommitUserData(in: context) else { return .unavailableModel }
        guard let resolvedJudge = AssistancePolicy.resolve(target, providers: providers) else {
            return .unavailableModel
        }

        let active = ConversationTree.activeMessages(in: conversation)
        let allOriginals = ArenaSynthesis.sources(in: active, groupID: groupID)
        let eligible = ArenaSynthesis.eligibleSources(in: active, groupID: groupID)
        guard eligible.count >= 2 else { return .insufficientAnswers }

        guard let firstGroupIdx = active.firstIndex(where: { $0.comparisonGroupID == groupID }) else {
            return .missingQuestion
        }
        let priorMessages = Array(active[..<firstGroupIdx])
        guard priorMessages.last?.role == .user else {
            return .missingQuestion
        }

        var historySnapshot = PromptAssembler.buildPromptHistory(
            messages: priorMessages,
            limit: conversation.contextMessageLimit,
            conversation: conversation
        )
        historySnapshot.append(LLMPromptMessage(
            role: .user,
            content: ArenaSynthesis.candidatePrompt(eligible, totalCount: allOriginals.count),
            attachments: []
        ))

        let digest = ArenaSynthesis.digest(of: allOriginals)
        let summaryMessage: ChatMessage
        if let existing = active.first(where: { $0.comparisonGroupID == groupID && $0.isSynthesis }) {
            summaryMessage = existing
            summaryMessage.providerID = resolvedJudge.providerID
            summaryMessage.providerName = resolvedJudge.providerName
            summaryMessage.modelID = resolvedJudge.modelID
            summaryMessage.modelDisplayName = resolvedJudge.modelDisplayName
            summaryMessage.accentHex = resolvedJudge.accentHex
            summaryMessage.content = ""
            summaryMessage.reasoningContent = ""
            summaryMessage.errorMessage = nil
            summaryMessage.finishReason = nil
            summaryMessage.promptTokens = nil
            summaryMessage.completionTokens = nil
            summaryMessage.cachedTokens = nil
            summaryMessage.latencyMs = nil
            summaryMessage.thinkingDurationMs = nil
            summaryMessage.synthesisSourceDigest = digest
            summaryMessage.isStreaming = true
        } else {
            conversation.normalizeMessageOrderIfNeeded()
            let groupMaxSort = conversation.messages.filter { $0.comparisonGroupID == groupID }.map(\.sortIndex).max()
                ?? (conversation.messages.map(\.sortIndex).max() ?? 0)
            let created = ChatMessage(
                role: .assistant, target: resolvedJudge, comparisonGroupID: groupID,
                isSelectedInGroup: false, isStreaming: true, sortIndex: groupMaxSort + 1
            )
            created.synthesisSourceDigest = digest
            appendReply(created, parentID: allOriginals.first?.parentMessageID, to: conversation, context: context)
            summaryMessage = created
        }

        let slot = StreamSlot(
            message: summaryMessage, candidates: [resolvedJudge], kind: .synthesis, systemPromptOverride: ArenaSynthesis.systemPrompt
        )
        launchSlot(slot, history: historySnapshot, in: conversation, providers: providers, context: context)
        return .started
    }

    func selectContextReply(
        _ reply: ChatMessage,
        in conversation: Conversation,
        context: ModelContext
    ) throws {
        guard let groupID = reply.comparisonGroupID, !sessionStore.isGenerating(in: conversation.id) else { return }
        let group = conversation.messages.filter { $0.comparisonGroupID == groupID && $0.parentMessageID == reply.parentMessageID }
        guard group.contains(where: { $0.id == reply.id }),
              !reply.isSynthesis || (ArenaSynthesis.isComplete(reply) && ArenaSynthesis.isCurrent(reply, in: group)) else { return }
        let previousSelection = group.map { ($0, $0.isSelectedInGroup) }
        let previousReplyParent = reply.parentMessageID
        let siblingIDs = Set(group.filter { $0.id != reply.id }.map(\.id))
        let usesTree = ConversationTree.usesTree(conversation)
        let reparentedChildren: [(ChatMessage, UUID?)] = usesTree && !siblingIDs.isEmpty
            ? conversation.messages
                .filter { msg in msg.comparisonGroupID != groupID && msg.parentMessageID.map(siblingIDs.contains) == true }
                .map { ($0, $0.parentMessageID) }
            : []
        let previousActiveLeaf = conversation.activeLeafMessageID

        for message in group { message.isSelectedInGroup = message.id == reply.id }
        if usesTree {
            if reply.parentMessageID == nil,
               let sharedParent = group.compactMap(\.parentMessageID).first(where: { !siblingIDs.contains($0) }) {
                reply.parentMessageID = sharedParent
            }
            for (child, _) in reparentedChildren { child.parentMessageID = reply.id }
            if let activeLeaf = conversation.activeLeafMessageID,
               siblingIDs.contains(activeLeaf) || activeLeaf == reply.id {
                ConversationTree.switchBranch(to: reply, in: conversation)
            }
        }

        conversation.recomputeSummary()
        do {
            try context.save()
        } catch {
            for (message, selected) in previousSelection { message.isSelectedInGroup = selected }
            reply.parentMessageID = previousReplyParent
            for (child, oldParent) in reparentedChildren { child.parentMessageID = oldParent }
            conversation.activeLeafMessageID = previousActiveLeaf
            conversation.recomputeSummary()
            throw error
        }
        sessionStore.existingSession(for: conversation.id)?.invalidateTimelineSnapshot()
        mutator.searchIndexer.markConversationDirty(conversation.id, in: context.container)
    }

    private func appendReply(_ reply: ChatMessage, parentID: UUID?, to conversation: Conversation, context: ModelContext) {
        reply.parentMessageID = parentID
        reply.conversation = conversation
        conversation.messages.append(reply)
        context.insert(reply)
    }

    private func launchSlot(
        _ slot: StreamSlot,
        history: [LLMPromptMessage],
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) {
        try? context.save()
        slotRunner.launchStreamingTasks(
            slots: [slot], historySnapshot: history, searchQuery: nil,
            conversation: conversation, providers: providers, context: context
        )
    }
}
