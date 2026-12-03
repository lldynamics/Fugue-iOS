import Foundation
import SwiftData

extension ChatEngine {
    func regenerate(
        assistantMessage: ChatMessage,
        overrideTarget: ResolvedModelTarget? = nil,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil
    ) {
        guard !isGenerating(in: conversation.id),
              PersistenceController.canCommitUserData(in: context) else { return }
        let requested = overrideTarget ?? replyTarget(assistantMessage, in: conversation, providers: providers)
        guard let requested, let resolvedTarget = AssistancePolicy.resolve(requested, providers: providers) else { return }
        if assistantMessage.isSynthesis, let gid = assistantMessage.comparisonGroupID {
            _ = synthesize(groupID: gid, target: resolvedTarget, in: conversation, providers: providers, context: context)
            return
        }

        let active = ConversationTree.activeMessages(in: conversation)
        guard let targetIdx = active.firstIndex(where: { $0.id == assistantMessage.id }) else { return }

        if let existingSummary = RollingContextSummaryStore.shared.summary(for: conversation.id) {
            let summaryIdx = active.firstIndex(where: { $0.id == existingSummary.lastCoveredMessageID })
            if summaryIdx == nil || targetIdx <= summaryIdx! {
                activeSummaryJobs.removeValue(forKey: conversation.id)
                activeSummaryTasks.removeValue(forKey: conversation.id)?.cancel()
                RollingContextSummaryStore.shared.clear(for: conversation.id)
                updateBackgroundExecution()
            }
        }

        let cutoffMessages = Array(active[..<targetIdx]).filter { msg in
            if let gid = assistantMessage.comparisonGroupID, msg.comparisonGroupID == gid {
                return false
            }
            return true
        }

        let prevMeta = Self.replyMetadata(for: assistantMessage, prior: cutoffMessages)
        let groupPersona = replyPersona(for: assistantMessage, in: conversation, target: resolvedTarget)
        let preferEnglishGroup = groupPersona != nil
            ? GroupDiscussionCoordinator.prefersEnglishPrompts(in: cutoffMessages)
            : false
        var personaExcerpts: [PersonaExcerpt]?

        let historySnapshot: [LLMPromptMessage]
        if let groupPersona {
            historySnapshot = GroupDiscussionCoordinator.buildPromptHistory(
                messages: cutoffMessages,
                for: groupPersona,
                limit: conversation.contextMessageLimit,
                preferEnglish: preferEnglishGroup,
                recordReferences: { personaExcerpts = $0 }
            )
        } else {
            historySnapshot = buildPromptHistory(
                messages: cutoffMessages,
                limit: conversation.contextMessageLimit, conversation: conversation
            )
        }
        guard !historySnapshot.isEmpty else { return }

        var preservedRevisions = prevMeta.revisions
        if prevMeta.activeRevisionIndex == nil,
           (!assistantMessage.content.isEmpty || !assistantMessage.reasoningContent.isEmpty || !assistantMessage.attachments.isEmpty) {
            preservedRevisions.append(Self.snapshotRevision(of: assistantMessage))
        }

        let memoryInfo = prepareMemory(
            conversation: conversation,
            omitMemory: prevMeta.omittedMemory,
            selectedIDs: prevMeta.selectedMemoryIDs,
            topic: bookQuestion(in: cutoffMessages),
            context: context
        )

        let requiresVision = historySnapshot.last?.attachments.contains(where: { $0.kind == .image }) ?? false
        let isInArena = assistantMessage.comparisonGroupID != nil
        let backups = replyFallbacks(for: assistantMessage, after: resolvedTarget, in: conversation,
                                    providers: providers, requiresVision: requiresVision)

        let toolsToAttach: [LLMToolDefinition]
        if !isInArena && groupPersona == nil && conversation.assistanceSettings.enableAgentTools {
            let omitKnowledge = prevMeta.omittedKnowledge
            let hasSearchEngine = WebSearchClient.isConfigured
            let hasKB = !omitKnowledge && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty
            toolsToAttach = AgentToolRunner.definitions(
                hasTavilyKey: hasSearchEngine,
                hasKnowledgeBase: hasKB,
                mcpTools: MCPServerStore.shared.activeToolDefinitions()
            )
        } else {
            toolsToAttach = []
        }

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

        try? context.save()

        let effectiveSystemPrompt: String
        let tempOverride: Double?
        let sanitizer: GroupStreamSanitizer?
        if let groupPersona {
            effectiveSystemPrompt = GroupDiscussionCoordinator.buildSystemPrompt(
                for: groupPersona,
                activeMembers: conversation.activeGroupMembers.isEmpty ? [groupPersona] : conversation.activeGroupMembers,
                speechStyle: conversation.assistanceSettings.groupSpeechStyle,
                intent: prevMeta.groupSpeechIntent ?? .openPerspective,
                baseSystemPrompt: memoryInfo.systemPrompt,
                allowPass: false,
                preferEnglish: preferEnglishGroup
            )
            tempOverride = groupPersona.temperature
            sanitizer = GroupStreamSanitizer(
                speakerName: groupPersona.name,
                speakerDisplayLabel: groupPersona.displayLabel
            )
        } else {
            effectiveSystemPrompt = memoryInfo.systemPrompt
            tempOverride = nil
            sanitizer = nil
        }

        let slot = StreamSlot(
            message: assistantMessage,
            candidates: [resolvedTarget] + backups,
            kind: .regeneration,
            systemPromptOverride: effectiveSystemPrompt,
            temperatureOverride: tempOverride,
            tools: toolsToAttach,
            groupSanitizer: sanitizer,
            bookTurn: (groupPersona?.bookFriend ?? conversation.activeBookFriend).map {
                BookTurn(friend: Self.restrictedFriend($0, in: conversation), question: bookQuestion(in: cutoffMessages), memberID: groupPersona?.id)
            }
        )

        launchStreamingTasks(
            slots: [slot],
            historySnapshot: historySnapshot,
            searchQuery: nil,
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
        guard !isGenerating(in: conversation.id),
              PersistenceController.canCommitUserData(in: context),
              !assistantMessage.isStreaming,
              !assistantMessage.content.isEmpty else {
            return
        }

        let active = ConversationTree.activeMessages(in: conversation)
        guard let targetIdx = active.firstIndex(where: { $0.id == assistantMessage.id }) else { return }

        let upToMessage = Array(active[...targetIdx]).filter { msg in
            if let gid = assistantMessage.comparisonGroupID, msg.comparisonGroupID == gid {
                return msg.id == assistantMessage.id
            }
            return true
        }

        guard let resolvedTarget = replyTarget(assistantMessage, in: conversation, providers: providers) else { return }

        let isJudge = assistantMessage.isSynthesis
        if isJudge && !ArenaSynthesis.isCurrent(assistantMessage, in: active) { return }
        let prevMeta = Self.replyMetadata(for: assistantMessage, prior: upToMessage)
        let groupPersona = isJudge ? nil : replyPersona(for: assistantMessage, in: conversation, target: resolvedTarget)
        let preferEnglishGroup = groupPersona != nil
            ? GroupDiscussionCoordinator.prefersEnglishPrompts(in: upToMessage)
            : false
        var personaExcerpts: [PersonaExcerpt]?

        let continuationCue = "Continue writing directly from the exact point where your previous message stopped. Do not repeat any text already written or add introductory remarks."
        let historySnapshot: [LLMPromptMessage]
        if isJudge, let group = assistantMessage.comparisonGroupID,
           let start = active.firstIndex(where: { $0.comparisonGroupID == group }) {
            let candidates = ArenaSynthesis.eligibleSources(in: active, groupID: group)
            let all = ArenaSynthesis.sources(in: active, groupID: group)
            var history = buildPromptHistory(messages: Array(active[..<start]), limit: conversation.contextMessageLimit, conversation: conversation)
            history.append(.init(role: .user, content: ArenaSynthesis.candidatePrompt(candidates, totalCount: all.count)))
            history.append(.init(role: .assistant, content: assistantMessage.content))
            history.append(.init(role: .user, content: continuationCue))
            historySnapshot = history
        } else if let groupPersona {
            historySnapshot = GroupDiscussionCoordinator.buildPromptHistory(
                messages: upToMessage,
                for: groupPersona,
                limit: conversation.contextMessageLimit,
                trailingCueIfNeeded: continuationCue,
                preferEnglish: preferEnglishGroup,
                recordReferences: { personaExcerpts = $0 }
            )
        } else {
            var built = buildPromptHistory(
                messages: upToMessage,
                limit: conversation.contextMessageLimit, conversation: conversation
            )
            guard !built.isEmpty else { return }
            built.append(LLMPromptMessage(
                role: .user,
                content: continuationCue,
                attachments: []
            ))
            historySnapshot = built
        }
        guard !historySnapshot.isEmpty else { return }

        let memoryInfo = prepareMemory(
            conversation: conversation,
            omitMemory: isJudge || prevMeta.omittedMemory,
            selectedIDs: prevMeta.selectedMemoryIDs,
            topic: bookQuestion(in: upToMessage),
            context: context
        )

        assistantMessage.errorMessage = nil
        if let personaExcerpts { assistantMessage.assistanceMetadata.appendPersonaExcerpts(personaExcerpts) }
        if prevMeta.claimChecks?.isEmpty == false {
            var meta = assistantMessage.assistanceMetadata
            if meta.activeRevisionIndex == nil { meta.revisions.append(Self.snapshotRevision(of: assistantMessage)) }
            meta.activeRevisionIndex = nil
            meta.claimChecks = nil
            assistantMessage.assistanceMetadata = meta
        }
        if groupPersona?.isSimulatedPersona == true { assistantMessage.assistanceMetadata.isPersonaSimulation = true }
        assistantMessage.finishReason = nil
        assistantMessage.isStreaming = true
        try? context.save()

        let effectiveSystemPrompt: String
        let tempOverride: Double?
        let sanitizer: GroupStreamSanitizer?
        if let groupPersona {
            effectiveSystemPrompt = GroupDiscussionCoordinator.buildSystemPrompt(
                for: groupPersona,
                activeMembers: conversation.activeGroupMembers.isEmpty ? [groupPersona] : conversation.activeGroupMembers,
                speechStyle: conversation.assistanceSettings.groupSpeechStyle,
                intent: prevMeta.groupSpeechIntent ?? .openPerspective,
                baseSystemPrompt: memoryInfo.systemPrompt,
                allowPass: false,
                preferEnglish: preferEnglishGroup
            )
            tempOverride = groupPersona.temperature
            sanitizer = GroupStreamSanitizer(
                speakerName: groupPersona.name,
                speakerDisplayLabel: groupPersona.displayLabel,
                isContinuation: true
            )
        } else {
            effectiveSystemPrompt = isJudge ? ArenaSynthesis.systemPrompt : memoryInfo.systemPrompt
            tempOverride = nil
            sanitizer = nil
        }

        let continuationBackups = replyFallbacks(for: assistantMessage, after: resolvedTarget, in: conversation, providers: providers)

        let slot = StreamSlot(
            message: assistantMessage,
            candidates: [resolvedTarget] + continuationBackups,
            kind: .continuation,
            systemPromptOverride: effectiveSystemPrompt,
            temperatureOverride: tempOverride,
            appendToExisting: true,
            groupSanitizer: sanitizer,
            bookTurn: isJudge ? nil : (groupPersona?.bookFriend ?? conversation.activeBookFriend).map {
                BookTurn(friend: Self.restrictedFriend($0, in: conversation), question: bookQuestion(in: upToMessage), memberID: groupPersona?.id)
            }
        )

        launchStreamingTasks(
            slots: [slot],
            historySnapshot: historySnapshot,
            searchQuery: nil,
            conversation: conversation,
            providers: providers,
            context: context,
            automaticAIPlan: automaticAIPlan
        )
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
}
