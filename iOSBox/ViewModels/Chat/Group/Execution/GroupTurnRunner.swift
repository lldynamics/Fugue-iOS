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
        let memoryTopic: String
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

    private func appendMemberMessage(
        member: GroupMember, target: ResolvedModelTarget, isStreaming: Bool, parentMessageID: UUID?, useTree: Bool,
        omitMemory: Bool, usePersonalMemory: Bool, omitKnowledge: Bool, selectedMemoryIDs: Set<UUID>?,
        touchUpdatedAt: Bool = false, in conversation: Conversation, context: ModelContext,
        configure: (ChatMessage, inout AssistanceMetadata) -> Void
    ) -> ChatMessage {
        let message = ChatMessage(role: .assistant, target: target, isStreaming: isStreaming, sortIndex: conversation.nextMessageSortIndex())
        message.accentHex = member.accentHex
        message.parentMessageID = parentMessageID
        var meta = AssistanceMetadata()
        meta.groupMemberID = member.id
        meta.groupMemberName = member.name
        meta.isPersonaSimulation = member.isSimulatedPersona
        meta.groupMemberTitle = member.title
        meta.groupMemberEmoji = member.avatarEmoji
        meta.omittedMemory = omitMemory && (usePersonalMemory || AppPreferences.shared.automaticPersonalMemory)
        meta.selectedMemoryIDs = selectedMemoryIDs
        meta.omittedKnowledge = omitKnowledge
        configure(message, &meta)
        message.assistanceMetadata = meta
        message.conversation = conversation
        conversation.messages.append(message)
        context.insert(message)
        if useTree { conversation.activeLeafMessageID = message.id }
        if touchUpdatedAt { conversation.updatedAt = Date() }
        return message
    }

    func appendPreFlightSearchErrorBubble(
        errorText: String, query: String, userMessage: ChatMessage, leadMember: GroupMember?, leadTarget: ResolvedModelTarget?,
        omitMemory: Bool, omitKnowledge: Bool, selectedMemoryIDs: Set<UUID>?, conversation: Conversation, context: ModelContext
    ) -> ChatMessage? {
        guard ChatExecutionUtilities.isAlive(conversation), let leadMember, let leadTarget else { return nil }
        let useTree = ConversationTree.usesTree(conversation)
        return appendMemberMessage(
            member: leadMember, target: leadTarget, isStreaming: false,
            parentMessageID: useTree ? userMessage.id : nil, useTree: useTree,
            omitMemory: omitMemory, usePersonalMemory: conversation.assistanceSettings.usePersonalMemory,
            omitKnowledge: omitKnowledge, selectedMemoryIDs: selectedMemoryIDs,
            touchUpdatedAt: true, in: conversation, context: context
        ) { msg, meta in
            msg.errorMessage = errorText
            meta.requestedSearchQuery = query
        }
    }

    func executeStep(
        _ step: GroupOpening.Step, target: ResolvedModelTarget, turnsCompleted: Int,
        turnContext: TurnContext, conversation: Conversation, providers: [ProviderConfig], context: ModelContext
    ) async -> ExecutedTurn {
        let shouldUseTree = ConversationTree.usesTree(conversation)
        let parentID = shouldUseTree ? (ConversationTree.currentAnchorID(in: conversation) ?? ConversationTree.virtualRootID) : nil
        let priorActive = ConversationTree.activeMessages(in: conversation)
        let reviewedPrior = ConversationTree.reviewSnapshot(in: conversation)
        let replyMsg = appendMemberMessage(
            member: step.member, target: target, isStreaming: true,
            parentMessageID: parentID, useTree: shouldUseTree,
            omitMemory: turnContext.omitMemory, usePersonalMemory: turnContext.settings.usePersonalMemory,
            omitKnowledge: turnContext.omitKnowledge, selectedMemoryIDs: turnContext.selectedMemoryIDs,
            in: conversation, context: context
        ) { _, meta in
            meta.groupSpeechIntent = step.intent
            meta.memoryCount = turnContext.memoryInfo.count
            if turnsCompleted == 0 {
                meta.requestedSearchQuery = turnContext.requestedSearchQuery
                meta.search = turnContext.searchEvidence
                meta.knowledgeEvidence = turnContext.knowledgeEvidence
            }
        }

        do {
            try context.save()
        } catch {
            replyMsg.errorMessage = error.localizedDescription
            replyMsg.isStreaming = false
            return ExecutedTurn(replyMessage: replyMsg, directive: GroupTurnDirective(), shouldUseTree: shouldUseTree, priorActive: priorActive)
        }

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
        slot.validateMemory = PromptAssembler.memoryValidator(conversation: conversation, omitMemory: turnContext.omitMemory,
            selectedIDs: turnContext.selectedMemoryIDs, topic: turnContext.memoryTopic,
            expected: turnContext.memoryInfo, context: context)
        let memberID = step.member.id
        slot.validateReviewedHistory = { [weak conversation] in
            guard let conversation, ChatExecutionUtilities.isAlive(conversation), conversation.isGroupMode,
                  conversation.activeGroupMembers.contains(where: { $0.id == memberID && $0.target.id == target.id }),
                  ConversationTree.reviewSnapshot(in: conversation).filter({ $0.id != replyMsg.id }) == reviewedPrior else {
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

        if !explicitQueue.isEmpty {
            return (true, explicitQueue.removeFirst())
        }
        if let alt = activeMembers.first(where: { !spokenMemberIDs.contains($0.id) && $0.id != step.member.id }) {
            spokenMemberIDs.insert(step.member.id)
            return (true, (alt, step.intent, false))
        }
        return (true, nil)
    }
}
