import Foundation
import FugueCore
import SwiftData

/// Coordinates group-discussion planning, relay execution, host barge-in,
/// continuation, voting, and discussion summarization.
@MainActor
final class GroupRelayCoordinator {
    let sessionStore: ConversationSessionStore
    let mutator: ConversationMutator
    let slotRunner: SlotStreamRunner
    let jobs: PostTurnJobCoordinator
    let friendMemoryStore: FriendMemoryStore
    let search: @Sendable (String) async throws -> SearchEvidence
    let liveActivity: LiveActivityCoordinator

    var onStopAndWait: (@MainActor (UUID) async -> Void)?

    init(
        sessionStore: ConversationSessionStore,
        mutator: ConversationMutator,
        slotRunner: SlotStreamRunner,
        jobs: PostTurnJobCoordinator,
        friendMemoryStore: FriendMemoryStore = .shared,
        search: @escaping @Sendable (String) async throws -> SearchEvidence,
        liveActivity: LiveActivityCoordinator = .shared
    ) {
        self.sessionStore = sessionStore
        self.mutator = mutator
        self.slotRunner = slotRunner
        self.jobs = jobs
        self.friendMemoryStore = friendMemoryStore
        self.search = search
        self.liveActivity = liveActivity
    }

    func groupOpening(
        _ action: GroupOpeningAction,
        in conversation: Conversation,
        providers: [ProviderConfig],
        prior: [ChatMessage],
        speakingMode: GroupSpeakingMode
    ) -> GroupOpening? {
        var roster = conversation.activeGroupMembers.compactMap { member -> GroupMember? in
            guard let target = AssistancePolicy.resolve(member.target, providers: providers) else { return nil }
            var resolved = member
            resolved.target = target
            return resolved
        }
        let limit = conversation.assistanceSettings.groupMaxRelayTurns
        switch action {
        case .question(let text, let requested):
            let mentions = requested.map { selection in
                GroupDiscussionCoordinator.MentionParseResult(mentionsAll: selection.mentionsAll, members: selection.members.compactMap { selected in
                    roster.first { $0.id == selected.id && $0.target.id == selected.target.id }
                })
            }
            if speakingMode == .mentionOnly, let mentions { roster = roster.filter { mentions.members.contains($0) } }
            let planned = GroupDiscussionCoordinator.selectInitialPlan(
                userText: text,
                activeMembers: roster,
                speakingMode: speakingMode,
                maxRelayTurns: limit,
                priorMessages: prior,
                resolvedMentions: mentions
            )
            guard !planned.isEmpty else { return nil }
            let explicit = planned.contains(where: \.explicitMention)
            let dynamic = speakingMode == .smartRelay
            let steps = dynamic && !explicit ? Array(planned.prefix(1)) : planned
            let maximum = GroupDiscussionCoordinator.maximumTurnsForUserMessage(
                speakingMode: speakingMode,
                plannedCount: planned.count,
                explicitMentions: explicit,
                activeCount: roster.count,
                configuredLimit: limit
            )
            return GroupOpening(
                roster: roster,
                steps: steps.map { ($0.member, $0.intent, !dynamic && !explicit) },
                maxTurns: maximum,
                dynamic: dynamic
            )

        case .followUp(let action):
            guard !roster.isEmpty else { return nil }
            switch action {
            case .continueDiscussion:
                let last = prior.last(where: { $0.role == .assistant })?.assistanceMetadata.groupMemberID
                let index = roster.firstIndex { $0.id == last }.map { ($0 + 1) % roster.count } ?? 0
                let dynamic = speakingMode != .mentionOnly
                let maximum = dynamic ? min(max(limit, 2), max(roster.count, 2)) : 1
                return GroupOpening(roster: roster, steps: [(roster[index], .rebuttal, false)], maxTurns: maximum, dynamic: dynamic)
            case .vote:
                return GroupOpening(roster: roster, steps: roster.map { ($0, .vote, false) }, maxTurns: roster.count, dynamic: false)
            case .summary(let preferred):
                guard let chosen = roster.first(where: { $0.id == preferred.id && $0.target.id == preferred.target.id }) else { return nil }
                return GroupOpening(roster: roster, steps: [(chosen, .summarize, false)], maxTurns: 1, dynamic: false)
            }
        }
    }

    func groupTurnOptions(in active: [ChatMessage]) -> AssistanceMetadata {
        guard let lastUser = active.lastIndex(where: { $0.role == .user }) else { return AssistanceMetadata() }
        var original = active[lastUser].assistanceMetadata
        let answers = active[lastUser...].filter { $0.role == .assistant }.map(\.assistanceMetadata)
        original.selectedMemoryIDs = original.selectedMemoryIDs ?? answers.compactMap(\.selectedMemoryIDs).first
        original.omittedMemory = original.omittedMemory || answers.contains(where: \.omittedMemory)
        original.omittedKnowledge = original.omittedKnowledge || answers.contains(where: \.omittedKnowledge)
        return original
    }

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
        guard conversation.isGroupMode else { return .noAvailableModel }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return .emptyInput }
        guard !sessionStore.isGenerating(in: conversation.id) else { return .busy }

        var validatedSearchQuery: String?
        if let rawSearch = options.searchQuery {
            let sq = rawSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sq.isEmpty, sq.count <= TavilySearchClient.maximumQueryCharacters else {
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
                mentionOnly: plan.mentionOnly
            ),
            in: conversation,
            providers: providers,
            context: context,
            automaticAIPlan: options.automaticAIPlan,
            approvedConnections: options.approvedGroupConnections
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
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return .emptyInput }

        if sessionStore.isGenerating(in: conversation.id) {
            if let onStopAndWait {
                await onStopAndWait(conversation.id)
            } else {
                await sessionStore.stopGenerationAndWait(for: conversation.id)
            }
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
        guard conversation.isGroupMode else { return .noAvailableModel }
        guard !sessionStore.isGenerating(in: conversation.id) else { return .busy }
        guard PersistenceController.canCommitUserData(in: context) else { return .saveFailed }
        guard SendTargetPlanner.sendTargets(text: "", attachments: [], in: conversation, providers: providers, forGroupAction: true) != nil else {
            return .noAvailableModel
        }
        launchGroupRelaySession(
            mode: .followUp(.continueDiscussion),
            in: conversation,
            providers: providers,
            context: context,
            selectedMemoryIDs: selectedMemoryIDs,
            automaticAIPlan: automaticAIPlan
        )
        return .sent
    }

    @discardableResult
    func startGroupVote(
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        selectedMemoryIDs: Set<UUID>? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil
    ) -> SendOutcome {
        guard conversation.isGroupMode else { return .noAvailableModel }
        guard !sessionStore.isGenerating(in: conversation.id) else { return .busy }
        guard PersistenceController.canCommitUserData(in: context) else { return .saveFailed }
        guard SendTargetPlanner.sendTargets(text: "", attachments: [], in: conversation, providers: providers, forGroupAction: true) != nil else {
            return .noAvailableModel
        }
        let action = GroupFollowUp.vote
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

    @discardableResult
    func summarizeGroupDiscussion(
        by member: GroupMember? = nil,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        selectedMemoryIDs: Set<UUID>? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil
    ) -> SendOutcome {
        guard conversation.isGroupMode else { return .noAvailableModel }
        guard !sessionStore.isGenerating(in: conversation.id) else { return .busy }
        guard PersistenceController.canCommitUserData(in: context) else { return .saveFailed }
        guard let chosen = groupSummarizer(member, in: conversation, providers: providers)?.member else {
            return .noAvailableModel
        }
        let action = GroupFollowUp.summary(chosen)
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

    func groupSummarizer(
        _ preferred: GroupMember?,
        in conversation: Conversation,
        providers: [ProviderConfig]
    ) -> (member: GroupMember, target: ResolvedModelTarget)? {
        let candidates = conversation.activeGroupMembers.reversed()
        for member in candidates {
            if let preferred, preferred.id != member.id || preferred.target.id != member.target.id { continue }
            if let target = AssistancePolicy.resolve(member.target, providers: providers),
               providers.contains(where: { $0.id == target.providerID && $0.hasConfiguredChatAPI }) {
                return (member, target)
            }
        }
        return nil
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
        let limits = conversation.readingChapterLimits
        let trailingCue: String?
        switch step.intent {
        case .vote:
            trailingCue = englishPreferred
                ? "[State your explicit vote now (Agree / Disagree / Neutral) and briefly explain why]"
                : "[请现在亮出你的表决态度（赞成 / 反对 / 中立）并简述理由]"
        case .summarize:
            trailingCue = englishPreferred
                ? "[Synthesize and output the key consensus, disagreements, and next steps from the discussion now]"
                : "[请现在梳理并输出本轮群讨论纪要]"
        default:
            trailingCue = nil
        }

        var memberHistory = GroupDiscussionCoordinator.buildPromptHistory(
            messages: priorActive,
            for: step.member,
            limit: conversation.contextMessageLimit,
            trailingCueIfNeeded: trailingCue,
            preferEnglish: englishPreferred,
            recordReferences: recordReferences
        )
        if let searchEvidence, let lastIdx = memberHistory.indices.last {
            let oldLast = memberHistory[lastIdx]
            memberHistory[lastIdx] = LLMPromptMessage(
                role: oldLast.role,
                content: oldLast.content + "\n\n" + searchEvidence.prompt,
                attachments: oldLast.attachments
            )
        }
        if let knowledgeEvidence, !knowledgeEvidence.passages.isEmpty, let lastIdx = memberHistory.indices.last {
            let oldLast = memberHistory[lastIdx]
            memberHistory[lastIdx] = LLMPromptMessage(
                role: oldLast.role,
                content: oldLast.content + "\n\n" + knowledgeEvidence.promptText(),
                attachments: oldLast.attachments
            )
        }

        let friendMemoryPrompt: String? = {
            guard !omitMemory,
                  step.intent != .summarize,
                  let subject = FriendMemorySubject.from(member: step.member),
                  let prompt = friendMemoryStore.promptBlock(for: subject, preferEnglish: englishPreferred) else {
                return nil
            }
            return prompt.text
        }()
        let roomSpoilerPrompt: String? = {
            guard step.member.bookFriend == nil, !limits.isEmpty else { return nil }
            let minChapter = limits.values.min() ?? 0
            return englishPreferred
                ? "[Reading progress boundary: the host has read up to section \(minChapter + 1). Do not reveal or speculate about later plot twists or unmentioned future events.]"
                : "【防剧透边界】群主当前仅读至第 \(minChapter + 1) 节，讨论时严禁剧透或提及后续章节未发生的情节。"
        }()
        let combinedBaseSystemPrompt = [baseSystemPrompt, friendMemoryPrompt, roomSpoilerPrompt]
            .compactMap { $0 }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        let systemPrompt = GroupDiscussionCoordinator.buildSystemPrompt(
            for: step.member,
            activeMembers: activeMembers,
            speechStyle: conversation.assistanceSettings.groupSpeechStyle,
            intent: step.intent,
            baseSystemPrompt: combinedBaseSystemPrompt,
            allowPass: allowPass,
            preferEnglish: englishPreferred
        )
        return (systemPrompt, memberHistory)
    }

    func estimateGroupOpening(
        _ opening: GroupOpening,
        history: [ChatMessage],
        in conversation: Conversation,
        providers: [ProviderConfig],
        baseSystemPrompt: String,
        omitMemory: Bool
    ) -> [TokenEstimator.Estimate] {
        let english = GroupDiscussionCoordinator.prefersEnglishPrompts(in: history)
        return opening.steps.enumerated().map { index, step in
            let (system, messages) = groupPrompt(
                step: step,
                priorActive: history,
                conversation: conversation,
                activeMembers: opening.roster,
                baseSystemPrompt: baseSystemPrompt,
                omitMemory: omitMemory,
                englishPreferred: english,
                allowPass: step.allowPass || index > 0
            )
            let target = step.member.target
            let systemTokens = TokenEstimator.estimateTokens(for: PromptTemplateEngine.render(system, target: target))
            let tokens = messages.reduce(systemTokens) { total, message in
                total + TokenEstimator.estimateTokens(for: message.content, attachments: message.attachments, api: target.protocolType, role: message.role) + 4
            }
            return TokenEstimator.pricedEstimate(tokens: tokens, target: target, providers: providers)
        }
    }

    func launchGroupRelaySession(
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
            guard let opening = self.groupOpening(
                openingAction,
                in: conversation,
                providers: providers,
                prior: prior,
                speakingMode: speakingMode
            ) else {
                self.sessionStore.finishGeneration(conversationID: convID, token: token, statuses: [.blocked], liveActivity: self.liveActivity)
                return
            }
            let activeMembers = opening.roster
            let targetByMemberID = Dictionary(activeMembers.map { ($0.id, $0.target) }, uniquingKeysWith: { first, _ in first })

            let omitMemory: Bool
            let memoryInfo: (systemPrompt: String, count: Int)
            var searchEvidence: SearchEvidence?
            var knowledgeEvidence: KnowledgeEvidence?
            var requestedSearchQuery: String?
            var expectedTitleForAutoGenerate: AutoTitleApproval?

            let sourceOptions: AssistanceMetadata?
            switch mode {
            case .afterUserMessage(let question, _, _, _, _, _, _, _):
                sourceOptions = question.assistanceMetadata
            default:
                var options = self.groupTurnOptions(in: ConversationTree.activeMessages(in: conversation))
                if let selectedMemoryIDs {
                    options.selectedMemoryIDs = selectedMemoryIDs
                    options.omittedMemory = options.omittedMemory || selectedMemoryIDs.isEmpty
                }
                sourceOptions = options
            }
            let omitKnowledge = sourceOptions?.omittedKnowledge ?? false
            let kbVolumeIDs = omitKnowledge ? [] : settings.knowledgeVolumeIDs
            knowledgeEvidence = await TurnEvidenceLoader.loadKnowledgeForGroup(
                volumeIDs: kbVolumeIDs,
                limits: limits,
                conversation: conversation,
                context: context
            )

            self.liveActivity.start(
                conversationID: convID,
                chatTitle: conversation.title,
                modeBadge: String(localized: "圆桌群聊"),
                speakerOrModel: activeMembers.first?.displayLabel ?? "AI",
                phaseText: String(localized: "群成员正在接力讨论…"),
                totalTurns: max(1, settings.groupMaxRelayTurns)
            )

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
                        search: self.search
                    )
                    switch searchResult {
                    case .succeeded(let ev):
                        searchEvidence = ev
                    case .failed(let errorText, let status):
                        if ChatExecutionUtilities.isAlive(conversation),
                           let leadMember = activeMembers.first,
                           let leadTarget = targetByMemberID[leadMember.id] {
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
                            errMsg.parentMessageID = useTree ? userMsg.id : nil
                            var errMeta = AssistanceMetadata()
                            errMeta.groupMemberID = leadMember.id
                            errMeta.groupMemberName = leadMember.name
                            errMeta.isPersonaSimulation = leadMember.isSimulatedPersona
                            errMeta.groupMemberTitle = leadMember.title
                            errMeta.groupMemberEmoji = leadMember.avatarEmoji
                            errMeta.requestedSearchQuery = sq
                            errMeta.omittedMemory = omit && conversation.assistanceSettings.usePersonalMemory
                            errMeta.selectedMemoryIDs = sourceOptions?.selectedMemoryIDs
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
                        } else {
                            try? context.save()
                        }
                        self.sessionStore.finishGeneration(conversationID: convID, token: token, statuses: [status], liveActivity: self.liveActivity)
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
                self.sessionStore.finishGeneration(conversationID: convID, token: token, statuses: [.cancelled], liveActivity: self.liveActivity)
                return
            }

            var explicitQueue = opening.steps
            let maxRelayTurns = opening.maxTurns
            let dynamicSmartRelay = opening.dynamic

            var turnsCompleted = 0
            var turnOutcomes: [RequestStatus] = []
            var spokenMemberIDs = Set<UUID>()
            var roundMessages: [ChatMessage] = []
            var nextStep: (member: GroupMember, intent: GroupSpeechIntent, allowPass: Bool)? = explicitQueue.isEmpty ? nil : explicitQueue.removeFirst()
            let englishPreferred = GroupDiscussionCoordinator.prefersEnglishPrompts(in: ConversationTree.activeMessages(in: conversation))

            while var step = nextStep, turnsCompleted < maxRelayTurns {
                if Task.isCancelled || !ChatExecutionUtilities.isAlive(conversation) { break }
                guard let target = targetByMemberID[step.member.id], conversation.isGroupMode,
                      let current = conversation.activeGroupMembers.first(where: { $0.id == step.member.id && $0.target.id == target.id }) else {
                    nextStep = explicitQueue.isEmpty ? nil : explicitQueue.removeFirst()
                    continue
                }
                step.member = current

                let speakerLabel = "\(step.member.avatarEmoji) \(step.member.displayLabel)"
                self.sessionStore.setActiveGroupSpeaker(speakerLabel, for: convID)
                self.liveActivity.update(
                    conversationID: convID,
                    speakerOrModel: speakerLabel,
                    phaseText: String(localized: "正在发言…"),
                    completedTurns: turnOutcomes.filter { $0 == .succeeded }.count,
                    totalTurns: maxRelayTurns,
                    force: true
                )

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
                meta.selectedMemoryIDs = sourceOptions?.selectedMemoryIDs
                meta.omittedKnowledge = omitKnowledge
                meta.omittedMemory = omitMemory && settings.usePersonalMemory
                meta.memoryCount = memoryInfo.count
                if turnsCompleted == 0 {
                    meta.requestedSearchQuery = requestedSearchQuery
                    meta.search = searchEvidence
                    meta.knowledgeEvidence = knowledgeEvidence
                }
                replyMsg.assistanceMetadata = meta
                replyMsg.conversation = conversation
                conversation.messages.append(replyMsg)
                context.insert(replyMsg)
                if shouldUseTree {
                    conversation.activeLeafMessageID = replyMsg.id
                }
                try? context.save()

                let (systemPrompt, memberHistory) = self.groupPrompt(
                    step: step,
                    priorActive: priorActive,
                    conversation: conversation,
                    activeMembers: activeMembers,
                    baseSystemPrompt: memoryInfo.systemPrompt,
                    omitMemory: omitMemory,
                    englishPreferred: englishPreferred,
                    allowPass: step.allowPass || turnsCompleted > 0,
                    searchEvidence: searchEvidence,
                    knowledgeEvidence: knowledgeEvidence,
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
                    approvedKnowledgeIDs: omitKnowledge ? nil : Set(kbVolumeIDs),
                    knowledgeChapterLimits: kbVolumeIDs.isEmpty ? nil : limits
                )
                slot.approvedRecipientChecks = recipientChecks
                let memberID = step.member.id
                slot.validateReviewedHistory = { [weak conversation] in
                    guard let conversation, ChatExecutionUtilities.isAlive(conversation), conversation.isGroupMode,
                          conversation.activeGroupMembers.contains(where: { $0.id == memberID && $0.target.id == target.id }) else {
                        throw AppCompliance.RequestChanged()
                    }
                }

                let directive = await self.slotRunner.runSlotWithFallback(
                    slot: slot,
                    historySnapshot: memberHistory,
                    conversation: conversation,
                    providers: providers,
                    context: context
                )

                if Task.isCancelled || !ChatExecutionUtilities.isAlive(conversation) { break }

                let finalizedDirective = directive ?? GroupTurnDirective()
                let canHonorPass = (step.allowPass || turnsCompleted > 0 || !explicitQueue.isEmpty)
                    && finalizedDirective.isPass
                if canHonorPass, ChatExecutionUtilities.isAlive(replyMsg) {
                    ConversationTree.detachBeforeDeleting(replyMsg, in: conversation)
                    conversation.messages.removeAll { $0.id == replyMsg.id }
                    context.delete(replyMsg)
                    try? context.save()

                    if !explicitQueue.isEmpty {
                        nextStep = explicitQueue.removeFirst()
                    } else {
                        let remaining = activeMembers.filter { !spokenMemberIDs.contains($0.id) && $0.id != step.member.id }
                        if let alt = remaining.first {
                            spokenMemberIDs.insert(step.member.id)
                            nextStep = (alt, step.intent, false)
                        } else {
                            nextStep = nil
                        }
                    }
                    continue
                }

                guard ChatExecutionUtilities.isAlive(replyMsg) else { break }

                turnOutcomes.append(ChatExecutionUtilities.outcomeStatus(of: replyMsg))
                var updatedMeta = replyMsg.assistanceMetadata
                if finalizedDirective.asksHost {
                    updatedMeta.groupAskedHost = true
                }
                if let quote = GroupDiscussionCoordinator.resolveReplyQuote(
                    for: step.member,
                    visibleReply: replyMsg.content,
                    directive: finalizedDirective,
                    intent: step.intent,
                    roundMessages: roundMessages,
                    activeMembers: activeMembers
                ) {
                    updatedMeta.groupReplyToMessageID = quote.messageID
                    updatedMeta.groupReplyToSpeaker = quote.speakerName
                    updatedMeta.groupReplyToExcerpt = quote.excerpt
                }
                replyMsg.assistanceMetadata = updatedMeta

                if let reactionEmoji = finalizedDirective.reactionEmoji {
                    let targetForReaction: ChatMessage? = roundMessages.last ?? priorActive.last
                    if let targetForReaction, ChatExecutionUtilities.isAlive(targetForReaction) {
                        var targetMeta = targetForReaction.assistanceMetadata
                        if targetMeta.groupReactions.count < 2,
                           let reaction = GroupDiscussionCoordinator.pickBystanderReaction(
                               emojiHint: reactionEmoji,
                               excludingMemberIDs: Set([step.member.id] + targetMeta.groupReactions.map(\.memberID)),
                               activeMembers: activeMembers
                           ) {
                            targetMeta.groupReactions.append(reaction)
                            targetForReaction.assistanceMetadata = targetMeta
                        }
                    }
                }

                let fullTextForRouting = replyMsg.content
                let burstParts = replyMsg.errorMessage == nil
                    ? GroupDiscussionCoordinator.splitShortBubbles(
                        fullTextForRouting,
                        style: settings.groupSpeechStyle,
                        enabled: settings.groupSplitShortBubbles,
                        intent: step.intent
                    )
                    : [fullTextForRouting]
                if burstParts.count > 1 {
                    replyMsg.content = burstParts[0]
                    try? context.save()
                    roundMessages.append(replyMsg)
                    var lastEmittedBubble = replyMsg

                    for segIdx in 1..<burstParts.count {
                        try? await Task.sleep(for: .milliseconds(200))
                        if Task.isCancelled || !ChatExecutionUtilities.isAlive(conversation) {
                            if ChatExecutionUtilities.isAlive(lastEmittedBubble) {
                                if segIdx == 1 {
                                    lastEmittedBubble.content = fullTextForRouting
                                } else {
                                    let remainingText = burstParts[segIdx...].joined(separator: "\n\n")
                                    lastEmittedBubble.content = lastEmittedBubble.content.isEmpty
                                        ? remainingText
                                        : (lastEmittedBubble.content + "\n\n" + remainingText)
                                }
                                if finalizedDirective.asksHost {
                                    var restoredMeta = lastEmittedBubble.assistanceMetadata
                                    restoredMeta.groupAskedHost = true
                                    lastEmittedBubble.assistanceMetadata = restoredMeta
                                }
                                try? context.save()
                            }
                            break
                        }

                        let burstSort = conversation.nextMessageSortIndex()
                        let extraBubble = ChatMessage(
                            role: .assistant,
                            content: burstParts[segIdx],
                            target: target,
                            comparisonGroupID: nil,
                            isSelectedInGroup: true,
                            isStreaming: false,
                            sortIndex: burstSort
                        )
                        extraBubble.accentHex = step.member.accentHex
                        extraBubble.parentMessageID = shouldUseTree ? lastEmittedBubble.id : nil
                        var extraMeta = AssistanceMetadata()
                        extraMeta.groupMemberID = step.member.id
                        extraMeta.groupMemberName = step.member.name
                        extraMeta.isPersonaSimulation = step.member.isSimulatedPersona
                        extraMeta.groupMemberTitle = step.member.title
                        extraMeta.groupMemberEmoji = step.member.avatarEmoji
                        extraMeta.omittedKnowledge = replyMsg.assistanceMetadata.omittedKnowledge
                        extraMeta.omittedMemory = replyMsg.assistanceMetadata.omittedMemory
                        extraMeta.selectedMemoryIDs = replyMsg.assistanceMetadata.selectedMemoryIDs
                        extraMeta.bookReply = replyMsg.assistanceMetadata.bookReply
                        extraMeta.personaExcerpts = replyMsg.assistanceMetadata.personaExcerpts
                        let isLastSegment = segIdx == burstParts.count - 1
                        if finalizedDirective.asksHost {
                            var prevMeta = lastEmittedBubble.assistanceMetadata
                            prevMeta.groupAskedHost = false
                            lastEmittedBubble.assistanceMetadata = prevMeta
                            if isLastSegment {
                                extraMeta.groupAskedHost = true
                            }
                        }
                        extraBubble.assistanceMetadata = extraMeta
                        extraBubble.conversation = conversation
                        conversation.messages.append(extraBubble)
                        context.insert(extraBubble)
                        if shouldUseTree {
                            conversation.activeLeafMessageID = extraBubble.id
                        }
                        try? context.save()
                        roundMessages.append(extraBubble)
                        lastEmittedBubble = extraBubble
                    }
                } else {
                    roundMessages.append(replyMsg)
                }

                spokenMemberIDs.insert(step.member.id)
                try? context.save()

                if replyMsg.errorMessage != nil {
                    if !explicitQueue.isEmpty {
                        nextStep = explicitQueue.removeFirst()
                    } else if dynamicSmartRelay {
                        let remaining = activeMembers.filter { !spokenMemberIDs.contains($0.id) }
                        nextStep = remaining.first.map { ($0, step.intent, true) }
                    } else {
                        nextStep = nil
                    }
                    continue
                }

                turnsCompleted += 1

                if finalizedDirective.asksHost {
                    nextStep = nil
                } else if !explicitQueue.isEmpty {
                    let queued = explicitQueue.removeFirst()
                    nextStep = queued
                } else if dynamicSmartRelay,
                          let selected = GroupDiscussionCoordinator.selectNextRelaySpeaker(
                              after: step.member,
                              visibleReply: fullTextForRouting,
                              directive: finalizedDirective,
                              activeMembers: activeMembers,
                              spokenMemberIDs: spokenMemberIDs,
                              turnsCompleted: turnsCompleted,
                              maxRelayTurns: maxRelayTurns,
                              speakingMode: settings.groupSpeakingMode
                          ) {
                    nextStep = (selected.member, selected.intent, true)
                } else {
                    nextStep = nil
                }

                if nextStep != nil && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(160))
                }
            }

            if ChatExecutionUtilities.isAlive(conversation) {
                self.mutator.finishTurnLifecycle(conversation: conversation, context: context)
            }
            self.sessionStore.finishGeneration(conversationID: convID, token: token, statuses: turnOutcomes, liveActivity: self.liveActivity)

            guard !Task.isCancelled else { return }
            if let expectedTitle = expectedTitleForAutoGenerate, ChatExecutionUtilities.isAlive(conversation) {
                self.jobs.scheduleAutoTitleGeneration(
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
                    self.jobs.scheduleFriendMemoryExtractionIfNeeded(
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
}
