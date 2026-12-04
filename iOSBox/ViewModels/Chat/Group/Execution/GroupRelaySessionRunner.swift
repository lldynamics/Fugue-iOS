import Foundation
import FugueCore
import SwiftData

/// Stateful relay session engine managing pre-flight evidence loading, multi-speaker turn looping,
/// error/pass handoff, dynamic next-speaker routing, and post-session lifecycle jobs.
@MainActor
final class GroupRelaySessionRunner {
    let sessionStore: ConversationSessionStore
    let mutator: ConversationMutator
    let turnRunner: GroupTurnRunner
    let bubbleEmitter: GroupBubbleEmitter
    let jobs: PostTurnJobCoordinator
    let friendMemoryStore: FriendMemoryStore
    let search: @Sendable (String) async throws -> SearchEvidence
    let liveActivity: LiveActivityCoordinator
    let interTurnDelay: Duration

    init(
        sessionStore: ConversationSessionStore,
        mutator: ConversationMutator,
        slotRunner: SlotStreamRunner,
        jobs: PostTurnJobCoordinator,
        friendMemoryStore: FriendMemoryStore = .shared,
        search: @escaping @Sendable (String) async throws -> SearchEvidence,
        liveActivity: LiveActivityCoordinator = .shared,
        bubbleEmitter: GroupBubbleEmitter = GroupBubbleEmitter(),
        interTurnDelay: Duration = .milliseconds(160)
    ) {
        self.sessionStore = sessionStore
        self.mutator = mutator
        self.turnRunner = GroupTurnRunner(slotRunner: slotRunner, friendMemoryStore: friendMemoryStore)
        self.bubbleEmitter = bubbleEmitter
        self.jobs = jobs
        self.friendMemoryStore = friendMemoryStore
        self.search = search
        self.liveActivity = liveActivity
        self.interTurnDelay = interTurnDelay
    }

    func launch(
        mode: GroupSessionRunMode,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        selectedMemoryIDs: Set<UUID>? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil,
        approvedConnections: [String: String]? = nil
    ) {
        let convID = conversation.id
        let settings = conversation.assistanceSettings
        let limits = conversation.readingChapterLimits
        let originalTargets = conversation.activeGroupMembers.compactMap { AssistancePolicy.resolve($0.target, providers: providers) }
        let connections = approvedConnections ?? GroupConnectionSnapshot.snapshot(for: originalTargets, providers: providers)
        let recipientChecks = Dictionary(originalTargets.compactMap { target -> (String, @MainActor @Sendable () throws -> Void)? in
            guard let provider = providers.first(where: { $0.id == target.providerID }),
                  let original = connections[target.id],
                  original == AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider) else { return nil }
            return (target.id, provider.transmissionCheck(for: target.modelID))
        }, uniquingKeysWith: { first, _ in first })
        let backgroundRecipients = automaticAIPlan ?? SendTargetPlanner.automaticAIRecipientPlan(
            in: conversation,
            providers: providers,
            answerTargets: conversation.activeGroupMembers.map(\.target),
            memoryStore: friendMemoryStore
        )

        sessionStore.startGeneration(for: convID, context: context) { [weak self] token in
            guard let self else { return }
            await self.runSession(
                token: token,
                mode: mode,
                settings: settings,
                limits: limits,
                recipientChecks: recipientChecks,
                backgroundRecipients: backgroundRecipients,
                selectedMemoryIDs: selectedMemoryIDs,
                conversation: conversation,
                providers: providers,
                context: context
            )
        }
    }

    // MARK: - Session Execution Pipeline

    private func runSession(
        token: UUID,
        mode: GroupSessionRunMode,
        settings: AssistanceSettings,
        limits: [UUID: Int],
        recipientChecks: [String: @MainActor @Sendable () throws -> Void],
        backgroundRecipients: AutomaticAIRecipientPlan,
        selectedMemoryIDs: Set<UUID>?,
        conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) async {
        let convID = conversation.id
        var speakingMode = settings.groupSpeakingMode
        let openingAction: GroupOpeningAction
        let prior: [ChatMessage]
        switch mode {
        case .afterUserMessage(let msg, let history, _, _, _, _, let mentions, let only):
            if only { speakingMode = .mentionOnly }
            openingAction = .question(msg.content, mentions)
            prior = history
        case .followUp(let action):
            openingAction = .followUp(action)
            prior = ConversationTree.activeMessages(in: conversation)
        }

        guard let opening = GroupSpeakerScheduler.groupOpening(
            openingAction,
            in: conversation,
            providers: providers,
            prior: prior,
            speakingMode: speakingMode
        ) else {
            sessionStore.finishGeneration(conversationID: convID, token: token, statuses: [.blocked], liveActivity: liveActivity)
            return
        }
        let activeMembers = opening.roster
        let targetByMemberID = Dictionary(activeMembers.map { ($0.id, $0.target) }, uniquingKeysWith: { first, _ in first })

        let sourceOptions: AssistanceMetadata?
        switch mode {
        case .afterUserMessage(let question, _, _, _, _, _, _, _):
            sourceOptions = question.assistanceMetadata
        default:
            var options = GroupSpeakerScheduler.groupTurnOptions(in: ConversationTree.activeMessages(in: conversation))
            if let selectedMemoryIDs {
                options.selectedMemoryIDs = selectedMemoryIDs
                options.omittedMemory = options.omittedMemory || selectedMemoryIDs.isEmpty
            }
            sourceOptions = options
        }

        let omitKnowledge = sourceOptions?.omittedKnowledge ?? false
        let kbVolumeIDs = omitKnowledge ? [] : settings.knowledgeVolumeIDs
        let knowledgeEvidence = await TurnEvidenceLoader.loadKnowledgeForGroup(
            volumeIDs: kbVolumeIDs,
            limits: limits,
            conversation: conversation,
            context: context
        )

        liveActivity.start(
            conversationID: convID,
            chatTitle: conversation.title,
            modeBadge: String(localized: "圆桌群聊"),
            speakerOrModel: activeMembers.first?.displayLabel ?? "AI",
            phaseText: String(localized: "群成员正在接力讨论…"),
            totalTurns: max(1, settings.groupMaxRelayTurns)
        )

        let omitMemory: Bool
        let memoryInfo: (systemPrompt: String, count: Int)
        var searchEvidence: SearchEvidence?
        var requestedSearchQuery: String?
        var expectedTitleForAutoGenerate: AutoTitleApproval?

        switch mode {
        case .afterUserMessage(let userMsg, _, let sq, let omit, let mem, let expectedTitle, _, _):
            omitMemory = omit
            memoryInfo = mem
            requestedSearchQuery = sq
            expectedTitleForAutoGenerate = speakingMode == .mentionOnly ? nil : expectedTitle

            if let sq {
                let searchResult = await TurnEvidenceLoader.loadPreFlightWebSearch(
                    query: sq,
                    conversationID: convID,
                    messageID: userMsg.id,
                    context: context,
                    search: search
                )
                switch searchResult {
                case .succeeded(let ev):
                    searchEvidence = ev
                case .failed(let errorText, let status):
                    turnRunner.appendPreFlightSearchErrorBubble(
                        errorText: errorText,
                        query: sq,
                        userMessage: userMsg,
                        leadMember: activeMembers.first,
                        leadTarget: activeMembers.first.flatMap { targetByMemberID[$0.id] },
                        omitMemory: omit,
                        omitKnowledge: omitKnowledge,
                        selectedMemoryIDs: sourceOptions?.selectedMemoryIDs,
                        conversation: conversation,
                        context: context
                    )
                    sessionStore.finishGeneration(conversationID: convID, token: token, statuses: [status], liveActivity: liveActivity)
                    return
                }
            }

        case .followUp:
            omitMemory = sourceOptions?.omittedMemory ?? false
            memoryInfo = PromptAssembler.prepareMemory(
                conversation: conversation,
                omitMemory: omitMemory,
                selectedIDs: sourceOptions?.selectedMemoryIDs,
                topic: PromptAssembler.bookQuestion(in: ConversationTree.activeMessages(in: conversation)),
                context: context
            )
        }

        if Task.isCancelled || !ChatExecutionUtilities.isAlive(conversation) {
            sessionStore.finishGeneration(conversationID: convID, token: token, statuses: [.cancelled], liveActivity: liveActivity)
            return
        }

        let englishPreferred = PromptLanguageDetector.prefersEnglish(in: ConversationTree.activeMessages(in: conversation))
        let turnContext = GroupTurnRunner.TurnContext(
            settings: settings,
            activeMembers: activeMembers,
            memoryInfo: memoryInfo,
            omitMemory: omitMemory,
            omitKnowledge: omitKnowledge,
            selectedMemoryIDs: sourceOptions?.selectedMemoryIDs,
            requestedSearchQuery: requestedSearchQuery,
            searchEvidence: searchEvidence,
            knowledgeEvidence: knowledgeEvidence,
            kbVolumeIDs: kbVolumeIDs,
            chapterLimits: limits,
            englishPreferred: englishPreferred,
            recipientChecks: recipientChecks
        )

        var explicitQueue = opening.steps
        let maxRelayTurns = opening.maxTurns
        let dynamicSmartRelay = opening.dynamic

        var turnsCompleted = 0
        var turnOutcomes: [RequestStatus] = []
        var spokenMemberIDs = Set<UUID>()
        var roundMessages: [ChatMessage] = []
        var nextStep: GroupOpening.Step? = explicitQueue.isEmpty ? nil : explicitQueue.removeFirst()

        while var step = nextStep, turnsCompleted < maxRelayTurns {
            if Task.isCancelled || !ChatExecutionUtilities.isAlive(conversation) { break }
            guard let target = targetByMemberID[step.member.id], conversation.isGroupMode,
                  let current = conversation.activeGroupMembers.first(where: { $0.id == step.member.id && $0.target.id == target.id }) else {
                nextStep = explicitQueue.isEmpty ? nil : explicitQueue.removeFirst()
                continue
            }
            step.member = current

            let speakerLabel = "\(step.member.avatarEmoji) \(step.member.displayLabel)"
            sessionStore.setActiveGroupSpeaker(speakerLabel, for: convID)
            liveActivity.update(
                conversationID: convID,
                speakerOrModel: speakerLabel,
                phaseText: String(localized: "正在发言…"),
                completedTurns: turnOutcomes.filter { $0 == .succeeded }.count,
                totalTurns: maxRelayTurns,
                force: true
            )

            let executed = await turnRunner.executeStep(
                step,
                target: target,
                turnsCompleted: turnsCompleted,
                turnContext: turnContext,
                conversation: conversation,
                providers: providers,
                context: context
            )
            if Task.isCancelled || !ChatExecutionUtilities.isAlive(conversation) { break }

            let passResult = turnRunner.retractPassedReplyIfAllowed(
                replyMsg: executed.replyMessage,
                step: step,
                directive: executed.directive,
                turnsCompleted: turnsCompleted,
                activeMembers: activeMembers,
                explicitQueue: &explicitQueue,
                spokenMemberIDs: &spokenMemberIDs,
                conversation: conversation,
                context: context
            )
            if passResult.passed {
                nextStep = passResult.nextStep
                continue
            }

            let replyMsg = executed.replyMessage
            guard ChatExecutionUtilities.isAlive(replyMsg) else { break }

            turnOutcomes.append(ChatExecutionUtilities.outcomeStatus(of: replyMsg))
            let fullTextForRouting = await bubbleEmitter.finalizeAndEmit(
                replyMsg: replyMsg,
                step: step,
                target: target,
                directive: executed.directive,
                settings: settings,
                activeMembers: activeMembers,
                priorActive: executed.priorActive,
                shouldUseTree: executed.shouldUseTree,
                conversation: conversation,
                context: context,
                roundMessages: &roundMessages
            )

            spokenMemberIDs.insert(step.member.id)
            try? context.save()

            if replyMsg.errorMessage != nil {
                nextStep = nextStepAfterError(
                    failedStep: step,
                    activeMembers: activeMembers,
                    spokenMemberIDs: spokenMemberIDs,
                    dynamicSmartRelay: dynamicSmartRelay,
                    explicitQueue: &explicitQueue
                )
                continue
            }

            turnsCompleted += 1
            nextStep = nextStepAfterSuccess(
                completedStep: step,
                visibleReply: fullTextForRouting,
                directive: executed.directive,
                activeMembers: activeMembers,
                spokenMemberIDs: spokenMemberIDs,
                turnsCompleted: turnsCompleted,
                maxRelayTurns: maxRelayTurns,
                dynamicSmartRelay: dynamicSmartRelay,
                speakingMode: settings.groupSpeakingMode,
                explicitQueue: &explicitQueue
            )

            if nextStep != nil && !Task.isCancelled && interTurnDelay > .zero {
                try? await Task.sleep(for: interTurnDelay)
            }
        }

        finishSession(
            convID: convID,
            token: token,
            turnOutcomes: turnOutcomes,
            roundMessages: roundMessages,
            expectedTitleForAutoGenerate: expectedTitleForAutoGenerate,
            backgroundRecipients: backgroundRecipients,
            conversation: conversation,
            providers: providers,
            context: context
        )
    }

    private func nextStepAfterError(
        failedStep: GroupOpening.Step,
        activeMembers: [GroupMember],
        spokenMemberIDs: Set<UUID>,
        dynamicSmartRelay: Bool,
        explicitQueue: inout [GroupOpening.Step]
    ) -> GroupOpening.Step? {
        if !explicitQueue.isEmpty {
            return explicitQueue.removeFirst()
        }
        if dynamicSmartRelay {
            let remaining = activeMembers.filter { !spokenMemberIDs.contains($0.id) }
            return remaining.first.map { ($0, failedStep.intent, true) }
        }
        return nil
    }

    private func nextStepAfterSuccess(
        completedStep: GroupOpening.Step,
        visibleReply: String,
        directive: GroupTurnDirective,
        activeMembers: [GroupMember],
        spokenMemberIDs: Set<UUID>,
        turnsCompleted: Int,
        maxRelayTurns: Int,
        dynamicSmartRelay: Bool,
        speakingMode: GroupSpeakingMode,
        explicitQueue: inout [GroupOpening.Step]
    ) -> GroupOpening.Step? {
        if directive.asksHost {
            return nil
        }
        if !explicitQueue.isEmpty {
            return explicitQueue.removeFirst()
        }
        if dynamicSmartRelay,
           let selected = GroupSpeakerScheduler.selectNextRelaySpeaker(
               after: completedStep.member,
               visibleReply: visibleReply,
               directive: directive,
               activeMembers: activeMembers,
               spokenMemberIDs: spokenMemberIDs,
               turnsCompleted: turnsCompleted,
               maxRelayTurns: maxRelayTurns,
               speakingMode: speakingMode
           ) {
            return (selected.member, selected.intent, true)
        }
        return nil
    }

    private func finishSession(
        convID: UUID,
        token: UUID,
        turnOutcomes: [RequestStatus],
        roundMessages: [ChatMessage],
        expectedTitleForAutoGenerate: AutoTitleApproval?,
        backgroundRecipients: AutomaticAIRecipientPlan,
        conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) {
        if ChatExecutionUtilities.isAlive(conversation) {
            mutator.finishTurnLifecycle(conversation: conversation, context: context)
        }
        sessionStore.finishGeneration(conversationID: convID, token: token, statuses: turnOutcomes, liveActivity: liveActivity)

        guard !Task.isCancelled else { return }
        if let expectedTitle = expectedTitleForAutoGenerate, ChatExecutionUtilities.isAlive(conversation) {
            jobs.scheduleAutoTitleGeneration(
                for: conversation,
                providers: providers,
                context: context,
                expectedUnchangedTitle: expectedTitle
            )
        }
        if ChatExecutionUtilities.isAlive(conversation) {
            let spokenIDs = Set(roundMessages.compactMap { $0.assistanceMetadata.groupMemberID })
            let spokenKeys = Set(
                conversation.groupMembers
                    .filter { spokenIDs.contains($0.id) }
                    .compactMap { FriendMemorySubject.from(member: $0)?.friendKey }
            )
            if !spokenKeys.isEmpty {
                jobs.scheduleFriendMemoryExtractionIfNeeded(
                    for: conversation,
                    speakerKeysFilter: spokenKeys,
                    providers: providers,
                    context: context,
                    automaticAIPlan: backgroundRecipients
                )
            }
        }
    }
}
