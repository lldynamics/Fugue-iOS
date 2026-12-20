import Foundation
import FugueCore
import SwiftData
import FuguePersistence

struct BookTurn {
    let friend: BookFriend
    let question: String
    var memberID: UUID? = nil

    @MainActor func matches(_ chat: Conversation, target: ResolvedModelTarget?) -> Bool {
        guard let memberID else { return chat.activeBookFriend == friend }
        guard chat.isGroupMode, let member = chat.activeGroupMembers.first(where: { $0.id == memberID }) else { return false }
        return member.bookFriend.map { SendTargetPlanner.restrictedFriend($0, in: chat) } == friend && member.target.id == target?.id
    }
}

struct StreamSlot {
    let message: ChatMessage
    let candidates: [ResolvedModelTarget]
    let kind: RequestKind
    var systemPromptOverride: String?
    var temperatureOverride: Double? = nil
    var appendToExisting: Bool = false
    var continuationBase: MessageRevision?
    var continuationSelection: Int?

    @MainActor func restoreIfEmptyContinuation() {
        guard let base = continuationBase, ChatExecutionUtilities.isAlive(message),
              message.content == base.content, message.attachments == base.attachments else { return }
        let error = message.errorMessage
        var meta = message.assistanceMetadata
        if meta.revisions.last?.id == base.id { meta.revisions.removeLast() }
        meta.activeRevisionIndex = continuationSelection
        message.applyRevision(base, metadata: &meta)
        message.assistanceMetadata = meta
        message.errorMessage = error
    }

    var tools: [LLMToolDefinition] = []
    var bookTurn: BookTurn? = nil
    var approvedKnowledgeIDs: Set<UUID>?
    var knowledgeChapterLimits: [UUID: Int]?
    var userProvidedURLs: Set<String> = []
    var approvedRecipientChecks: [String: @MainActor @Sendable () throws -> Void]?
    var validateReviewedHistory: (@MainActor @Sendable () throws -> Void)?
    var validateMemory: (@MainActor @Sendable () throws -> Void)?
    var approvedNativeSearch: Bool = false
    var startsWithFallback = false
    var requiresVision = false
    var approvedFallbackEpoch: UInt64 = 0
    var approvedFallbackOnExtendedErrors: Bool = false
    var approvedNativeSearchEpoch: UInt64 = 0
}

/// Shared execution primitive running concurrent streaming slots with fallback chains,
/// tool-call loops, book-friend evidence grounding, and post-turn background scheduling.
@MainActor
final class SlotStreamRunner {
    let sessionStore: ConversationSessionStore
    let mutator: ConversationMutator
    let tools: ToolExecutionCoordinator
    let jobs: PostTurnJobCoordinator
    let friendMemoryStore: FriendMemoryStore
    let rollingSummaryStore: RollingContextSummaryStore
    let search: @Sendable (String) async throws -> SearchEvidence
    let stream: @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>
    let liveActivity: LiveActivityCoordinator

    init(
        sessionStore: ConversationSessionStore,
        mutator: ConversationMutator,
        tools: ToolExecutionCoordinator,
        jobs: PostTurnJobCoordinator,
        friendMemoryStore: FriendMemoryStore = .shared,
        rollingSummaryStore: RollingContextSummaryStore = .shared,
        search: @escaping @Sendable (String) async throws -> SearchEvidence,
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>,
        liveActivity: LiveActivityCoordinator = .shared
    ) {
        self.sessionStore = sessionStore
        self.mutator = mutator
        self.tools = tools
        self.jobs = jobs
        self.friendMemoryStore = friendMemoryStore
        self.rollingSummaryStore = rollingSummaryStore
        self.search = search
        self.stream = stream
        self.liveActivity = liveActivity
    }

    func launchStreamingTasks(
        slots: [StreamSlot],
        historySnapshot: [LLMPromptMessage],
        searchQuery: String?,
        conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        expectedTitleForAutoGenerate: AutoTitleApproval? = nil,
        appendedReply: ChatMessage? = nil,
        personalMemory: PersonalMemoryExtraction? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil,
        approvedSearchDestination: WebSearchDestination? = nil,
        searchDestinationWasReviewed: Bool = false,
        onKnowledgeFailure: (@MainActor () -> Void)? = nil
    ) {
        let convID = conversation.id
        let searchDestination = searchDestinationWasReviewed ? approvedSearchDestination : (searchQuery == nil ? nil : WebSearchClient.manualDestination(query: searchQuery))
        let limits = conversation.readingChapterLimits
        let approvedIDs = Set(conversation.assistanceSettings.knowledgeVolumeIDs)
        let approvedNativeSearch = conversation.assistanceSettings.enableNativeGrounding
        let fallbackEpoch = conversation.fallbackAuthorizationEpoch
        let approvedFallbackOnExtendedErrors = conversation.assistanceSettings.fallbackOnExtendedErrors
        let nativeSearchEpoch = conversation.nativeSearchAuthorizationEpoch
        let outputIDs = Set(slots.map { $0.message.id })
        let reviewed = ConversationTree.reviewSnapshot(in: conversation).filter { !outputIDs.contains($0.id) }
        let validateHistory: @MainActor @Sendable () throws -> Void = { [weak conversation] in
            guard let conversation, ChatExecutionUtilities.isAlive(conversation),
                  ConversationTree.reviewSnapshot(in: conversation).filter({ !outputIDs.contains($0.id) }) == reviewed else {
                throw AppCompliance.RequestChanged()
            }
        }
        var checks: [String: @MainActor @Sendable () throws -> Void] = [:]
        for target in slots.flatMap(\.candidates) where checks[target.id] == nil {
            if let provider = providers.first(where: { $0.id == target.providerID }) {
                checks[target.id] = provider.transmissionCheck(for: target.modelID)
            }
        }
        let approvedRecipients = checks
        let backgroundRecipients = automaticAIPlan ?? SendTargetPlanner.automaticAIRecipientPlan(
            in: conversation,
            providers: providers,
            answerTargets: slots.flatMap(\.candidates),
            omitMemory: slots.allSatisfy { $0.message.assistanceMetadata.omittedMemory },
            memoryStore: friendMemoryStore
        )

        sessionStore.startGeneration(
            for: convID,
            context: context,
            onStop: { [weak tools] in
                tools?.cancelApprovals(in: convID)
            }
        ) { [weak self] token in
            guard let self else { return }
            var workingHistory = historySnapshot

            let firstLabel = slots.first?.candidates.first?.modelDisplayName ?? "AI"
            self.liveActivity.start(
                conversationID: convID,
                chatTitle: conversation.title,
                modeBadge: String(localized: "对话"),
                speakerOrModel: firstLabel,
                phaseText: String(localized: "正在生成…"),
                totalTurns: slots.count
            )

            @MainActor func failBeforeGeneration(_ text: String, status: RequestStatus) {
                guard self.sessionStore.activeGenerationToken(for: convID) == token else { return }
                for slot in slots where ChatExecutionUtilities.isAlive(slot.message) {
                    slot.restoreIfEmptyContinuation()
                    slot.message.errorMessage = text
                    slot.message.isStreaming = false
                }
                self.mutator.finishTurnLifecycle(
                    conversation: conversation, context: context,
                    replies: slots.map(\.message), appendedReply: appendedReply
                )
                self.sessionStore.finishGeneration(conversationID: convID, token: token,
                    statuses: [status], liveActivity: self.liveActivity)
            }

            do {
                try await TurnEvidenceLoader.loadKnowledgeForSlots(
                    slots: slots, history: &workingHistory, conversation: conversation,
                    approvedIDs: approvedIDs, limits: limits, context: context
                )
                try Task.checkCancellation()
            } catch {
                if ChatExecutionUtilities.isCancellation(error) {
                    failBeforeGeneration(String(localized: "已停止生成"), status: .cancelled)
                } else {
                    guard self.sessionStore.activeGenerationToken(for: convID) == token else { return }
                    onKnowledgeFailure?()
                    failBeforeGeneration(error.localizedDescription, status: .failed)
                }
                return
            }

            let usesKnowledge = !slots.contains { $0.message.assistanceMetadata.omittedKnowledge } && !approvedIDs.isEmpty
            let workingSlots = slots

            if let searchQuery, let primaryMessage = workingSlots.first?.message {
                let searchResult = await TurnEvidenceLoader.loadPreFlightWebSearch(
                    query: searchQuery,
                    conversationID: convID,
                    messageID: primaryMessage.id,
                    context: context,
                    search: self.search,
                    destination: searchDestination
                )
                switch searchResult {
                case .succeeded(let evidence):
                    for slot in slots where ChatExecutionUtilities.isAlive(slot.message) {
                        var meta = slot.message.assistanceMetadata
                        meta.search = evidence
                        slot.message.assistanceMetadata = meta
                    }
                    if let lastIdx = workingHistory.indices.last {
                        let oldLast = workingHistory[lastIdx]
                        let augmented = oldLast.content.isEmpty
                            ? evidence.prompt
                            : (oldLast.content + "\n\n" + evidence.prompt)
                        workingHistory[lastIdx] = LLMPromptMessage(
                            role: oldLast.role,
                            content: augmented,
                            attachments: oldLast.attachments
                        )
                    }
                case .failed(let errorText, let status):
                    failBeforeGeneration(errorText, status: status)
                    return
                }
            }

            let finalHistory = workingHistory
            var slotTasks: [Task<Void, Never>] = []
            slotTasks.reserveCapacity(workingSlots.count)
            for var slot in workingSlots {
                slot.approvedRecipientChecks = approvedRecipients
                slot.validateReviewedHistory = validateHistory
                slot.approvedNativeSearch = approvedNativeSearch
                slot.approvedFallbackEpoch = fallbackEpoch
                slot.approvedFallbackOnExtendedErrors = approvedFallbackOnExtendedErrors
                slot.approvedNativeSearchEpoch = nativeSearchEpoch
                if usesKnowledge || slot.tools.contains(where: { $0.name == "search_documents" }) {
                    slot.knowledgeChapterLimits = limits
                    slot.approvedKnowledgeIDs = approvedIDs
                }
                let slotCopy = slot
                slotTasks.append(Task { @MainActor in
                    _ = await self.runSlotWithFallback(
                        slot: slotCopy,
                        historySnapshot: finalHistory,
                        conversation: conversation,
                        providers: providers,
                        context: context
                    )
                })
            }
            let tasksToWait = slotTasks
            await withTaskCancellationHandler {
                for task in tasksToWait {
                    await task.value
                }
            } onCancel: {
                for task in tasksToWait {
                    task.cancel()
                }
            }

            guard self.sessionStore.activeGenerationToken(for: convID) == token else { return }
            for slot in slots { slot.restoreIfEmptyContinuation() }
            let saved = self.mutator.finishTurnLifecycle(
                conversation: conversation, context: context,
                replies: slots.map(\.message), appendedReply: appendedReply
            )
            self.sessionStore.finishGeneration(
                conversationID: convID,
                token: token,
                statuses: slots.map { ChatExecutionUtilities.outcomeStatus(of: $0.message) },
                liveActivity: self.liveActivity
            )

            guard saved, !Task.isCancelled else { return }
            if let personalMemory, slots.contains(where: { ChatExecutionUtilities.outcomeStatus(of: $0.message) == .succeeded }) {
                self.jobs.schedulePersonalMemory(personalMemory, in: context)
            }
            if let expectedTitle = expectedTitleForAutoGenerate, ChatExecutionUtilities.isAlive(conversation) {
                self.jobs.scheduleAutoTitleGeneration(
                    for: conversation,
                    providers: providers,
                    context: context,
                    expectedUnchangedTitle: expectedTitle
                )
            }
            if ChatExecutionUtilities.isAlive(conversation), slots.allSatisfy({ $0.message.assistanceMetadata.historySelection == nil }) {
                self.jobs.scheduleRollingSummaryIfNeeded(
                    for: conversation,
                    providers: providers,
                    context: context,
                    automaticAIPlan: backgroundRecipients
                )
                self.jobs.scheduleFriendMemoryExtractionIfNeeded(
                    for: conversation,
                    providers: providers,
                    context: context,
                    automaticAIPlan: backgroundRecipients
                )
            }
        }
    }

    func runSlotWithFallback(
        slot: StreamSlot,
        historySnapshot: [LLMPromptMessage],
        conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) async {
        let message = slot.message
        let messageID = message.id
        let conversationID = conversation.id
        let generation = sessionStore.activeGenerationToken(for: conversationID)
        defer {
            tools.clearToolCallControlState(in: conversationID)
            if sessionStore.activeGenerationToken(for: conversationID) == generation {
                sessionStore.finishSlot(messageID: messageID, conversationID: conversationID)
            }
        }
        let operationID = UUID()
        var attemptNumber = 1

        let preferEnglishBookPrompt = slot.bookTurn != nil && PromptLanguageDetector.prefersEnglish(
            in: ConversationTree.activeMessages(in: conversation)
        )
        var groundedHistory = historySnapshot
        if let turn = slot.bookTurn {
            do {
                guard ChatExecutionUtilities.isAlive(message),
                      ChatExecutionUtilities.isAlive(conversation),
                      turn.matches(conversation, target: slot.candidates.first) else { throw BookImportError.unavailable }
                let book = try BookLibrary.source(for: turn.friend, in: context)
                let manifest = book.chapterManifest
                let evidence = try await BookReferenceSearch.shared.reference(
                    for: turn.friend,
                    manifest: manifest,
                    question: turn.question
                )
                try Task.checkCancellation()
                guard ChatExecutionUtilities.isAlive(message),
                      ChatExecutionUtilities.isAlive(conversation),
                      turn.matches(conversation, target: slot.candidates.first),
                      let i = groundedHistory.lastIndex(where: { $0.role == .user }) else { throw BookImportError.unavailable }
                let original = groundedHistory[i]
                groundedHistory[i] = LLMPromptMessage(
                    role: .user,
                    content: original.content + "\n\n" + (try evidence.referenceText(preferEnglish: preferEnglishBookPrompt)),
                    attachments: original.attachments
                )
                message.assistanceMetadata.bookReply = evidence
            } catch {
                if ChatExecutionUtilities.isAlive(message) {
                    message.errorMessage = ChatExecutionUtilities.isCancellation(error)
                        ? String(localized: "已停止生成")
                        : error.localizedDescription
                    message.isStreaming = false
                }
                return
            }
        }

        for (candidateIndex, target) in slot.candidates.enumerated() {
            guard ChatExecutionUtilities.isAlive(message) else { return }

            guard let provider = providers.first(where: { $0.id == target.providerID && $0.isEnabled && !$0.isDeleted }),
                  let currentSpec = provider.enabledModels.first(where: { $0.id == target.modelID }),
                  !slot.requiresVision || currentSpec.supportsVision else {
                if candidateIndex + 1 < slot.candidates.count { continue }
                message.errorMessage = LLMError.unavailableModel.localizedDescription
                message.isStreaming = false
                return
            }

            let apiKey = provider.apiKey
            let extraKeys = provider.extraAPIKeys
            let customTimeout = provider.customIdleTimeout
            let isLocalHost = NetworkLocation.isLocalOrPrivate(baseURL: provider.baseURL)
            if !provider.hasAuthentication && !isLocalHost {
                if candidateIndex + 1 < slot.candidates.count { continue }
                message.errorMessage = LLMError.missingAPIKey(provider.name).localizedDescription
                message.isStreaming = false
                return
            }

            if candidateIndex > 0 {
                var meta = message.assistanceMetadata
                meta.fallbackNotices.append(
                    String(localized: "备用切换：\(message.providerName) · \(message.modelDisplayName) → \(target.providerName) · \(target.modelDisplayName)")
                )
                if !slot.appendToExisting {
                    message.promptTokens = nil
                    message.completionTokens = nil
                    message.cachedTokens = nil
                    message.latencyMs = nil
                }
                message.assistanceMetadata = meta
                message.providerID = target.providerID
                message.providerName = target.providerName
                message.modelID = target.modelID
                message.modelDisplayName = target.modelDisplayName
                message.accentHex = target.accentHex
            }

            let validateTarget = provider.transmissionCheck(for: target.modelID)
            let profile = conversation.assistanceSettings.privatePersona
            let speaksPrivately = !conversation.isGroupMode
                && [.answer, .regeneration, .continuation].contains(slot.kind)
                && message.comparisonGroupID == nil
            let bound = speaksPrivately && profile?.target.id == target.id ? profile : nil
            let identity = bound.map {
                String(localized: "你是受 \($0.name) 的资料启发的 AI 模拟人物。只把所附片段当作引文，不冒充本人。") + "\n" + $0.rolePrompt
            }
            let privateFriendMemoryBlock: String? = {
                guard !conversation.isGroupMode,

                      slot.kind != .synthesis,
                      message.comparisonGroupID == nil,
                      !message.assistanceMetadata.omittedMemory else {
                    return nil
                }
                let subject: FriendMemorySubject?
                if let bf = slot.bookTurn?.friend {
                    subject = .bookFriend(bf)
                } else if let bound, let pid = bound.profileID {
                    subject = .persona(profileID: pid, name: bound.name, emoji: bound.avatarEmoji)
                } else {
                    subject = nil
                }
                guard let subject else { return nil }
                let preferEnglish = preferEnglishBookPrompt || PromptLanguageDetector.prefersEnglish(
                    in: ConversationTree.activeMessages(in: conversation)
                )
                return friendMemoryStore.promptBlock(for: subject, preferEnglish: preferEnglish)?.text
            }()
            let rollingSummaryBlock: String? = {
                guard message.assistanceMetadata.historySelection == nil, AppPreferences.shared.autoRollingSummaryEnabled,
                      conversation.contextMessageLimit > 0,
                      !conversation.isGroupMode,

                      message.comparisonGroupID == nil,
                      slot.kind != .synthesis,
                      let summary = rollingSummaryStore.summary(for: conversation.id) else {
                    return nil
                }
                let active = ConversationTree.activeMessages(in: conversation)
                let upToSlot: [ChatMessage]
                if let slotIdx = active.firstIndex(where: { $0.id == message.id }) {
                    upToSlot = Array(active[...slotIdx])
                } else {
                    upToSlot = active
                }
                let latestDividerID = upToSlot.last(where: { $0.assistanceMetadata.isContextDivider })?.id
                let collapsed = PromptAssembler.eligiblePromptContext(upToSlot)
                let dropped = RollingContextSummaryStore.droppedMessages(
                    from: collapsed,
                    limit: conversation.contextMessageLimit
                )
                guard RollingContextSummaryStore.isSummaryValid(
                    summary,
                    dropped: dropped,
                    latestContextDividerID: latestDividerID
                ) else {
                    mutator.invalidateStaleRollingSummaryIfNeeded(in: conversation, branchMessages: active)
                    return nil
                }
                return RollingContextSummaryStore.promptBlock(for: summary)
            }()
            let rawSystemPrompt = [
                slot.systemPromptOverride ?? conversation.systemPrompt,
                identity,
                slot.bookTurn?.friend.systemInstruction(preferEnglish: preferEnglishBookPrompt),
                privateFriendMemoryBlock,
                rollingSummaryBlock
            ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            let renderedSystemPrompt = PromptTemplateEngine.renderChatSystemPrompt(rawSystemPrompt, target: target)
            let shouldEnableCache = conversation.assistanceSettings.enablePromptCaching
                && slot.kind != .synthesis

            var workingHistory = groundedHistory
            if speaksPrivately, profile != nil {
                if !slot.appendToExisting {
                    message.assistanceMetadata.isPersonaSimulation = bound != nil
                    message.assistanceMetadata.privateSpeaker = bound.map(PersonaByline.init)
                    message.assistanceMetadata.personaExcerpts = nil
                } else if let bound {
                    message.assistanceMetadata.isPersonaSimulation = true
                    if message.assistanceMetadata.privateSpeaker == nil { message.assistanceMetadata.privateSpeaker = PersonaByline(bound) }
                }
                if let bound, let i = workingHistory.lastIndex(where: { $0.role == .user }) {
                    let turn = workingHistory[i]
                    let topic = slot.kind == .continuation ? workingHistory[..<i].last(where: { $0.role == .user })?.content : turn.content
                    let samples = PersonaMaterials.excerpts(bound.persona?.materials ?? [], topic: topic ?? turn.content)
                    if let references = PersonaMaterials.referenceBlock(samples) {
                        workingHistory[i] = LLMPromptMessage(role: .user, content: turn.content + "\n\n" + references, attachments: turn.attachments)
                        message.assistanceMetadata.appendPersonaExcerpts(samples)
                    }
                }
            }
            var toolReferences = ToolResultReferences()
            if AppPreferences.shared.deduplicateToolResults,
               let evidence = message.assistanceMetadata.knowledgeEvidence?.forAutomaticPrompt,
               !evidence.passages.isEmpty {
                let evidenceText = evidence.promptText()
                if workingHistory.contains(where: { $0.content.contains(evidenceText) }) {
                    toolReferences.passages = evidence.passages
                }
            }
            let toolRoundLimit = AppPreferences.shared.toolRoundLimit
            var toolRound = 0
            var remainingToolCalls = AgentToolRunner.maxCallsPerTurn
            var remainingSearches = AgentToolRunner.maxSearchesPerTurn

            roundLoop: while true {
                let roundKind: RequestKind = toolRound == 0 ? slot.kind : .agentTool
                let effectiveTemperature: Double?
                if let customTemp = slot.temperatureOverride {
                    effectiveTemperature = customTemp
                } else if slot.kind == .synthesis {
                    effectiveTemperature = 0.2
                } else {
                    effectiveTemperature = conversation.useCustomTemperature ? conversation.temperature : nil
                }
                var request = LLMChatRequest(
                    providerName: provider.name,
                    protocolType: provider.protocolType,
                    baseURL: provider.baseURL,
                    apiKey: apiKey,
                    apiKeys: extraKeys,
                    customHeaders: provider.resolvedCustomHeaders,
                    modelID: target.modelID,
                    supportsReasoning: currentSpec.supportsReasoning,
                    systemPrompt: renderedSystemPrompt,
                    messages: !shouldEnableCache && toolRound >= 2 && !workingHistory.contains(where: { !$0.responsesToolOutput.isEmpty })
                        ? toolReferences.compactHistory(workingHistory) : workingHistory,
                    temperature: effectiveTemperature,
                    topP: slot.kind == .synthesis ? 1.0 : conversation.topP,
                    maxOutputTokens: conversation.maxOutputTokens > 0 ? conversation.maxOutputTokens : nil,
                    enableThinking: slot.kind == .synthesis ? false : conversation.enableThinking,
                    thinkingBudgetTokens: conversation.thinkingBudgetTokens,
                    enablePromptCaching: shouldEnableCache,
                    enableNativeSearch: slot.kind != .synthesis && !conversation.isGroupMode && slot.approvedNativeSearch
                        && conversation.assistanceSettings.enableNativeGrounding,
                    idleTimeoutSeconds: customTimeout,
                    tools: toolRound < toolRoundLimit && conversation.assistanceSettings.enableAgentTools
                        && !conversation.isGroupMode ? slot.tools : []
                )
                let requiresTools = !request.tools.isEmpty || toolRound > 0
                let requiresNativeSearch = request.enableNativeSearch
                request.chatGPTPlanToken = provider.planToken
                request.validateBeforeSending = { [weak conversation] in
                    try validateTarget()
                    try slot.validateReviewedHistory?()
                    try slot.validateMemory?()
                    if let checks = slot.approvedRecipientChecks {
                        guard let check = checks[target.id] else { throw AppCompliance.RequestChanged() }
                        try check()
                    }
                    if candidateIndex > 0 || slot.startsWithFallback {
                        guard let conversation, conversation.fallbackAuthorizationEpoch == slot.approvedFallbackEpoch,
                              conversation.assistanceSettings.fallbackEnabled,
                              conversation.assistanceSettings.fallbackTargets.prefix(AssistancePolicy.maxFallbackTargets)
                                  .contains(where: { $0.id == target.id }) else { throw AppCompliance.RequestChanged() }
                    }
                    if requiresNativeSearch {
                        guard let conversation, conversation.nativeSearchAuthorizationEpoch == slot.approvedNativeSearchEpoch,
                              conversation.assistanceSettings.enableNativeGrounding else { throw AppCompliance.RequestChanged() }
                    }
                    if let allowed = slot.approvedKnowledgeIDs {
                        guard let conversation, Set(conversation.assistanceSettings.knowledgeVolumeIDs) == allowed,
                              try allowed.allSatisfy({ try BookLibrary.find($0, in: context) != nil }) else { throw BookImportError.unavailable }
                    }
                    if let limits = slot.knowledgeChapterLimits {
                        guard let conversation, ChatExecutionUtilities.isAlive(conversation), conversation.readingChapterLimits == limits else {
                            throw BookImportError.unavailable
                        }
                    }
                    if let turn = slot.bookTurn {
                        guard let conversation, ChatExecutionUtilities.isAlive(conversation), turn.matches(conversation, target: target),
                              try BookLibrary.find(turn.friend.bookID, in: context) != nil else { throw BookImportError.unavailable }
                    }
                    if requiresTools {
                        guard let conversation, ChatExecutionUtilities.isAlive(conversation), conversation.assistanceSettings.enableAgentTools,
                              !conversation.isGroupMode else { throw LLMError.unavailableTool }
                    }
                }
                do { try request.validateBeforeSending?() } catch {
                    if toolRound == 0 && candidateIndex + 1 < slot.candidates.count, case LLMError.unavailableModel = error {
                        break roundLoop
                    }
                    message.errorMessage = error.localizedDescription
                    message.isStreaming = false
                    return
                }

                let outcome = await SingleTurnRunner.runCandidateStream(
                    request: request,
                    target: target,
                    spec: currentSpec,
                    kind: roundKind,
                    operationID: operationID,
                    attemptNumber: &attemptNumber,
                    conversationID: conversation.id,
                    appendToExisting: slot.appendToExisting || toolRound > 0,
                    into: message,
                    context: context,
                    sessionStore: sessionStore,
                    stream: stream
                )

                switch outcome {
                case .completed(let toolTurn):
                    if let toolTurn, toolRound < toolRoundLimit, ChatExecutionUtilities.isAlive(message) {
                        let toolCalls = toolTurn.toolCalls
                        let searches = toolCalls.filter { $0.name == "web_search" }.count
                        guard toolCalls.count <= remainingToolCalls, searches <= remainingSearches else {
                            message.errorMessage = String(localized: "本轮工具调用已达上限。")
                            message.isStreaming = false
                            return
                        }
                        remainingToolCalls -= toolCalls.count
                        remainingSearches -= searches
                        workingHistory.append(toolTurn)
                        let currentRound = toolRound + 1
                        let activeSlot = sessionStore.slotState(for: messageID)
                        let queuedStubs = toolCalls.map { ToolExecutionCoordinator.makeInitialQueuedRecord(for: $0, round: currentRound) }
                        activeSlot?.beginToolRound(entries: queuedStubs)
                        liveActivity.update(
                            conversationID: conversationID,
                            phaseText: String(localized: "正在调用工具…"),
                            phase: .generating,
                            previewSnippet: nil
                        )
                        var cancelledDuringTools = false
                        for call in toolCalls {
                            if Task.isCancelled {
                                cancelledDuringTools = true
                                break
                            }
                            do { try validateTarget() } catch {
                                message.errorMessage = error.localizedDescription
                                message.isStreaming = false
                                return
                            }
                            guard conversation.assistanceSettings.enableAgentTools,
                                  !conversation.isGroupMode else {
                                message.errorMessage = LLMError.unavailableTool.localizedDescription
                                message.isStreaming = false
                                return
                            }
                            if tools.consumeSkippedToolCall(id: call.id, in: conversationID) {
                                let skippedRecord = ToolExecutionCoordinator.makeSkippedRecord(for: call, round: currentRound)
                                activeSlot?.upsertToolCall(skippedRecord)
                                if ChatExecutionUtilities.isAlive(message) {
                                    var meta = message.assistanceMetadata
                                    meta.toolCalls.append(skippedRecord)
                                    message.assistanceMetadata = meta
                                }
                                workingHistory.append(LLMPromptMessage(
                                    role: .tool,
                                    content: #"{"error":"Skipped by user"}"#,
                                    toolCallID: call.id,
                                    toolName: call.name
                                ))
                                continue
                            }
                            let exec = await tools.execute(
                                call: call,
                                conversation: conversation,
                                message: message,
                                context: context,
                                userProvidedURLs: slot.userProvidedURLs,
                                approvedKnowledgeIDs: slot.approvedKnowledgeIDs ?? [],
                                round: currentRound,
                                operationID: operationID,
                                slotState: activeSlot,
                                liveActivity: liveActivity
                            )
                            if Task.isCancelled || !ChatExecutionUtilities.isAlive(conversation) || !ChatExecutionUtilities.isAlive(message) {
                                cancelledDuringTools = true
                                break
                            }
                            workingHistory.append(LLMPromptMessage(
                                role: .tool,
                                content: AppPreferences.shared.deduplicateToolResults
                                    ? toolReferences.content(for: exec, call: call) : exec.toolOutputJSON,
                                toolCallID: call.id,
                                toolName: call.name
                            ))
                        }
                        if cancelledDuringTools || !ChatExecutionUtilities.isAlive(conversation) || !ChatExecutionUtilities.isAlive(message) {
                            if ChatExecutionUtilities.isAlive(message) {
                                if message.content.isEmpty && message.reasoningContent.isEmpty && message.attachments.isEmpty {
                                    message.errorMessage = String(localized: "已停止生成")
                                }
                                message.isStreaming = false
                            }
                            return
                        }
                        liveActivity.update(
                            conversationID: conversationID,
                            phaseText: String(localized: "正在生成…"),
                            phase: .generating,
                            previewSnippet: nil
                        )
                        if !message.content.isEmpty && !message.content.hasSuffix("\n") {
                            message.content.append("\n\n")
                            sessionStore.slotState(for: messageID)?.appendContent("\n\n")
                        }
                        toolRound += 1
                        attemptNumber += 1
                        continue roundLoop
                    }
                    if ChatExecutionUtilities.isAlive(message) {
                        message.isStreaming = false
                    }
                    return

                case .failed(let error, let receivedOutput, let hadAbnormalFinish):
                    let hasMoreBackups = candidateIndex + 1 < slot.candidates.count
                    if toolRound == 0 && hasMoreBackups && AssistancePolicy.mayFallback(
                        error,
                        receivedOutput: receivedOutput,
                        abnormalFinish: hadAbnormalFinish,
                        includeExtendedErrors: slot.approvedFallbackOnExtendedErrors
                    ) {
                        attemptNumber += 1
                        break roundLoop
                    }
                    guard ChatExecutionUtilities.isAlive(message) else { return }
                    if ChatExecutionUtilities.isCancellation(error) {
                        if message.content.isEmpty && message.reasoningContent.isEmpty && message.attachments.isEmpty {
                            message.errorMessage = String(localized: "已停止生成")
                        }
                    } else {
                        message.errorMessage = error.localizedDescription
                    }
                    message.isStreaming = false
                    return
                }
            }
        }
    }
}
