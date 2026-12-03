import Foundation
import FugueCore
import SwiftData

/// Stateless worker preparing and executing incremental rolling context summaries.
@MainActor
enum RollingSummaryWorker {
    struct PreparedWork {
        let conversationID: UUID
        let plan: AutomaticAIRecipientPlan
        let useOnDevice: Bool
        let batchPrompt: String
        let coveredCount: Int
        let lastID: UUID
        let coveredIDs: [UUID]
        let latestDividerID: UUID?
        let expectedDigest: String
        let expectedExisting: RollingContextSummary?
        let remainingEnd: UUID?
        let validateConversationState: @MainActor @Sendable () throws -> Void
        let cloudRequestAndMeta: (request: LLMChatRequest, resolvedTarget: ResolvedModelTarget, spec: ModelSpec)?
        let ledgerContext: ModelContext?
    }

    static func prepare(
        for conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext?,
        automaticAIPlan: AutomaticAIRecipientPlan?,
        drainThrough: UUID?,
        rollingSummaryStore: RollingContextSummaryStore
    ) -> PreparedWork? {
        guard ChatExecutionUtilities.isAlive(conversation),
              AppPreferences.shared.autoRollingSummaryEnabled,
              conversation.contextMessageLimit > 0,
              !conversation.isArenaMode,
              !conversation.isGroupMode else {
            return nil
        }

        let convID = conversation.id
        let useOnDevice = OnDeviceAssistantService.shouldUseForUtilityTasks
        let plan = automaticAIPlan ?? SendTargetPlanner.automaticAIRecipientPlan(
            in: conversation,
            providers: providers,
            answerTargets: [conversation.primaryTarget].compactMap { $0 }
        )
        let cloudFallback: (recipient: AutomaticAIRecipientPlan.Entry, provider: ProviderConfig, spec: ModelSpec, resolvedTarget: ResolvedModelTarget)? = {
            guard let recipient = plan.recipient(for: .rollingSummary, in: convID),
                  let target = SendTargetPlanner.rollingSummaryTarget(in: conversation, providers: providers),
                  let provider = providers.first(where: { $0.id == target.providerID && $0.hasConfiguredChatAPI }),
                  let spec = provider.enabledModels.first(where: { $0.id == target.modelID }),
                  recipient.authorizes(target, provider: provider) else {
                return nil
            }
            return (recipient, provider, spec, provider.makeTarget(for: spec))
        }()
        guard useOnDevice || cloudFallback != nil else { return nil }

        let active = ConversationTree.activeMessages(in: conversation)
        let latestDividerID = active.last(where: { $0.assistanceMetadata.isContextDivider })?.id
        let collapsed = PromptAssembler.eligiblePromptContext(active)
        let dropped = RollingContextSummaryStore.droppedMessages(from: collapsed, limit: conversation.contextMessageLimit)

        let rawExisting = rollingSummaryStore.summary(for: conversation.id)
        let validExisting: RollingContextSummary?
        if let rawExisting {
            if RollingContextSummaryStore.isSummaryValid(rawExisting, dropped: dropped, latestContextDividerID: latestDividerID) {
                validExisting = rawExisting
            } else {
                rollingSummaryStore.clear(for: conversation.id)
                validExisting = nil
            }
        } else {
            validExisting = nil
        }

        guard dropped.count >= 2 else { return nil }
        let offset = validExisting?.coveredMessageCount ?? 0
        let pending = dropped.dropFirst(offset)
        let minimum = AppPreferences.shared.batchRollingSummaries ? PromptHistoryWindow.summaryBatchSize : 1
        let finishingBatch = drainThrough.map { id in pending.contains { $0.id == id } } ?? false
        guard pending.count >= minimum || finishingBatch else { return nil }
        let batch = RollingContextSummaryStore.nextBatch(
            previousSummary: validExisting?.summaryText,
            messages: pending,
            maximumCharacters: useOnDevice ? OnDeviceAssistantService.maxOnDeviceInputCharacters : nil
        )
        guard batch.count > 0 else { return nil }

        let contextLimit = conversation.contextMessageLimit
        let coveredCount = offset + batch.count
        let covered = Array(dropped.prefix(coveredCount))
        let lastID = dropped[coveredCount - 1].id
        let coveredIDs = covered.map(\.id)
        let expectedDigest = RollingContextSummaryStore.prefixDigest(for: covered)
        let expectedExisting = validExisting
        let remainingEnd = coveredCount < dropped.count ? dropped.last?.id : nil

        let validateConversationState: @MainActor @Sendable () throws -> Void = { [weak conversation] in
            guard let conversation, ChatExecutionUtilities.isAlive(conversation),
                  AppPreferences.shared.autoRollingSummaryEnabled,
                  conversation.contextMessageLimit == contextLimit,
                  !conversation.isArenaMode, !conversation.isGroupMode else {
                throw AppCompliance.RequestChanged()
            }
            let currentActive = ConversationTree.activeMessages(in: conversation)
            let currentDividerID = currentActive.last(where: { $0.assistanceMetadata.isContextDivider })?.id
            let currentCollapsed = PromptAssembler.eligiblePromptContext(currentActive)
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
            request.validateBeforeSending = { [weak conversation] in
                try validateTarget()
                try validateConversationState()
                guard let conversation,
                      let currentTarget = SendTargetPlanner.rollingSummaryTarget(in: conversation, providers: providers),
                      recipient.authorizes(currentTarget, provider: provider) else {
                    throw AppCompliance.RequestChanged()
                }
            }
            return (request, fallback.resolvedTarget, fallback.spec)
        }

        return PreparedWork(
            conversationID: convID,
            plan: plan,
            useOnDevice: useOnDevice,
            batchPrompt: batch.prompt,
            coveredCount: coveredCount,
            lastID: lastID,
            coveredIDs: coveredIDs,
            latestDividerID: latestDividerID,
            expectedDigest: expectedDigest,
            expectedExisting: expectedExisting,
            remainingEnd: remainingEnd,
            validateConversationState: validateConversationState,
            cloudRequestAndMeta: cloudRequestAndMeta,
            ledgerContext: context ?? conversation.modelContext
        )
    }

    static func execute(
        _ work: PreparedWork,
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>,
        rollingSummaryStore: RollingContextSummaryStore
    ) async -> Bool {
        defer {
            if let ledgerContext = work.ledgerContext, ledgerContext.hasChanges {
                try? ledgerContext.save()
            }
        }

        if work.useOnDevice {
            do {
                try Task.checkCancellation()
                try work.validateConversationState()
                let localSummary = try await OnDeviceAssistantService.summarizeConversation(prompt: work.batchPrompt)
                try Task.checkCancellation()
                try work.validateConversationState()
                guard rollingSummaryStore.summary(for: work.conversationID) == work.expectedExisting else {
                    return false
                }
                rollingSummaryStore.save(
                    RollingContextSummary(
                        conversationID: work.conversationID,
                        summaryText: localSummary,
                        coveredMessageCount: work.coveredCount,
                        lastCoveredMessageID: work.lastID,
                        updatedAt: Date(),
                        contextDividerMessageID: work.latestDividerID,
                        coveredMessageIDs: work.coveredIDs,
                        coveredPrefixDigest: work.expectedDigest
                    )
                )
                return true
            } catch {
                if ChatExecutionUtilities.isCancellation(error) || error is AppCompliance.RequestChanged {
                    return false
                }
                // Fall through to authorized cloud fallback if available.
            }
        }

        guard let cloud = work.cloudRequestAndMeta else { return false }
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
            if let ledgerContext = work.ledgerContext {
                let created = RequestRecord(
                    target: resolvedTarget,
                    spec: spec,
                    conversationID: work.conversationID,
                    messageID: work.lastID,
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
            for try await event in stream(request) {
                try Task.checkCancellation()
                let elapsed = ChatExecutionUtilities.milliseconds(started.duration(to: .now))
                record?.observe(event, elapsedMs: elapsed)
                switch event {
                case .retrying(let status):
                    if let ledgerContext = work.ledgerContext, let current = record {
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
                    ChatExecutionUtilities.isCancellation(error) ? .cancelled : .failed,
                    elapsedMs: ChatExecutionUtilities.milliseconds(started.duration(to: .now))
                )
            }
            return false
        }

        let clean = collected.trimmingCharacters(in: .whitespacesAndNewlines)
        let status: RequestStatus = abnormalFinish ? .incomplete : (clean.isEmpty ? .failed : .succeeded)
        record?.finish(status, elapsedMs: ChatExecutionUtilities.milliseconds(started.duration(to: .now)))
        guard status == .succeeded,
              rollingSummaryStore.summary(for: work.conversationID) == work.expectedExisting else {
            return false
        }
        rollingSummaryStore.save(
            RollingContextSummary(
                conversationID: work.conversationID,
                summaryText: clean,
                coveredMessageCount: work.coveredCount,
                lastCoveredMessageID: work.lastID,
                updatedAt: Date(),
                contextDividerMessageID: work.latestDividerID,
                coveredMessageIDs: work.coveredIDs,
                coveredPrefixDigest: work.expectedDigest
            )
        )
        return true
    }
}
