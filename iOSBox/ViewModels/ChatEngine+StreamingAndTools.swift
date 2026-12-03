import Foundation
import SwiftData

extension ChatEngine {
    // MARK: - External Webpage Approval Gate

    func pendingWebpageApproval(in conversationID: UUID) -> PendingWebpageApproval? {
        pendingWebpageApprovals.first { $0.conversationID == conversationID }
    }

    func cancelWebpageApprovals(in conversationID: UUID) {
        for request in pendingWebpageApprovals where request.conversationID == conversationID {
            resolvePendingWebpageApproval(id: request.id, decision: .deny, rememberHost: false)
        }
    }

    func resolvePendingWebpageApproval(id: UUID, decision: WebpageApprovalDecision, rememberHost: Bool) {
        guard let index = pendingWebpageApprovals.firstIndex(where: { $0.id == id }) else { return }
        let pending = pendingWebpageApprovals.remove(at: index)
        if rememberHost, decision == .allow {
            if let serverID = pending.mcpServerID {
                approvedMCPServersByConversation[pending.conversationID, default: [:]][serverID] = pending.url
            } else if pending.searchQuery == nil {
                approvedWebpageHostsByConversation[pending.conversationID, default: []].insert(URLReader.requestIdentity(pending.url))
            }
        }
        pending.continuation.resume(returning: decision)
    }

    func requestMCPToolApproval(for request: MCPToolApprovalRequest, conversationID: UUID) async -> WebpageApprovalDecision {
        if approvedMCPServersByConversation[conversationID]?[request.serverID] == request.endpointURL {
            return .allow
        }
        let promptID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .deny)
                    return
                }
                pendingWebpageApprovals.append(PendingWebpageApproval(
                    id: promptID,
                    conversationID: conversationID,
                    url: request.endpointURL,
                    mcpToolTitle: "\(request.serverName) · \(request.toolName)",
                    mcpToolDetail: request.argumentsPreview,
                    mcpServerID: request.serverID,
                    continuation: continuation
                ))
            }
        } onCancel: {
            Task { @MainActor in
                self.resolvePendingWebpageApproval(id: promptID, decision: .deny, rememberHost: false)
            }
        }
    }

    func requestWebpageApproval(for url: URL, conversationID: UUID, searchQuery: String? = nil) async -> WebpageApprovalDecision {
        if searchQuery == nil, let custom = customWebpageApprovalHandler {
            return await custom(url, conversationID)
        }
        if searchQuery == nil, approvedWebpageHostsByConversation[conversationID]?.contains(URLReader.requestIdentity(url)) == true {
            return .allow
        }

        let promptID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .deny)
                    return
                }
                pendingWebpageApprovals.append(PendingWebpageApproval(
                    id: promptID, conversationID: conversationID, url: url, searchQuery: searchQuery, continuation: continuation
                ))
            }
        } onCancel: {
            Task { @MainActor in
                self.resolvePendingWebpageApproval(id: promptID, decision: .deny, rememberHost: false)
            }
        }
    }

    private func reloadKnowledgeSnapshots(
        volumeIDs: [UUID],
        conversationID: UUID
    ) -> [KnowledgeDocumentSnapshot] {
        guard let ctx = activeGenerations[conversationID]?.context else { return [] }
        return ProjectKnowledgeSearch.snapshots(for: volumeIDs, in: ctx, skipCachedIn: nil)
    }

    // MARK: - Streaming & Multi-Round Tool Execution

    func launchStreamingTasks(
        slots: [StreamSlot],
        historySnapshot: [LLMPromptMessage],
        searchQuery: String?,
        conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        expectedTitleForAutoGenerate: AutoTitleApproval? = nil,
        appendedReply: ChatMessage? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil
    ) {
        let convID = conversation.id
        let token = UUID()
        activeConversationIDs.insert(convID)
        sessionStore.session(for: convID).isGenerating = true

        let limits = conversation.readingChapterLimits
        let approvedIDs = Set(conversation.assistanceSettings.knowledgeVolumeIDs)
        let outputIDs = Set(slots.map { $0.message.id })
        let reviewed = ConversationTree.reviewSnapshot(in: conversation).filter { !outputIDs.contains($0.id) }
        let validateHistory: @MainActor @Sendable () throws -> Void = { [weak conversation] in
            guard let conversation, Self.isAlive(conversation),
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
        let backgroundRecipients = automaticAIPlan ?? automaticAIRecipientPlan(
            in: conversation, providers: providers, answerTargets: slots.flatMap(\.candidates),
            omitMemory: slots.allSatisfy { $0.message.assistanceMetadata.omittedMemory }
        )
        let masterTask = Task { @MainActor in
            var workingHistory = historySnapshot

            let firstLabel = slots.first?.candidates.first?.modelDisplayName ?? "AI"
            LiveActivityCoordinator.shared.start(
                conversationID: convID,
                chatTitle: conversation.title,
                modeBadge: slots.count > 1 ? String(localized: "并发对比") : String(localized: "对话"),
                speakerOrModel: firstLabel,
                phaseText: String(localized: "正在生成…"),
                totalTurns: slots.count
            )

            let usesKnowledge = !slots.contains { $0.message.assistanceMetadata.omittedKnowledge } && !approvedIDs.isEmpty
            let isSynthesisTurn = slots.allSatisfy { $0.kind == .synthesis || $0.message.isSynthesis }
            let isContinuationTurn = slots.allSatisfy { $0.kind == .continuation || $0.appendToExisting }
            if !isSynthesisTurn && usesKnowledge {
                if isContinuationTurn {
                    if let saved = slots.compactMap({ $0.message.assistanceMetadata.knowledgeEvidence }).first {
                        var existingKB = saved.forAutomaticPrompt
                        existingKB.passages = existingKB.passages.filter { passage in
                            guard approvedIDs.contains(passage.volumeID), let index = passage.chapterIndex, index >= 0,
                                  index <= (limits[passage.volumeID] ?? Int.max),
                                  let book = try? BookLibrary.find(passage.volumeID, in: context),
                                  let original = book.chapterText(at: index) else { return false }
                            return original.contains(passage.excerpt)
                        }
                        if !existingKB.passages.isEmpty {
                            let targetIdx = workingHistory.dropLast().lastIndex(where: { $0.role == .user })
                                ?? workingHistory.indices.last
                            if let targetIdx {
                                let targetMsg = workingHistory[targetIdx]
                                workingHistory[targetIdx] = LLMPromptMessage(
                                    role: targetMsg.role,
                                    content: (targetMsg.content.isEmpty ? "" : targetMsg.content + "\n\n") + existingKB.promptText(),
                                    attachments: targetMsg.attachments
                                )
                            }
                        }
                    } else if let contMsg = slots.first?.message {
                        let active = ConversationTree.activeMessages(in: conversation)
                        let cutoff = active.firstIndex(where: { $0.id == contMsg.id }).map { Array(active[..<$0]) } ?? active
                        let originalQuestion = self.bookQuestion(in: cutoff)
                        if !originalQuestion.isEmpty,
                           let kbEv = try? await ProjectKnowledgeSearch.retrieve(
                               volumeIDs: Array(approvedIDs),
                               in: context,
                               query: originalQuestion,
                               maxPassages: AppPreferences.shared.automaticPassageLimit,
                               chapterLimits: limits
                           ),
                           !kbEv.passages.isEmpty {
                            for slot in slots where Self.isAlive(slot.message) && slot.message.assistanceMetadata.knowledgeEvidence == nil {
                                var meta = slot.message.assistanceMetadata
                                meta.knowledgeEvidence = kbEv
                                slot.message.assistanceMetadata = meta
                            }
                            let targetIdx = workingHistory.dropLast().lastIndex(where: { $0.role == .user })
                                ?? workingHistory.indices.last
                            if let targetIdx {
                                let targetMsg = workingHistory[targetIdx]
                                workingHistory[targetIdx] = LLMPromptMessage(
                                    role: targetMsg.role,
                                    content: (targetMsg.content.isEmpty ? "" : targetMsg.content + "\n\n") + kbEv.promptText(),
                                    attachments: targetMsg.attachments
                                )
                            }
                        }
                    }
                } else {
                    let question = workingHistory.last(where: { $0.role == .user })?.content ?? ""
                    if let kbEv = try? await ProjectKnowledgeSearch.retrieve(
                        volumeIDs: Array(approvedIDs),
                        in: context,
                        query: question,
                        maxPassages: AppPreferences.shared.automaticPassageLimit,
                        chapterLimits: limits
                    ) {
                        for slot in slots where Self.isAlive(slot.message) {
                            var meta = slot.message.assistanceMetadata
                            meta.knowledgeEvidence = kbEv
                            slot.message.assistanceMetadata = meta
                        }
                        if !kbEv.passages.isEmpty, let lastIdx = workingHistory.indices.last {
                            let oldLast = workingHistory[lastIdx]
                            workingHistory[lastIdx] = LLMPromptMessage(
                                role: oldLast.role,
                                content: (oldLast.content.isEmpty ? "" : oldLast.content + "\n\n") + kbEv.promptText(),
                                attachments: oldLast.attachments
                            )
                        }
                    }
                }
            }

            let workingSlots = slots

            if let searchQuery, let primaryMessage = workingSlots.first?.message {
                let searchStart = ContinuousClock.now
                let searchRecord = RequestRecord(
                    target: WebSearchClient.ledgerTarget,
                    spec: nil,
                    conversationID: convID,
                    messageID: primaryMessage.id,
                    kind: .webSearch
                )
                context.insert(searchRecord)

                do {
                    let evidence = try await self.search(searchQuery)
                    try Task.checkCancellation()
                    searchRecord.finish(.succeeded, elapsedMs: Self.milliseconds(searchStart.duration(to: .now)))

                    for slot in slots where Self.isAlive(slot.message) {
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
                } catch {
                    let elapsed = Self.milliseconds(searchStart.duration(to: .now))
                    if Self.isCancellation(error) {
                        searchRecord.finish(.cancelled, elapsedMs: elapsed)
                        for slot in slots where Self.isAlive(slot.message) {
                            slot.message.errorMessage = String(localized: "已停止生成")
                            slot.message.isStreaming = false
                        }
                    } else {
                        if let code = (error as? SearchError)?.httpStatusCode {
                            searchRecord.httpStatus = code
                        }
                        searchRecord.finish(.failed, elapsedMs: elapsed)
                        for slot in slots where Self.isAlive(slot.message) {
                            slot.message.errorMessage = error.localizedDescription
                            slot.message.isStreaming = false
                        }
                    }
                    if Self.isAlive(conversation) {
                        conversation.updatedAt = Date()
                        try? context.save()
                    }
                    self.finishGeneration(conversationID: convID, token: token, statuses: [searchRecord.status])
                    return
                }
            }

            let finalHistory = workingHistory
            var slotTasks: [Task<Void, Never>] = []
            slotTasks.reserveCapacity(workingSlots.count)
            for var slot in workingSlots {
                slot.approvedRecipientChecks = approvedRecipients
                slot.validateReviewedHistory = validateHistory
                if usesKnowledge || !slot.tools.isEmpty {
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

            if Self.isAlive(conversation) {
                self.jobScheduler.finishTurnLifecycle(conversation: conversation, context: context, appendedReply: appendedReply)
            }
            self.finishGeneration(conversationID: convID, token: token, statuses: slots.map { Self.outcomeStatus(of: $0.message) })

            guard !Task.isCancelled else { return }
            if let expectedTitle = expectedTitleForAutoGenerate, Self.isAlive(conversation) {
                self.scheduleAutoTitleGeneration(
                    for: conversation,
                    providers: providers,
                    context: context,
                    expectedUnchangedTitle: expectedTitle
                )
            }
            if Self.isAlive(conversation) {
                self.scheduleRollingSummaryIfNeeded(for: conversation, providers: providers, context: context,
                                                    automaticAIPlan: backgroundRecipients)
                self.scheduleFriendMemoryExtractionIfNeeded(for: conversation, providers: providers, context: context,
                                                           automaticAIPlan: backgroundRecipients)
            }
        }

        activeGenerations[convID] = ActiveGeneration(token: token, task: masterTask, context: context)
        updateBackgroundExecution()
    }

    @discardableResult
    func runSlotWithFallback(
        slot: StreamSlot,
        historySnapshot: [LLMPromptMessage],
        conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) async -> GroupTurnDirective? {
        let message = slot.message
        let operationID = UUID()
        var attemptNumber = 1

        let preferEnglishBookPrompt = slot.bookTurn != nil && GroupDiscussionCoordinator.prefersEnglishPrompts(
            in: ConversationTree.activeMessages(in: conversation)
        )
        var groundedHistory = historySnapshot
        if let turn = slot.bookTurn {
            do {
                guard Self.isAlive(message), Self.isAlive(conversation), turn.matches(conversation, target: slot.candidates.first) else { throw BookImportError.unavailable }
                let book = try BookLibrary.source(for: turn.friend, in: context)
                let manifest = book.chapterManifest
                let evidence = try await BookReferenceSearch.shared.reference(
                    for: turn.friend,
                    manifest: manifest,
                    question: turn.question
                )
                try Task.checkCancellation()
                guard Self.isAlive(message), Self.isAlive(conversation), turn.matches(conversation, target: slot.candidates.first),
                      let i = groundedHistory.lastIndex(where: { $0.role == .user }) else { throw BookImportError.unavailable }
                let original = groundedHistory[i]
                groundedHistory[i] = LLMPromptMessage(role: .user, content: original.content + "\n\n" + (try evidence.referenceText(preferEnglish: preferEnglishBookPrompt)),
                                                      attachments: original.attachments)
                message.assistanceMetadata.bookReply = evidence
            } catch {
                if Self.isAlive(message) {
                    message.errorMessage = Self.isCancellation(error) ? String(localized: "已停止生成") : error.localizedDescription
                    message.isStreaming = false
                }
                return nil
            }
        }

        for (candidateIndex, target) in slot.candidates.enumerated() {
            guard Self.isAlive(message) else { return nil }

            guard let provider = providers.first(where: { $0.id == target.providerID && $0.isEnabled && !$0.isDeleted }),
                  let currentSpec = provider.enabledModels.first(where: { $0.id == target.modelID }) else {
                if candidateIndex + 1 < slot.candidates.count { continue }
                message.errorMessage = LLMError.unavailableModel.localizedDescription
                message.isStreaming = false
                return nil
            }

            let apiKey = provider.apiKey
            let extraKeys = provider.extraAPIKeys
            let customTimeout = provider.customIdleTimeout
            let isLocalHost = NetworkLocation.isLocalOrPrivate(baseURL: provider.baseURL)
            if !provider.hasAuthentication && !isLocalHost {
                if candidateIndex + 1 < slot.candidates.count { continue }
                message.errorMessage = LLMError.missingAPIKey(provider.name).localizedDescription
                message.isStreaming = false
                return nil
            }

            if candidateIndex > 0 {
                var meta = message.assistanceMetadata
                meta.fallbackNotices.append(
                    String(localized: "备用切换：\(message.providerName) · \(message.modelDisplayName) → \(target.providerName) · \(target.modelDisplayName)")
                )
                message.assistanceMetadata = meta
                message.providerID = target.providerID
                message.providerName = target.providerName
                message.modelID = target.modelID
                message.modelDisplayName = target.modelDisplayName
                message.accentHex = target.accentHex
            }

            let validateTarget = provider.transmissionCheck(for: target.modelID)
            let profile = conversation.assistanceSettings.privatePersona
            let speaksPrivately = !conversation.isGroupMode && !conversation.isArenaMode && [.answer, .regeneration, .continuation].contains(slot.kind) && message.comparisonGroupID == nil
            let bound = speaksPrivately && profile?.target.id == target.id ? profile : nil
            let identity = bound.map { String(localized: "你是受 \($0.name) 的资料启发的 AI 模拟人物。只把所附片段当作引文，不冒充本人。") + "\n" + $0.rolePrompt }
            let privateFriendMemoryBlock: String? = {
                guard !conversation.isGroupMode,
                      !conversation.isArenaMode,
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
                let preferEnglish = preferEnglishBookPrompt || GroupDiscussionCoordinator.prefersEnglishPrompts(
                    in: ConversationTree.activeMessages(in: conversation)
                )
                return self.friendMemoryStore.promptBlock(for: subject, preferEnglish: preferEnglish)?.text
            }()
            let rollingSummaryBlock: String? = {
                guard AppPreferences.shared.autoRollingSummaryEnabled,
                      conversation.contextMessageLimit > 0,
                      !conversation.isGroupMode,
                      !conversation.isArenaMode,
                      message.comparisonGroupID == nil,
                      slot.kind != .synthesis,
                      let summary = RollingContextSummaryStore.shared.summary(for: conversation.id) else {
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
                let collapsed = self.eligiblePromptContext(upToSlot)
                let dropped = RollingContextSummaryStore.droppedMessages(
                    from: collapsed,
                    limit: conversation.contextMessageLimit
                )
                guard RollingContextSummaryStore.isSummaryValid(
                    summary,
                    dropped: dropped,
                    latestContextDividerID: latestDividerID
                ) else {
                    self.invalidateStaleRollingSummaryIfNeeded(in: conversation, branchMessages: active)
                    return nil
                }
                return RollingContextSummaryStore.promptBlock(for: summary)
            }()
            let rawSystemPrompt = [slot.systemPromptOverride ?? conversation.systemPrompt, identity, slot.bookTurn?.friend.systemInstruction(preferEnglish: preferEnglishBookPrompt), privateFriendMemoryBlock, rollingSummaryBlock].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            let renderedSystemPrompt = PromptTemplateEngine.render(rawSystemPrompt, target: target)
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
            if AppPreferences.shared.deduplicateToolResults, let evidence = message.assistanceMetadata.knowledgeEvidence?.forAutomaticPrompt,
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
                    enableNativeSearch: slot.kind != .synthesis && !conversation.isGroupMode && conversation.assistanceSettings.enableNativeGrounding,
                    idleTimeoutSeconds: customTimeout,
                    tools: toolRound < toolRoundLimit && conversation.assistanceSettings.enableAgentTools
                        && !conversation.isGroupMode && !conversation.isArenaMode ? slot.tools : []
                )
                let requiresTools = !request.tools.isEmpty || toolRound > 0
                request.validateBeforeSending = { [weak conversation] in
                    try validateTarget()
                    try slot.validateReviewedHistory?()
                    if let checks = slot.approvedRecipientChecks {
                        guard let check = checks[target.id] else { throw AppCompliance.RequestChanged() }
                        try check()
                    }
                    if let allowed = slot.approvedKnowledgeIDs {
                        guard let conversation, Set(conversation.assistanceSettings.knowledgeVolumeIDs) == allowed,
                              try allowed.allSatisfy({ try BookLibrary.find($0, in: context) != nil }) else { throw BookImportError.unavailable }
                    }
                    if let limits = slot.knowledgeChapterLimits {
                        guard let conversation, Self.isAlive(conversation), conversation.readingChapterLimits == limits else {
                            throw BookImportError.unavailable
                        }
                    }
                    if let turn = slot.bookTurn {
                        guard let conversation, Self.isAlive(conversation), turn.matches(conversation, target: target),
                              try BookLibrary.find(turn.friend.bookID, in: context) != nil else { throw BookImportError.unavailable }
                    }
                    if requiresTools {
                        guard let conversation, Self.isAlive(conversation), conversation.assistanceSettings.enableAgentTools,
                              !conversation.isGroupMode, !conversation.isArenaMode else { throw LLMError.unavailableTool }
                    }
                }
                do { try request.validateBeforeSending?() } catch {
                    if toolRound == 0 && candidateIndex + 1 < slot.candidates.count, case LLMError.unavailableModel = error {
                        break roundLoop
                    }
                    message.errorMessage = error.localizedDescription
                    message.isStreaming = false
                    return nil
                }

                let outcome = await runCandidateStream(
                    request: request,
                    target: target,
                    spec: currentSpec,
                    kind: roundKind,
                    operationID: operationID,
                    attemptNumber: &attemptNumber,
                    conversationID: conversation.id,
                    appendToExisting: slot.appendToExisting || toolRound > 0,
                    groupSanitizer: slot.groupSanitizer,
                    into: message,
                    context: context
                )

                switch outcome {
                case .completed(let toolTurn, let groupDirective):
                    if let toolTurn, toolRound < toolRoundLimit, Self.isAlive(message) {
                        let toolCalls = toolTurn.toolCalls
                        let searches = toolCalls.filter { $0.name == "web_search" }.count
                        guard toolCalls.count <= remainingToolCalls, searches <= remainingSearches else {
                            message.errorMessage = String(localized: "本轮工具调用已达上限。")
                            message.isStreaming = false
                            return groupDirective
                        }
                        remainingToolCalls -= toolCalls.count
                        remainingSearches -= searches
                        workingHistory.append(toolTurn)
                        var cancelledDuringTools = false
                        for call in toolCalls {
                            if Task.isCancelled {
                                cancelledDuringTools = true
                                break
                            }
                            do { try validateTarget() } catch {
                                message.errorMessage = error.localizedDescription
                                message.isStreaming = false
                                return groupDirective
                            }
                            guard conversation.assistanceSettings.enableAgentTools,
                                  !conversation.isGroupMode, !conversation.isArenaMode else {
                                message.errorMessage = LLMError.unavailableTool.localizedDescription
                                message.isStreaming = false
                                return groupDirective
                            }
                            let exec = await executeToolCall(
                                call,
                                conversation: conversation,
                                message: message,
                                providers: providers,
                                context: context,
                                approvedKnowledgeIDs: slot.approvedKnowledgeIDs ?? [],
                                userProvidedURLs: slot.userProvidedURLs
                            )
                            if Task.isCancelled {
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
                        if cancelledDuringTools {
                            if Self.isAlive(message) {
                                if message.content.isEmpty && message.reasoningContent.isEmpty && message.attachments.isEmpty {
                                    message.errorMessage = String(localized: "已停止生成")
                                }
                                message.isStreaming = false
                            }
                            return groupDirective
                        }
                        if !message.content.isEmpty && !message.content.hasSuffix("\n") {
                            message.content.append("\n\n")
                        }
                        toolRound += 1
                        attemptNumber += 1
                        continue roundLoop
                    }
                    if Self.isAlive(message) {
                        message.isStreaming = false
                    }
                    return groupDirective

                case .failed(let error, let receivedOutput, let hadAbnormalFinish):
                    let hasMoreBackups = candidateIndex + 1 < slot.candidates.count
                    if toolRound == 0 && hasMoreBackups && AssistancePolicy.mayFallback(
                        error,
                        receivedOutput: receivedOutput,
                        abnormalFinish: hadAbnormalFinish,
                        includeExtendedErrors: conversation.assistanceSettings.fallbackOnExtendedErrors
                    ) {
                        attemptNumber += 1
                        break roundLoop
                    }
                    guard Self.isAlive(message) else { return nil }
                    if Self.isCancellation(error) {
                        if message.content.isEmpty && message.reasoningContent.isEmpty && message.attachments.isEmpty {
                            message.errorMessage = String(localized: "已停止生成")
                        }
                    } else {
                        message.errorMessage = error.localizedDescription
                    }
                    message.isStreaming = false
                    return nil
                }
            }
        }
        return nil
    }

    private func executeToolCall(
        _ call: LLMToolCall,
        conversation: Conversation,
        message: ChatMessage,
        providers: [ProviderConfig],
        context: ModelContext,
        approvedKnowledgeIDs: Set<UUID>,
        userProvidedURLs: Set<String>
    ) async -> AgentToolRunner.ExecutionOutput {
        let conversationID = conversation.id
        var approvalGate: (@Sendable (URL) async -> WebpageApprovalDecision)?
        if call.name == "read_webpage" {
            approvalGate = { @MainActor [weak self] url in
                guard let self else { return .deny }
                return await self.requestWebpageApproval(for: url, conversationID: conversationID)
            }
        }
        return await toolCoordinator.execute(
            call: call,
            conversation: conversation,
            message: message,
            context: context,
            userProvidedURLs: userProvidedURLs,
            approvedKnowledgeIDs: approvedKnowledgeIDs,
            searchHandler: { @MainActor [weak self, weak message, weak conversation] query in
                guard let self, let message, let conversation, Self.isAlive(message), Self.isAlive(conversation),
                      conversation.assistanceSettings.enableAgentTools else { throw LLMError.unavailableTool }
                guard let recipient = URL(string: "https://api.tavily.com/search"),
                      await self.requestWebpageApproval(for: recipient, conversationID: conversationID, searchQuery: query) == .allow else {
                    throw LLMError.unavailableTool
                }
                try Task.checkCancellation()
                guard Self.isAlive(conversation), Self.isAlive(message), conversation.assistanceSettings.enableAgentTools else {
                    throw LLMError.unavailableTool
                }
                return try await self.search(query)
            },
            webpageReader: self.webpageReader,
            reloadSnapshots: { [weak self] ids, convID in
                self?.reloadKnowledgeSnapshots(volumeIDs: ids, conversationID: convID) ?? []
            },
            approvalGate: approvalGate,
            mcpApprovalGate: { @MainActor [weak self] req in
                guard let self else { return .deny }
                return await self.requestMCPToolApproval(for: req, conversationID: conversationID)
            }
        )
    }

    private enum CandidateStreamResult {
        case completed(toolTurn: LLMPromptMessage?, groupDirective: GroupTurnDirective?)
        case failed(error: Error, receivedOutput: Bool, abnormalFinish: Bool)
    }

    private func runCandidateStream(
        request: LLMChatRequest,
        target: ResolvedModelTarget,
        spec: ModelSpec?,
        kind: RequestKind,
        operationID: UUID,
        attemptNumber: inout Int,
        conversationID: UUID,
        appendToExisting: Bool,
        groupSanitizer: GroupStreamSanitizer? = nil,
        into message: ChatMessage,
        context: ModelContext
    ) async -> CandidateStreamResult {
        let result = await SingleTurnRunner.runCandidateStream(
            request: request,
            target: target,
            spec: spec,
            kind: kind,
            operationID: operationID,
            attemptNumber: &attemptNumber,
            conversationID: conversationID,
            appendToExisting: appendToExisting,
            groupSanitizer: groupSanitizer,
            into: message,
            context: context,
            sessionStore: sessionStore,
            stream: stream
        )
        switch result {
        case .completed(let toolTurn, let groupDirective):
            return .completed(toolTurn: toolTurn, groupDirective: groupDirective)
        case .failed(let error, let receivedOutput, let abnormalFinish):
            return .failed(error: error, receivedOutput: receivedOutput, abnormalFinish: abnormalFinish)
        }
    }

    func scheduleRollingSummaryIfNeeded(
        for conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil,
        drainThrough: UUID? = nil
    ) {
        guard Self.isAlive(conversation), AppPreferences.shared.autoRollingSummaryEnabled,
              conversation.contextMessageLimit > 0,
              !conversation.isArenaMode,
              !conversation.isGroupMode else { return }

        let convID = conversation.id
        let useOnDevice = OnDeviceAssistantService.shouldUseForUtilityTasks
        let plan = automaticAIPlan ?? automaticAIRecipientPlan(
            in: conversation, providers: providers, answerTargets: [conversation.primaryTarget].compactMap { $0 }
        )
        let cloudFallback: (recipient: AutomaticAIRecipientPlan.Entry, provider: ProviderConfig, spec: ModelSpec, resolvedTarget: ResolvedModelTarget)? = {
            guard let recipient = plan.recipient(for: .rollingSummary, in: convID),
                  let target = rollingSummaryTarget(in: conversation, providers: providers),
                  let provider = providers.first(where: { $0.id == target.providerID && $0.hasConfiguredChatAPI }),
                  let spec = provider.enabledModels.first(where: { $0.id == target.modelID }),
                  recipient.authorizes(target, provider: provider) else {
                return nil
            }
            return (recipient, provider, spec, provider.makeTarget(for: spec))
        }()
        guard useOnDevice || cloudFallback != nil else { return }
        if let job = activeSummaryJobs[convID] {
            job.queued = { [weak self] endID in
                self?.scheduleRollingSummaryIfNeeded(for: conversation, providers: providers, context: context,
                                                     automaticAIPlan: plan, drainThrough: endID)
            }
            return
        }
        let active = ConversationTree.activeMessages(in: conversation)
        let latestDividerID = active.last(where: { $0.assistanceMetadata.isContextDivider })?.id
        let collapsed = eligiblePromptContext(active)
        let dropped = RollingContextSummaryStore.droppedMessages(from: collapsed, limit: conversation.contextMessageLimit)

        let rawExisting = RollingContextSummaryStore.shared.summary(for: conversation.id)
        let validExisting: RollingContextSummary?
        if let rawExisting {
            if RollingContextSummaryStore.isSummaryValid(rawExisting, dropped: dropped, latestContextDividerID: latestDividerID) {
                validExisting = rawExisting
            } else {
                RollingContextSummaryStore.shared.clear(for: conversation.id)
                validExisting = nil
            }
        } else {
            validExisting = nil
        }

        guard dropped.count >= 2 else { return }
        let offset = validExisting?.coveredMessageCount ?? 0
        let pending = dropped.dropFirst(offset)
        let minimum = AppPreferences.shared.batchRollingSummaries ? PromptHistoryWindow.summaryBatchSize : 1
        let finishingBatch = drainThrough.map { id in pending.contains { $0.id == id } } ?? false
        guard pending.count >= minimum || finishingBatch else { return }
        let batch = RollingContextSummaryStore.nextBatch(previousSummary: validExisting?.summaryText, messages: pending,
                                                        maximumCharacters: useOnDevice ? OnDeviceAssistantService.maxOnDeviceInputCharacters : nil)
        guard batch.count > 0 else { return }

        let contextLimit = conversation.contextMessageLimit
        let coveredCount = offset + batch.count
        let covered = Array(dropped.prefix(coveredCount))
        let lastID = dropped[coveredCount - 1].id
        let coveredIDs = covered.map(\.id)
        let expectedDigest = RollingContextSummaryStore.prefixDigest(for: covered)
        let expectedExisting = validExisting
        let remainingEnd = coveredCount < dropped.count ? dropped.last?.id : nil

        let validateConversationState: @MainActor @Sendable () throws -> Void = { [weak self, weak conversation] in
            guard let self, let conversation, Self.isAlive(conversation),
                  AppPreferences.shared.autoRollingSummaryEnabled,
                  conversation.contextMessageLimit == contextLimit,
                  !conversation.isArenaMode, !conversation.isGroupMode else {
                throw AppCompliance.RequestChanged()
            }
            let currentActive = ConversationTree.activeMessages(in: conversation)
            let currentDividerID = currentActive.last(where: { $0.assistanceMetadata.isContextDivider })?.id
            let currentCollapsed = self.eligiblePromptContext(currentActive)
            let currentDropped = RollingContextSummaryStore.droppedMessages(from: currentCollapsed, limit: contextLimit)
            guard currentDividerID == latestDividerID,
                  currentDropped.count >= coveredCount,
                  Array(currentDropped.prefix(coveredCount)).map(\.id) == coveredIDs,
                  RollingContextSummaryStore.prefixDigest(for: Array(currentDropped.prefix(coveredCount))) == expectedDigest else {
                throw AppCompliance.RequestChanged()
            }
        }

        let cloudRequestAndMeta: (request: LLMChatRequest, resolvedTarget: ResolvedModelTarget, spec: ModelSpec)? = cloudFallback.map { fallback in
            let effectiveReasoning = fallback.spec.supportsReasoning || ModelSpec.inferReasoningSupport(modelID: fallback.resolvedTarget.modelID)
            var request = LLMChatRequest(
                providerName: fallback.provider.name,
                protocolType: fallback.provider.protocolType,
                baseURL: fallback.provider.baseURL,
                apiKey: fallback.provider.apiKey,
                apiKeys: fallback.provider.extraAPIKeys,
                customHeaders: fallback.provider.resolvedCustomHeaders,
                modelID: fallback.resolvedTarget.modelID,
                supportsReasoning: effectiveReasoning,
                systemPrompt: RollingContextSummaryStore.systemInstruction,
                messages: [LLMPromptMessage(role: .user, content: batch.prompt)],
                temperature: effectiveReasoning ? nil : 0.2,
                topP: 1.0,
                maxOutputTokens: effectiveReasoning ? 2048 : 600,
                enableThinking: false,
                thinkingBudgetTokens: 1024,
                idleTimeoutSeconds: fallback.provider.customIdleTimeout
            )
            let validateTarget = fallback.provider.transmissionCheck(for: fallback.resolvedTarget.modelID)
            let recipient = fallback.recipient
            let provider = fallback.provider
            request.validateBeforeSending = { [weak self, weak conversation] in
                try validateTarget()
                try validateConversationState()
                guard let self, let conversation,
                      let currentTarget = self.rollingSummaryTarget(in: conversation, providers: providers),
                      recipient.authorizes(currentTarget, provider: provider) else {
                    throw AppCompliance.RequestChanged()
                }
            }
            return (request, fallback.resolvedTarget, fallback.spec)
        }
        let ledgerContext = context ?? conversation.modelContext
        let streamFn = self.stream
        let job = SummaryJob()
        activeSummaryJobs[convID] = job
        let summaryTask = Task { @MainActor [weak self] in
            var saved = false
            defer {
                if let self, self.activeSummaryJobs[convID] === job {
                    self.activeSummaryJobs.removeValue(forKey: convID)
                    self.activeSummaryTasks.removeValue(forKey: convID)
                    if let queued = job.queued {
                        queued(saved ? remainingEnd : nil)
                    } else if saved, let remainingEnd {
                        self.scheduleRollingSummaryIfNeeded(for: conversation, providers: providers, context: context,
                                                           automaticAIPlan: plan, drainThrough: remainingEnd)
                    }
                    self.updateBackgroundExecution()
                }
                if let ledgerContext, ledgerContext.hasChanges {
                    try? ledgerContext.save()
                }
            }
            if useOnDevice {
                do {
                    try Task.checkCancellation()
                    try validateConversationState()
                    let localSummary = try await OnDeviceAssistantService.summarizeConversation(prompt: batch.prompt)
                    try Task.checkCancellation()
                    try validateConversationState()
                    guard RollingContextSummaryStore.shared.summary(for: convID) == expectedExisting else {
                        return
                    }
                    RollingContextSummaryStore.shared.save(
                        RollingContextSummary(
                            conversationID: convID,
                            summaryText: localSummary,
                            coveredMessageCount: coveredCount,
                            lastCoveredMessageID: lastID,
                            updatedAt: Date(),
                            contextDividerMessageID: latestDividerID,
                            coveredMessageIDs: coveredIDs,
                            coveredPrefixDigest: expectedDigest
                        )
                    )
                    saved = true
                    return
                } catch {
                    if Self.isCancellation(error) || error is AppCompliance.RequestChanged {
                        return
                    }
                    // Fall through to authorized cloud fallback if available.
                }
            }

            guard let cloud = cloudRequestAndMeta else { return }
            let request = cloud.request
            let resolvedTarget = cloud.resolvedTarget
            let spec = cloud.spec
            var record: RequestRecord?
            var started = ContinuousClock.now
            var collected = ""
            var abnormalFinish = false
            do {
                try Task.checkCancellation()
                try request.validateBeforeSending?()
                if let ledgerContext {
                    let created = RequestRecord(
                        target: resolvedTarget,
                        spec: spec,
                        conversationID: convID,
                        messageID: lastID,
                        kind: .rollingSummary
                    )
                    ledgerContext.insert(created)
                    do {
                        try ledgerContext.save()
                        record = created
                    } catch {
                        ledgerContext.delete(created)
                    }
                }
                started = ContinuousClock.now
                for try await event in streamFn(request) {
                    try Task.checkCancellation()
                    let elapsed = Self.milliseconds(started.duration(to: .now))
                    record?.observe(event, elapsedMs: elapsed)
                    switch event {
                    case .retrying(let status):
                        if let ledgerContext, let current = record {
                            record = current.startRetry(
                                after: status,
                                elapsedMs: elapsed,
                                target: resolvedTarget,
                                spec: spec,
                                in: ledgerContext
                            )
                            try? ledgerContext.save()
                        }
                        started = .now
                        collected = ""
                        abnormalFinish = false
                    case .contentDelta(let chunk):
                        collected += chunk
                    case .finished:
                        abnormalFinish = true
                    case .toolCall:
                        throw LLMError.unavailableTool
                    default:
                        break
                    }
                }
                try Task.checkCancellation()
                try request.validateBeforeSending?()
            } catch {
                if let record {
                    if case LLMError.httpError(let status, _) = error {
                        record.httpStatus = status
                    }
                    record.finish(
                        Self.isCancellation(error) ? .cancelled : .failed,
                        elapsedMs: Self.milliseconds(started.duration(to: .now))
                    )
                }
                return
            }
            let clean = collected.trimmingCharacters(in: .whitespacesAndNewlines)
            let status: RequestStatus = abnormalFinish ? .incomplete : (clean.isEmpty ? .failed : .succeeded)
            record?.finish(status, elapsedMs: Self.milliseconds(started.duration(to: .now)))
            guard status == .succeeded,
                  RollingContextSummaryStore.shared.summary(for: convID) == expectedExisting else {
                return
            }
            RollingContextSummaryStore.shared.save(
                RollingContextSummary(
                    conversationID: convID,
                    summaryText: clean,
                    coveredMessageCount: coveredCount,
                    lastCoveredMessageID: lastID,
                    updatedAt: Date(),
                    contextDividerMessageID: latestDividerID,
                    coveredMessageIDs: coveredIDs,
                    coveredPrefixDigest: expectedDigest
                )
            )
            saved = true
        }
        activeSummaryTasks[convID] = summaryTask
        updateBackgroundExecution()
    }
}
