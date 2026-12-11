import Foundation
import FugueCore
import SwiftData

/// Slim entry coordinator mounted at `ChatRuntime.groups`, orchestrating group message entry,
/// host barge-in, follow-up actions (continue / vote / summary), opening estimation, and
/// delegating relay execution to `GroupRelaySessionRunner`.
@MainActor
final class GroupRelayCoordinator {
    let sessionStore: ConversationSessionStore
    let mutator: ConversationMutator
    let slotRunner: SlotStreamRunner
    let jobs: PostTurnJobCoordinator
    let friendMemoryStore: FriendMemoryStore
    let search: @Sendable (String) async throws -> SearchEvidence
    let liveActivity: LiveActivityCoordinator
    let sessionRunner: GroupRelaySessionRunner
    let allowsLegacyExecution: Bool

    var onStopAndWait: (@MainActor (UUID) async -> Void)?

    init(
        sessionStore: ConversationSessionStore,
        mutator: ConversationMutator,
        slotRunner: SlotStreamRunner,
        jobs: PostTurnJobCoordinator,
        friendMemoryStore: FriendMemoryStore = .shared,
        search: @escaping @Sendable (String) async throws -> SearchEvidence,
        liveActivity: LiveActivityCoordinator = .shared,
        allowsLegacyExecution: Bool
    ) {
        self.sessionStore = sessionStore
        self.mutator = mutator
        self.slotRunner = slotRunner
        self.jobs = jobs
        self.friendMemoryStore = friendMemoryStore
        self.search = search
        self.liveActivity = liveActivity
        self.allowsLegacyExecution = allowsLegacyExecution
        self.sessionRunner = GroupRelaySessionRunner(
            sessionStore: sessionStore,
            mutator: mutator,
            slotRunner: slotRunner,
            jobs: jobs,
            friendMemoryStore: friendMemoryStore,
            search: search,
            liveActivity: liveActivity
        )
    }

    // MARK: - Planning & Estimation Surface

    func groupOpening(
        _ action: GroupOpeningAction,
        in conversation: Conversation,
        providers: [ProviderConfig],
        prior: [ChatMessage],
        speakingMode: GroupSpeakingMode
    ) -> GroupOpening? {
        GroupSpeakerScheduler.groupOpening(
            action,
            in: conversation,
            providers: providers,
            prior: prior,
            speakingMode: speakingMode
        )
    }

    func groupTurnOptions(in active: [ChatMessage]) -> AssistanceMetadata {
        GroupSpeakerScheduler.groupTurnOptions(in: active)
    }

    func groupSummarizer(
        _ preferred: GroupMember?,
        in conversation: Conversation,
        providers: [ProviderConfig]
    ) -> (member: GroupMember, target: ResolvedModelTarget)? {
        GroupSpeakerScheduler.groupSummarizer(preferred, in: conversation, providers: providers)
    }

    func groupPrompt(
        step: GroupOpening.Step,
        priorActive: [ChatMessage],
        conversation: Conversation,
        activeMembers: [GroupMember],
        baseSystemPrompt: String,
        omitMemory: Bool,
        englishPreferred: Bool,
        allowPass: Bool,
        searchEvidence: SearchEvidence? = nil,
        knowledgeEvidence: KnowledgeEvidence? = nil,
        recordReferences: (([PersonaExcerpt]) -> Void)? = nil
    ) -> (String, [LLMPromptMessage]) {
        GroupPromptBuilder.buildTurnPrompt(
            step: step,
            priorActive: priorActive,
            conversation: conversation,
            activeMembers: activeMembers,
            baseSystemPrompt: baseSystemPrompt,
            omitMemory: omitMemory,
            englishPreferred: englishPreferred,
            allowPass: allowPass,
            friendMemoryStore: friendMemoryStore,
            searchEvidence: searchEvidence,
            knowledgeEvidence: knowledgeEvidence,
            recordReferences: recordReferences
        )
    }

    func estimateGroupOpening(
        _ opening: GroupOpening,
        history: [ChatMessage],
        in conversation: Conversation,
        providers: [ProviderConfig],
        baseSystemPrompt: String,
        omitMemory: Bool
    ) -> [TokenEstimator.Estimate] {
        GroupPromptBuilder.estimateGroupOpening(
            opening,
            history: history,
            in: conversation,
            providers: providers,
            baseSystemPrompt: baseSystemPrompt,
            omitMemory: omitMemory,
            friendMemoryStore: friendMemoryStore
        )
    }

    // MARK: - Group Entry Actions

    @discardableResult
    func sendGroupMessage(
        text: String,
        attachments: [MessageAttachment],
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        kind: RequestKind = .answer,
        options: GenerationOptions = GenerationOptions(),
        editing original: ChatMessage? = nil,
        keepBranch: Bool = false
    ) -> SendOutcome {
        guard allowsLegacyExecution, conversation.isGroupMode else { return .noAvailableModel }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return .emptyInput }
        guard !sessionStore.isGenerating(in: conversation.id) else { return .busy }

        var validatedSearchQuery: String?
        if let rawSearch = options.searchQuery {
            let sq = rawSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            guard TavilySearchClient.validManualQuery(sq) else {
                return .invalidSearch
            }
            validatedSearchQuery = sq
        }

        guard let plan = SendTargetPlanner.sendTargets(
            text: text,
            attachments: attachments,
            in: conversation,
            providers: providers,
            kind: kind,
            override: options.overrideTarget,
            pickedMentions: options.pickedMentions
        ),
        options.authorizedGroupMentions == nil || (plan.mentionOnly && options.authorizedGroupMentions == plan.groupMentions) else {
            return .noAvailableModel
        }

        let turn: ConversationMutator.AppendedUserTurn
        switch mutator.appendUserTurn(
            trimmedText: trimmed,
            attachments: attachments,
            in: conversation,
            context: context,
            options: options,
            editing: original,
            keepBranch: keepBranch
        ) {
        case .success(let appended):
            turn = appended
        case .failure(let outcome):
            return outcome
        }

        let titleSnapshotForAutoGen = AutoTitleWorker.approvedAutoTitle(
            for: conversation,
            providers: providers,
            answerTargets: plan.candidates.flatMap { $0 },
            plan: options.automaticAIPlan
        )

        let memoryInfo = PromptAssembler.prepareMemory(
            conversation: conversation,
            omitMemory: options.omitMemory,
            selectedIDs: options.selectedMemoryIDs,
            topic: trimmed,
            context: context
        )

        if turn.shouldUseTree {
            conversation.activeLeafMessageID = turn.userMessage.id
        }
        conversation.recomputeSummary()
        guard mutator.saveNewTurn(in: context) else { return .saveFailed }

        let shouldAutoTitle = kind == .answer && !plan.mentionOnly
            && conversation.assistanceSettings.autoGenerateTitle
            && turn.isFirstUserTurnOnBranch
        launchGroupRelaySession(
            mode: .afterUserMessage(
                userMessage: turn.userMessage,
                priorMessages: turn.priorBranchMessages,
                searchQuery: validatedSearchQuery,
                omitMemory: options.omitMemory,
                memoryInfo: memoryInfo,
                expectedTitleForAutoGenerate: shouldAutoTitle ? titleSnapshotForAutoGen : nil,
                mentions: plan.groupMentions,
                mentionOnly: plan.mentionOnly,
                personalMemory: PersonalMemoryExtraction(message: turn.userMessage, conversation: conversation, kind: kind,
                    answerTargets: plan.candidates.flatMap { $0 }, providers: providers, plan: options.automaticAIPlan)
            ),
            in: conversation,
            providers: providers,
            context: context,
            automaticAIPlan: options.automaticAIPlan,
            approvedConnections: options.approvedGroupConnections,
            approvedSearchDestination: options.approvedSearchDestination,
            searchDestinationWasReviewed: options.searchDestinationWasReviewed
        )
        return .sent
    }

    /// Interrupts any ongoing group discussion immediately, keeps already-spoken bubbles clean,
    /// removes any unstarted placeholder bubble, and starts a fresh discussion round on the host's new message.
    @discardableResult
    func bargeInGroupMessage(
        text: String,
        attachments: [MessageAttachment],
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        options: GenerationOptions = GenerationOptions()
    ) async -> SendOutcome {
        guard allowsLegacyExecution else { return .noAvailableModel }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return .emptyInput }

        if sessionStore.isGenerating(in: conversation.id) {
            if let onStopAndWait {
                await onStopAndWait(conversation.id)
            } else {
                await sessionStore.stopGenerationAndWait(for: conversation.id)
            }
            guard !sessionStore.isGenerating(in: conversation.id) else { return .busy }
            guard !mutator.hasUnsavedTurn(in: conversation.id) else { return .saveFailed }
            mutator.cleanupInterruptedGroupTail(in: conversation, context: context)
        }

        return sendGroupMessage(
            text: text,
            attachments: attachments,
            in: conversation,
            providers: providers,
            context: context,
            kind: .answer,
            options: options
        )
    }

    @discardableResult
    func continueGroupDiscussion(
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        selectedMemoryIDs: Set<UUID>? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil
    ) -> SendOutcome {
        runGroupFollowUp(in: conversation, providers: providers, context: context, selectedMemoryIDs: selectedMemoryIDs, automaticAIPlan: automaticAIPlan) {
            guard SendTargetPlanner.sendTargets(text: "", attachments: [], in: conversation, providers: providers, forGroupAction: true) != nil else { return nil }
            return .continueDiscussion
        }
    }

    @discardableResult
    func startGroupVote(
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        selectedMemoryIDs: Set<UUID>? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil
    ) -> SendOutcome {
        runGroupFollowUp(in: conversation, providers: providers, context: context, selectedMemoryIDs: selectedMemoryIDs, automaticAIPlan: automaticAIPlan) {
            guard SendTargetPlanner.sendTargets(text: "", attachments: [], in: conversation, providers: providers, forGroupAction: true) != nil else { return nil }
            return .vote
        }
    }

    @discardableResult
    func summarizeGroupDiscussion(
        by member: GroupMember? = nil,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        selectedMemoryIDs: Set<UUID>? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil
    ) -> SendOutcome {
        runGroupFollowUp(in: conversation, providers: providers, context: context, selectedMemoryIDs: selectedMemoryIDs, automaticAIPlan: automaticAIPlan) {
            guard let chosen = groupSummarizer(member, in: conversation, providers: providers)?.member else { return nil }
            return .summary(chosen)
        }
    }

    private func runGroupFollowUp(
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        selectedMemoryIDs: Set<UUID>?,
        automaticAIPlan: AutomaticAIRecipientPlan?,
        resolveAction: () -> GroupFollowUp?
    ) -> SendOutcome {
        guard allowsLegacyExecution, conversation.isGroupMode else { return .noAvailableModel }
        guard !sessionStore.isGenerating(in: conversation.id) else { return .busy }
        guard !mutator.hasUnsavedTurn(in: conversation.id), PersistenceController.canCommitUserData(in: context) else { return .saveFailed }
        guard let action = resolveAction() else { return .noAvailableModel }
        let previousOptions = groupTurnOptions(in: ConversationTree.activeMessages(in: conversation))
        if let text = action.hostMessage,
           !mutator.appendHostGroupActionMessage(text, previousOptions: previousOptions, in: conversation, context: context) {
            return .saveFailed
        }
        launchGroupRelaySession(
            mode: .followUp(action),
            in: conversation,
            providers: providers,
            context: context,
            selectedMemoryIDs: selectedMemoryIDs,
            automaticAIPlan: automaticAIPlan
        )
        return .sent
    }

    func launchGroupRelaySession(
        mode: GroupSessionRunMode,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        selectedMemoryIDs: Set<UUID>? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil,
        approvedConnections: [String: String]? = nil,
        approvedSearchDestination: WebSearchDestination? = nil,
        searchDestinationWasReviewed: Bool = false
    ) {
        guard allowsLegacyExecution else { return }
        sessionRunner.launch(
            mode: mode,
            in: conversation,
            providers: providers,
            context: context,
            selectedMemoryIDs: selectedMemoryIDs,
            automaticAIPlan: automaticAIPlan,
            approvedConnections: approvedConnections,
            approvedSearchDestination: approvedSearchDestination,
            searchDestinationWasReviewed: searchDestinationWasReviewed
        )
    }
}
