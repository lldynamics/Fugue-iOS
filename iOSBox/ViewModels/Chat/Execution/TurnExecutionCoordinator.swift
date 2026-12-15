import Foundation
import FugueCore
import SwiftData

/// Unified entry point for sending user messages, editing and resending turns,
/// regenerating assistant replies, and continuing truncated generations.
@MainActor
final class TurnExecutionCoordinator {
    let sessionStore: ConversationSessionStore
    let mutator: ConversationMutator
    let slotRunner: SlotStreamRunner
    let groups: GroupRelayCoordinator

    var onStopAndWait: (@MainActor (UUID) async -> Void)?

    init(
        sessionStore: ConversationSessionStore,
        mutator: ConversationMutator,
        slotRunner: SlotStreamRunner,
        groups: GroupRelayCoordinator
    ) {
        self.sessionStore = sessionStore
        self.mutator = mutator
        self.slotRunner = slotRunner
        self.groups = groups
    }

    @discardableResult
    func sendUserMessage(
        text: String,
        attachments: [MessageAttachment],
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        kind: RequestKind = .answer,
        options: GenerationOptions = GenerationOptions(),
        onKnowledgeFailure: (@MainActor () -> Void)? = nil
    ) -> SendOutcome {
        let retry = options.retryReplyID.flatMap { id in
            TurnRetry.question(in: ConversationTree.activeMessages(in: conversation), replyID: id)
        }
        return sendUserMessageInternal(
            text: text,
            attachments: attachments,
            in: conversation,
            providers: providers,
            context: context,
            kind: kind,
            options: options,
            editing: retry,
            keepBranch: retry != nil,
            onKnowledgeFailure: onKnowledgeFailure
        )
    }

    @discardableResult
    func editUserMessageAndResend(
        userMessage: ChatMessage,
        newText: String,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        keepBranch: Bool = false,
        authorizedGroupMentions: GroupMentionParseResult? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil,
        authorizationIsCurrent: () -> Bool = { true }
    ) async -> SendOutcome {
        guard groups.allowsLegacyExecution || !conversation.isGroupMode else { return .noAvailableModel }
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !userMessage.attachments.isEmpty else { return .emptyInput }
        if let onStopAndWait {
            await onStopAndWait(conversation.id)
        } else {
            await sessionStore.stopGenerationAndWait(for: conversation.id)
        }

        let active = ConversationTree.activeMessages(in: conversation)
        guard let idx = active.firstIndex(where: { $0.id == userMessage.id }) else { return .emptyInput }

        guard authorizationIsCurrent() else { return .noAvailableModel }
        let attachmentsSnapshot = userMessage.attachments
        let nextAssistantMeta = active[(idx + 1)...].first(where: { $0.role == .assistant })?.assistanceMetadata
        let preservedOptions = GenerationOptions(
            selectedMemoryIDs: userMessage.assistanceMetadata.selectedMemoryIDs ?? nextAssistantMeta?.selectedMemoryIDs,
            omitMemory: userMessage.assistanceMetadata.omittedMemory || nextAssistantMeta?.omittedMemory == true,
            omitKnowledge: userMessage.assistanceMetadata.omittedKnowledge || nextAssistantMeta?.omittedKnowledge == true,
            quotedExcerpt: userMessage.assistanceMetadata.quotedExcerpt,
            quoteOrigin: userMessage.assistanceMetadata.quoteOrigin,
            quotedMaterials: userMessage.assistanceMetadata.quotedMaterials,
            historySelection: userMessage.assistanceMetadata.historySelection,
            authorizedGroupMentions: authorizedGroupMentions,
            automaticAIPlan: automaticAIPlan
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

    func regenerate(
        assistantMessage: ChatMessage,
        overrideTarget: ResolvedModelTarget? = nil,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil
    ) {
        guard groups.allowsLegacyExecution || !conversation.isGroupMode else { return }
        guard !sessionStore.isGenerating(in: conversation.id), !mutator.hasUnsavedTurn(in: conversation.id),
              PersistenceController.canCommitUserData(in: context) else { return }
        let requested = overrideTarget ?? SendTargetPlanner.replyTarget(assistantMessage, in: conversation, providers: providers)
        guard let requested, let resolvedTarget = AssistancePolicy.resolve(requested, providers: providers) else { return }
        guard assistantMessage.comparisonGroupID == nil, !assistantMessage.isSynthesis else { return }

        let active = ConversationTree.activeMessages(in: conversation)
        guard let targetIdx = active.firstIndex(where: { $0.id == assistantMessage.id }) else { return }

        if let existingSummary = mutator.rollingSummaryStore.summary(for: conversation.id) {
            let summaryIdx = active.firstIndex(where: { $0.id == existingSummary.lastCoveredMessageID })
            if summaryIdx == nil || targetIdx <= summaryIdx! {
                mutator.clearRollingSummary(for: conversation.id)
            }
        }

        let cutoffMessages = Array(active[..<targetIdx])

        let prevMeta = SendTargetPlanner.replyMetadata(for: assistantMessage, prior: cutoffMessages)
        let groupPersona = SendTargetPlanner.replyPersona(for: assistantMessage, in: conversation, target: resolvedTarget)
        let preferEnglishGroup = groupPersona != nil
            ? PromptLanguageDetector.prefersEnglish(in: cutoffMessages)
            : false
        var personaExcerpts: [PersonaExcerpt]?

        let historySnapshot: [LLMPromptMessage]
        if let groupPersona {
            historySnapshot = GroupPromptBuilder.buildPromptHistory(
                messages: cutoffMessages,
                for: groupPersona,
                limit: conversation.contextMessageLimit,
                preferEnglish: preferEnglishGroup,
                recordReferences: { personaExcerpts = $0 }
            )
        } else {
            historySnapshot = PromptAssembler.buildPromptHistory(
                messages: cutoffMessages,
                limit: conversation.contextMessageLimit,
                conversation: conversation
            )
        }
        guard !historySnapshot.isEmpty else { return }

        var preservedRevisions = prevMeta.revisions
        if prevMeta.activeRevisionIndex == nil,
           (!assistantMessage.content.isEmpty || !assistantMessage.reasoningContent.isEmpty || !assistantMessage.attachments.isEmpty) {
            preservedRevisions.append(ConversationMutator.snapshotRevision(of: assistantMessage))
        }

        let topic = PromptAssembler.bookQuestion(in: cutoffMessages)
        let memoryInfo = PromptAssembler.prepareMemory(
            conversation: conversation,
            omitMemory: prevMeta.omittedMemory,
            selectedIDs: prevMeta.selectedMemoryIDs,
            topic: topic,
            context: context
        )

        let requiresVision = historySnapshot.last?.attachments.contains(where: { $0.kind == .image }) ?? false
        let toolsToAttach = agentTools(
            for: conversation,
            omitKnowledge: prevMeta.omittedKnowledge,
            enabled: groupPersona == nil && conversation.assistanceSettings.enableAgentTools
        )

        let restoreReply = mutator.replyStartRollback(for: assistantMessage)
        assistantMessage.providerID = resolvedTarget.providerID
        assistantMessage.providerName = resolvedTarget.providerName
        assistantMessage.modelID = resolvedTarget.modelID
        assistantMessage.modelDisplayName = resolvedTarget.modelDisplayName
        assistantMessage.accentHex = groupPersona?.accentHex ?? resolvedTarget.accentHex
        assistantMessage.content = ""
        assistantMessage.reasoningContent = ""
        assistantMessage.attachments = []
        assistantMessage.errorMessage = nil
        assistantMessage.promptTokens = nil
        assistantMessage.completionTokens = nil
        assistantMessage.cachedTokens = nil
        assistantMessage.latencyMs = nil
        assistantMessage.thinkingDurationMs = nil
        assistantMessage.finishReason = nil
        assistantMessage.isStreaming = true

        var freshMeta = AssistanceMetadata()
        freshMeta.arenaDecisions = prevMeta.arenaDecisions
        freshMeta.selectedMemoryIDs = prevMeta.selectedMemoryIDs
        freshMeta.historySelection = prevMeta.historySelection
        freshMeta.omittedMemory = prevMeta.omittedMemory
        freshMeta.omittedKnowledge = prevMeta.omittedKnowledge
        freshMeta.memoryCount = memoryInfo.count
        freshMeta.isBookmarked = prevMeta.isBookmarked
        freshMeta.bookmarkUpdatedTimestamp = prevMeta.bookmarkUpdatedTimestamp
        freshMeta.isExcludedFromContext = prevMeta.isExcludedFromContext
        freshMeta.revisions = preservedRevisions
        freshMeta.activeRevisionIndex = nil
        freshMeta.personaExcerpts = personaExcerpts
        freshMeta.groupMemberID = prevMeta.groupMemberID
        freshMeta.groupMemberName = prevMeta.groupMemberName
        freshMeta.groupMemberTitle = prevMeta.groupMemberTitle
        freshMeta.groupMemberEmoji = prevMeta.groupMemberEmoji
        freshMeta.isPersonaSimulation = groupPersona?.isSimulatedPersona == true
        freshMeta.groupSpeechIntent = prevMeta.groupSpeechIntent
        freshMeta.groupReplyToMessageID = prevMeta.groupReplyToMessageID
        freshMeta.groupReplyToSpeaker = prevMeta.groupReplyToSpeaker
        freshMeta.groupReplyToExcerpt = prevMeta.groupReplyToExcerpt
        if freshMeta.hasPersistedContent {
            assistantMessage.assistanceMetadata = freshMeta
        } else {
            assistantMessage.assistanceMetadataData = nil
        }

        do {
            try mutator.persistNewTurn(context)
        } catch {
            restoreReply()
            assistantMessage.errorMessage = String(localized: "未能保存本次请求，尚未开始生成。原回复已保留，请稍后重试。")
            return
        }

        launchReplySlot(
            message: assistantMessage,
            resolvedTarget: resolvedTarget,
            groupPersona: groupPersona,
            preferEnglishGroup: preferEnglishGroup,
            speechIntent: prevMeta.groupSpeechIntent,
            baseSystemPrompt: memoryInfo.systemPrompt,
            memoryCount: memoryInfo.count,
            omitMemory: prevMeta.omittedMemory,
            selectedMemoryIDs: prevMeta.selectedMemoryIDs,
            topic: topic,
            tools: toolsToAttach,
            kind: .regeneration,
            appendToExisting: false,
            requiresVision: requiresVision,
            historySnapshot: historySnapshot,
            conversation: conversation,
            providers: providers,
            context: context,
            automaticAIPlan: automaticAIPlan
        )
    }

    /// Continues generating seamlessly from a length-truncated assistant response without re-running from scratch.
    func continueGeneration(
        assistantMessage: ChatMessage,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil
    ) {
        guard groups.allowsLegacyExecution || !conversation.isGroupMode else { return }
        guard !sessionStore.isGenerating(in: conversation.id), !mutator.hasUnsavedTurn(in: conversation.id),
              PersistenceController.canCommitUserData(in: context),
              !assistantMessage.isStreaming,
              !assistantMessage.assistanceMetadata.isExcludedFromContext,
              !assistantMessage.content.isEmpty else {
            return
        }

        let active = ConversationTree.activeMessages(in: conversation)
        guard let targetIdx = active.firstIndex(where: { $0.id == assistantMessage.id }) else { return }

        let upToMessage = Array(active[...targetIdx])

        guard let resolvedTarget = SendTargetPlanner.replyTarget(assistantMessage, in: conversation, providers: providers) else { return }

        guard assistantMessage.comparisonGroupID == nil, !assistantMessage.isSynthesis else { return }
        let prevMeta = SendTargetPlanner.replyMetadata(for: assistantMessage, prior: upToMessage)
        let groupPersona = SendTargetPlanner.replyPersona(for: assistantMessage, in: conversation, target: resolvedTarget)
        let preferEnglishGroup = groupPersona != nil
            ? PromptLanguageDetector.prefersEnglish(in: upToMessage)
            : false
        var personaExcerpts: [PersonaExcerpt]?

        let continuationCue = "Continue writing directly from the exact point where your previous message stopped. Do not repeat any text already written or add introductory remarks."
        let historySnapshot: [LLMPromptMessage]
        if let groupPersona {
            historySnapshot = GroupPromptBuilder.buildPromptHistory(
                messages: upToMessage,
                for: groupPersona,
                limit: conversation.contextMessageLimit,
                trailingCueIfNeeded: continuationCue,
                preferEnglish: preferEnglishGroup,
                recordReferences: { personaExcerpts = $0 }
            )
        } else {
            var built = PromptAssembler.buildPromptHistory(
                messages: upToMessage,
                limit: conversation.contextMessageLimit,
                conversation: conversation
            )
            guard built.last?.role == .assistant else { return }
            built.append(LLMPromptMessage(
                role: .user,
                content: continuationCue,
                attachments: []
            ))
            historySnapshot = built
        }
        guard !historySnapshot.isEmpty else { return }

        let topic = PromptAssembler.bookQuestion(in: upToMessage)
        let memoryInfo = PromptAssembler.prepareMemory(
            conversation: conversation,
            omitMemory: prevMeta.omittedMemory,
            selectedIDs: prevMeta.selectedMemoryIDs,
            topic: topic,
            context: context
        )

        let restoreReply = mutator.replyStartRollback(for: assistantMessage)
        assistantMessage.errorMessage = nil
        let original = ConversationMutator.snapshotRevision(of: assistantMessage)
        if prevMeta.activeRevisionIndex != nil || prevMeta.claimChecks?.isEmpty == false || !prevMeta.revisions.isEmpty {
            var meta = assistantMessage.assistanceMetadata
            if meta.activeRevisionIndex == nil { meta.revisions.append(original) }
            meta.activeRevisionIndex = nil
            meta.claimChecks = nil
            assistantMessage.assistanceMetadata = meta
        }
        if let personaExcerpts { assistantMessage.assistanceMetadata.appendPersonaExcerpts(personaExcerpts) }
        if groupPersona?.isSimulatedPersona == true { assistantMessage.assistanceMetadata.isPersonaSimulation = true }
        assistantMessage.finishReason = nil
        assistantMessage.isStreaming = true
        do {
            try mutator.persistNewTurn(context)
        } catch {
            restoreReply()
            assistantMessage.errorMessage = String(localized: "未能保存本次请求，尚未开始生成。原回复已保留，请稍后重试。")
            return
        }

        launchReplySlot(
            message: assistantMessage,
            resolvedTarget: resolvedTarget,
            groupPersona: groupPersona,
            preferEnglishGroup: preferEnglishGroup,
            speechIntent: prevMeta.groupSpeechIntent,
            baseSystemPrompt: memoryInfo.systemPrompt,
            memoryCount: memoryInfo.count,
            omitMemory: prevMeta.omittedMemory,
            selectedMemoryIDs: prevMeta.selectedMemoryIDs,
            topic: topic,
            tools: [],
            kind: .continuation,
            appendToExisting: true,
            continuationBase: original,
            continuationSelection: prevMeta.activeRevisionIndex,
            requiresVision: false,
            historySnapshot: historySnapshot,
            conversation: conversation,
            providers: providers,
            context: context,
            automaticAIPlan: automaticAIPlan
        )
    }

    private func agentTools(
        for conversation: Conversation,
        omitKnowledge: Bool,
        enabled: Bool
    ) -> [LLMToolDefinition] {
        guard enabled else { return [] }
        let hasKB = !omitKnowledge && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty
        return AgentToolRunner.definitions(
            hasTavilyKey: WebSearchClient.isConfigured,
            hasKnowledgeBase: hasKB,
            mcpTools: MCPServerStore.shared.activeToolDefinitions()
        )
    }

    private func launchReplySlot(
        message: ChatMessage,
        resolvedTarget: ResolvedModelTarget,
        groupPersona: GroupMember?,
        preferEnglishGroup: Bool,
        speechIntent: GroupSpeechIntent?,
        baseSystemPrompt: String,
        memoryCount: Int,
        omitMemory: Bool,
        selectedMemoryIDs: Set<UUID>?,
        topic: String,
        tools: [LLMToolDefinition],
        kind: RequestKind,
        appendToExisting: Bool,
        continuationBase: MessageRevision? = nil,
        continuationSelection: Int? = nil,
        requiresVision: Bool,
        historySnapshot: [LLMPromptMessage],
        conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        automaticAIPlan: AutomaticAIRecipientPlan?
    ) {
        let effectiveSystemPrompt: String
        let tempOverride: Double?
        let sanitizer: GroupStreamSanitizer?
        if let groupPersona {
            effectiveSystemPrompt = GroupPromptBuilder.buildSystemPrompt(
                for: groupPersona,
                activeMembers: conversation.activeGroupMembers.isEmpty ? [groupPersona] : conversation.activeGroupMembers,
                speechStyle: conversation.assistanceSettings.groupSpeechStyle,
                intent: speechIntent ?? .openPerspective,
                baseSystemPrompt: baseSystemPrompt,
                allowPass: false,
                preferEnglish: preferEnglishGroup
            )
            tempOverride = groupPersona.temperature
            sanitizer = GroupStreamSanitizer(
                speakerName: groupPersona.name,
                speakerDisplayLabel: groupPersona.displayLabel,
                isContinuation: appendToExisting
            )
        } else {
            effectiveSystemPrompt = baseSystemPrompt
            tempOverride = nil
            sanitizer = nil
        }

        let backups = SendTargetPlanner.replyFallbacks(
            for: message,
            after: resolvedTarget,
            in: conversation,
            providers: providers,
            requiresVision: requiresVision
        )
        var slot = StreamSlot(
            message: message,
            candidates: [resolvedTarget] + backups,
            kind: kind,
            systemPromptOverride: effectiveSystemPrompt,
            temperatureOverride: tempOverride,
            appendToExisting: appendToExisting,
            tools: tools,
            groupSanitizer: sanitizer,
            bookTurn: (groupPersona?.bookFriend ?? conversation.activeBookFriend).map {
                BookTurn(
                    friend: SendTargetPlanner.restrictedFriend($0, in: conversation),
                    question: topic,
                    memberID: groupPersona?.id
                )
            }
        )
        slot.continuationBase = continuationBase
        slot.continuationSelection = continuationSelection
        slot.validateMemory = PromptAssembler.memoryValidator(conversation: conversation, omitMemory: omitMemory,
            selectedIDs: selectedMemoryIDs, topic: topic, expected: (baseSystemPrompt, memoryCount), context: context)
        slotRunner.launchStreamingTasks(
            slots: [slot],
            historySnapshot: historySnapshot,
            searchQuery: nil,
            conversation: conversation,
            providers: providers,
            context: context,
            automaticAIPlan: automaticAIPlan
        )
    }

    // MARK: - Single-model send

    private func sendUserMessageInternal(
        text: String,
        attachments: [MessageAttachment],
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        kind: RequestKind,
        options: GenerationOptions,
        editing original: ChatMessage? = nil,
        keepBranch: Bool = false,
        onKnowledgeFailure: (@MainActor () -> Void)? = nil
    ) -> SendOutcome {
        if conversation.isGroupMode {
            return groups.sendGroupMessage(
                text: text,
                attachments: attachments,
                in: conversation,
                providers: providers,
                context: context,
                kind: kind,
                options: options,
                editing: original,
                keepBranch: keepBranch
            )
        }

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
        ), let candidateChain = plan.candidates.first, let primaryTarget = candidateChain.first else {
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
            answerTargets: candidateChain,
            plan: options.automaticAIPlan
        )
        let historySnapshot = PromptAssembler.buildPromptHistory(
            messages: turn.priorBranchMessages + [turn.userMessage],
            limit: conversation.contextMessageLimit,
            conversation: conversation
        )
        let memoryInfo = PromptAssembler.prepareMemory(
            conversation: conversation,
            omitMemory: options.omitMemory,
            selectedIDs: options.selectedMemoryIDs,
            topic: trimmed,
            context: context
        )

        let toolsToAttach = agentTools(
            for: conversation,
            omitKnowledge: options.omitKnowledge,
            enabled: kind == .answer && conversation.assistanceSettings.enableAgentTools
        )

        let replyMsg = ChatMessage(
            role: .assistant,
            target: primaryTarget,
            isStreaming: true,
            sortIndex: turn.nextSort + 1
        )
        if turn.shouldUseTree {
            replyMsg.parentMessageID = turn.userMessage.id
        }
        var meta = AssistanceMetadata()
        meta.selectedMemoryIDs = options.selectedMemoryIDs
        meta.historySelection = options.historySelection
        meta.omittedKnowledge = options.omitKnowledge
        meta.omittedMemory = options.omitMemory && conversation.hasPersonalMemoryOptions
        meta.memoryCount = memoryInfo.count
        meta.routeNotice = plan.routeNotice
        meta.requestedSearchQuery = validatedSearchQuery
        if meta.hasPersistedContent {
            replyMsg.assistanceMetadata = meta
        }
        replyMsg.conversation = conversation
        conversation.messages.append(replyMsg)
        context.insert(replyMsg)
        var slot = StreamSlot(
            message: replyMsg,
            candidates: candidateChain,
            kind: kind,
            systemPromptOverride: memoryInfo.systemPrompt,
            appendToExisting: false,
            tools: toolsToAttach,
            bookTurn: conversation.activeBookFriend.map {
                BookTurn(friend: $0, question: PromptAssembler.promptContent(trimmed, quotedExcerpt: options.quotedExcerpt))
            },
            userProvidedURLs: kind == .answer && original == nil
                ? AgentToolRunner.extractUserProvidedURLs(from: [trimmed]) : []
        )
        slot.validateMemory = PromptAssembler.memoryValidator(conversation: conversation, omitMemory: options.omitMemory,
            selectedIDs: options.selectedMemoryIDs, topic: trimmed, expected: memoryInfo, context: context)
        if turn.shouldUseTree { conversation.activeLeafMessageID = replyMsg.id }
        let incrementalAppend = original == nil && !turn.shouldUseTree
            && (turn.priorBranchMessages.last?.createdAt ?? .distantPast) <= turn.userMessage.createdAt
            && conversation.summarizeLinearAppend(user: turn.userMessage, reply: replyMsg, previousCount: turn.priorBranchMessages.count)
        if !incrementalAppend { conversation.recomputeSummary() }
        guard mutator.saveNewTurn(in: context) else { return .saveFailed }
        sessionStore.existingSession(for: conversation.id)?.invalidateTimelineSnapshot()
        if incrementalAppend {
            mutator.searchIndexer.markMessagesChanged([turn.userMessage.id, replyMsg.id], conversationID: conversation.id, in: context.container)
        } else {
            mutator.searchIndexer.markConversationDirty(conversation.id, in: context.container)
        }

        let shouldAutoTitle = kind == .answer
            && conversation.assistanceSettings.autoGenerateTitle
            && turn.isFirstUserTurnOnBranch

        slotRunner.launchStreamingTasks(
            slots: [slot],
            historySnapshot: historySnapshot,
            searchQuery: validatedSearchQuery,
            conversation: conversation,
            providers: providers,
            context: context,
            expectedTitleForAutoGenerate: shouldAutoTitle ? titleSnapshotForAutoGen : nil,
            appendedReply: incrementalAppend ? replyMsg : nil,
            personalMemory: PersonalMemoryExtraction(message: turn.userMessage, conversation: conversation, kind: kind,
                answerTargets: candidateChain, providers: providers, plan: options.automaticAIPlan),
            automaticAIPlan: options.automaticAIPlan,
            approvedSearchDestination: options.approvedSearchDestination,
            searchDestinationWasReviewed: options.searchDestinationWasReviewed,
            onKnowledgeFailure: onKnowledgeFailure
        )
        return .sent
    }
}
