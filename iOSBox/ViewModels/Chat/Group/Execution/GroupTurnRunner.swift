import Foundation
import FugueCore
import SwiftData

/// Executes individual roundtable speaker turns: placeholder creation, `StreamSlot` wiring,
/// streaming execution via `SlotStreamRunner`, `[PASS]` retraction, and pre-flight search error bubbles.
@MainActor
struct GroupTurnRunner {
    struct TurnContext {
        let settings: AssistanceSettings
        let activeMembers: [GroupMember]
        let memoryInfo: (systemPrompt: String, count: Int)
        let omitMemory: Bool
        let omitKnowledge: Bool
        let selectedMemoryIDs: Set<UUID>?
        let requestedSearchQuery: String?
        let searchEvidence: SearchEvidence?
        let knowledgeEvidence: KnowledgeEvidence?
        let kbVolumeIDs: [UUID]
        let chapterLimits: [UUID: Int]
        let englishPreferred: Bool
        let recipientChecks: [String: @MainActor @Sendable () throws -> Void]
    }

    struct ExecutedTurn {
        let replyMessage: ChatMessage
        let directive: GroupTurnDirective
        let shouldUseTree: Bool
        let priorActive: [ChatMessage]
    }

    let slotRunner: SlotStreamRunner
    let friendMemoryStore: FriendMemoryStore

    func appendPreFlightSearchErrorBubble(
        errorText: String,
        query: String,
        userMessage: ChatMessage,
        leadMember: GroupMember?,
        leadTarget: ResolvedModelTarget?,
        omitMemory: Bool,
        omitKnowledge: Bool,
        selectedMemoryIDs: Set<UUID>?,
        conversation: Conversation,
        context: ModelContext
    ) {
        guard ChatExecutionUtilities.isAlive(conversation),
              let leadMember,
              let leadTarget else {
            try? context.save()
            return
        }
        let useTree = ConversationTree.usesTree(conversation)
        let nextSort = conversation.nextMessageSortIndex()
        let errMsg = ChatMessage(
            role: .assistant,
            target: leadTarget,
            isStreaming: false,
            sortIndex: nextSort
        )
        errMsg.accentHex = leadMember.accentHex
        errMsg.errorMessage = errorText
        errMsg.parentMessageID = useTree ? userMessage.id : nil
        var errMeta = AssistanceMetadata()
        errMeta.groupMemberID = leadMember.id
        errMeta.groupMemberName = leadMember.name
        errMeta.isPersonaSimulation = leadMember.isSimulatedPersona
        errMeta.groupMemberTitle = leadMember.title
        errMeta.groupMemberEmoji = leadMember.avatarEmoji
        errMeta.requestedSearchQuery = query
        errMeta.omittedMemory = omitMemory && conversation.assistanceSettings.usePersonalMemory
        errMeta.selectedMemoryIDs = selectedMemoryIDs
        errMeta.omittedKnowledge = omitKnowledge
        errMsg.assistanceMetadata = errMeta
        errMsg.conversation = conversation
        conversation.messages.append(errMsg)
        context.insert(errMsg)
        if useTree {
            conversation.activeLeafMessageID = errMsg.id
        }
        conversation.updatedAt = Date()
        try? context.save()
    }

    func executeStep(
        _ step: GroupOpening.Step,
        target: ResolvedModelTarget,
        turnsCompleted: Int,
        turnContext: TurnContext,
        conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) async -> ExecutedTurn {
        let shouldUseTree = ConversationTree.usesTree(conversation)
        let parentID = shouldUseTree
            ? (ConversationTree.currentAnchorID(in: conversation) ?? ConversationTree.virtualRootID)
            : nil
        let priorActive = ConversationTree.activeMessages(in: conversation)

        let nextSort = conversation.nextMessageSortIndex()
        let replyMsg = ChatMessage(
            role: .assistant,
            target: target,
            comparisonGroupID: nil,
            isSelectedInGroup: true,
            isStreaming: true,
            sortIndex: nextSort
        )
        replyMsg.accentHex = step.member.accentHex
        replyMsg.parentMessageID = parentID

        var meta = AssistanceMetadata()
        meta.groupMemberID = step.member.id
        meta.groupMemberName = step.member.name
        meta.isPersonaSimulation = step.member.isSimulatedPersona
        meta.groupMemberTitle = step.member.title
        meta.groupMemberEmoji = step.member.avatarEmoji
        meta.groupSpeechIntent = step.intent
        meta.selectedMemoryIDs = turnContext.selectedMemoryIDs
        meta.omittedKnowledge = turnContext.omitKnowledge
        meta.omittedMemory = turnContext.omitMemory && turnContext.settings.usePersonalMemory
        meta.memoryCount = turnContext.memoryInfo.count
        if turnsCompleted == 0 {
            meta.requestedSearchQuery = turnContext.requestedSearchQuery
            meta.search = turnContext.searchEvidence
            meta.knowledgeEvidence = turnContext.knowledgeEvidence
        }
        replyMsg.assistanceMetadata = meta
        replyMsg.conversation = conversation
        conversation.messages.append(replyMsg)
        context.insert(replyMsg)
        if shouldUseTree {
            conversation.activeLeafMessageID = replyMsg.id
        }
        try? context.save()

        let (systemPrompt, memberHistory) = GroupPromptBuilder.buildTurnPrompt(
            step: step,
            priorActive: priorActive,
            conversation: conversation,
            activeMembers: turnContext.activeMembers,
            baseSystemPrompt: turnContext.memoryInfo.systemPrompt,
            omitMemory: turnContext.omitMemory,
            englishPreferred: turnContext.englishPreferred,
            allowPass: step.allowPass || turnsCompleted > 0,
            friendMemoryStore: friendMemoryStore,
            searchEvidence: turnContext.searchEvidence,
            knowledgeEvidence: turnContext.knowledgeEvidence,
            recordReferences: { replyMsg.assistanceMetadata.personaExcerpts = $0 }
        )

        var slot = StreamSlot(
            message: replyMsg,
            candidates: [target],
            kind: step.intent == .summarize ? .synthesis : .answer,
            systemPromptOverride: systemPrompt,
            temperatureOverride: step.intent == .summarize ? 0.3 : step.member.temperature,
            groupSanitizer: GroupStreamSanitizer(
                speakerName: step.member.name,
                speakerDisplayLabel: step.member.displayLabel
            ),
            bookTurn: step.member.bookFriend.map {
                BookTurn(
                    friend: SendTargetPlanner.restrictedFriend($0, in: conversation),
                    question: PromptAssembler.bookQuestion(in: priorActive),
                    memberID: step.member.id
                )
            },
            approvedKnowledgeIDs: turnContext.omitKnowledge ? nil : Set(turnContext.kbVolumeIDs),
            knowledgeChapterLimits: turnContext.kbVolumeIDs.isEmpty ? nil : turnContext.chapterLimits
        )
        slot.approvedRecipientChecks = turnContext.recipientChecks
        let memberID = step.member.id
        slot.validateReviewedHistory = { [weak conversation] in
            guard let conversation, ChatExecutionUtilities.isAlive(conversation), conversation.isGroupMode,
                  conversation.activeGroupMembers.contains(where: { $0.id == memberID && $0.target.id == target.id }) else {
                throw AppCompliance.RequestChanged()
            }
        }

        let directive = await slotRunner.runSlotWithFallback(
            slot: slot,
            historySnapshot: memberHistory,
            conversation: conversation,
            providers: providers,
            context: context
        )
        return ExecutedTurn(
            replyMessage: replyMsg,
            directive: directive ?? GroupTurnDirective(),
            shouldUseTree: shouldUseTree,
            priorActive: priorActive
        )
    }

    /// Retracts a `[PASS]` placeholder message and picks the fallback next step when passing is allowed.
    func retractPassedReplyIfAllowed(
        replyMsg: ChatMessage,
        step: GroupOpening.Step,
        directive: GroupTurnDirective,
        turnsCompleted: Int,
        activeMembers: [GroupMember],
        explicitQueue: inout [GroupOpening.Step],
        spokenMemberIDs: inout Set<UUID>,
        conversation: Conversation,
        context: ModelContext
    ) -> (passed: Bool, nextStep: GroupOpening.Step?) {
        let canHonorPass = (step.allowPass || turnsCompleted > 0 || !explicitQueue.isEmpty) && directive.isPass
        guard canHonorPass, ChatExecutionUtilities.isAlive(replyMsg) else {
            return (false, nil)
        }

        ConversationTree.detachBeforeDeleting(replyMsg, in: conversation)
        conversation.messages.removeAll { $0.id == replyMsg.id }
        context.delete(replyMsg)
        try? context.save()

        if !explicitQueue.isEmpty {
            return (true, explicitQueue.removeFirst())
        }
        let remaining = activeMembers.filter { !spokenMemberIDs.contains($0.id) && $0.id != step.member.id }
        if let alt = remaining.first {
            spokenMemberIDs.insert(step.member.id)
            return (true, (alt, step.intent, false))
        }
        return (true, nil)
    }
}
