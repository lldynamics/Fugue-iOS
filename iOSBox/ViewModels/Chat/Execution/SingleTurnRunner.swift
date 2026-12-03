import Foundation
import FugueCore
import SwiftData

/// Executes single-slot LLM streaming turns with fallback chain, tool-call loops, zero-save
/// token buffering via `StreamingSlotState`, and low-frequency persistence checkpoints.
@MainActor
enum SingleTurnRunner {
    enum CandidateStreamResult {
        case completed(toolTurn: LLMPromptMessage?, groupDirective: GroupTurnDirective?)
        case failed(error: Error, receivedOutput: Bool, abnormalFinish: Bool)
    }

    static func runCandidateStream(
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
        context: ModelContext,
        sessionStore: ConversationSessionStore,
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>
    ) async -> CandidateStreamResult {
        var attemptStart = ContinuousClock.now
        var thinkingStartTime: ContinuousClock.Instant?
        var recordedThinkingDuration = false
        let initialPromptTokens = appendToExisting ? (LLMUsage.valid(message.promptTokens) ?? 0) : 0
        let initialCompletionTokens = appendToExisting ? (LLMUsage.valid(message.completionTokens) ?? 0) : 0
        let initialCachedTokens = appendToExisting ? (LLMUsage.valid(message.cachedTokens) ?? 0) : 0
        let prefixBeforeContinuation = appendToExisting ? message.content : ""
        var roundContent = ""
        var roundReasoning = ""
        var collectedToolCalls: [LLMToolCall] = []
        var collectedThinkingBlocks: [LLMThinkingBlock] = []
        var responsesToolOutput: [Data] = []
        var remainingText = max(0, 1_000_000 - message.content.utf8.count - message.reasoningContent.utf8.count)
        var remainingMedia = 24 * 1024 * 1024
        for attachment in message.attachments {
            remainingMedia = max(0, remainingMedia - (attachment.dataBase64?.utf8.count ?? 0))
        }
        var auxiliaryBytes = 0
        var sanitizer = groupSanitizer
        var metrics = PendingRequestMetrics()

        var record = RequestRecord(
            target: target,
            spec: spec,
            conversationID: conversationID,
            messageID: message.id,
            kind: kind,
            operationID: operationID,
            attempt: attemptNumber
        )
        context.insert(record)
        message.latestRequest = record

        let slotState = sessionStore.slotState(for: message.id) ?? StreamingSlotState(
            messageID: message.id,
            conversationID: conversationID,
            initialContent: message.content,
            initialReasoning: message.reasoningContent,
            initialThinkingDurationMs: message.thinkingDurationMs
        )
        sessionStore.registerSlot(slotState)

        func applyMetricsSnapshot(_ m: PendingRequestMetrics, to msg: ChatMessage, elapsedMs: Int) {
            msg.latencyMs = LLMUsage.combined(appendToExisting ? msg.latencyMs : nil, elapsedMs)
            if let prompt = LLMUsage.valid(m.promptTokens) {
                msg.promptTokens = LLMUsage.combined(initialPromptTokens, prompt)
            }
            if let completion = LLMUsage.valid(m.completionTokens) {
                msg.completionTokens = LLMUsage.combined(initialCompletionTokens, completion)
            }
            if let cached = LLMUsage.valid(m.cachedTokens),
               let totalCached = LLMUsage.combined(initialCachedTokens, cached) {
                if let totalPrompt = msg.promptTokens, totalPrompt < totalCached {
                    msg.promptTokens = totalCached
                }
                msg.cachedTokens = totalCached
            }
            if let reason = m.finishReason {
                msg.finishReason = reason.rawValue
            }
        }

        slotState.configureHandlers(
            checkpointHandler: { [weak message] content, reasoning, thinkingMs in
                guard let message, ChatExecutionUtilities.isAlive(message) else { return }
                message.content = content
                message.reasoningContent = reasoning
                if let thinkingMs, message.thinkingDurationMs == nil {
                    message.thinkingDurationMs = thinkingMs
                }
                try? message.modelContext?.save()
            },
            liveActivityHandler: { stagedContent, isReasoning in
                LiveActivityCoordinator.shared.update(
                    conversationID: conversationID,
                    phaseText: isReasoning ? String(localized: "深度思考中…") : String(localized: "正在生成…"),
                    previewSnippet: isReasoning ? nil : stagedContent
                )
            }
        )

        do {
            try Task.checkCancellation()
            for try await event in stream(request) {
                try Task.checkCancellation()
                let elapsed = ChatExecutionUtilities.milliseconds(attemptStart.duration(to: .now))
                metrics.observe(event, elapsedMs: elapsed)

                switch event {
                case .retrying(let httpStatus):
                    record.applyBufferedMetrics(metrics)
                    record = record.startRetry(after: httpStatus, elapsedMs: elapsed, target: target, spec: spec, in: context)
                    attemptNumber = record.attempt
                    if ChatExecutionUtilities.isAlive(message) {
                        message.latestRequest = record
                    }
                    attemptStart = .now
                    metrics = PendingRequestMetrics()
                    slotState.resetForRetry(
                        initialContent: ChatExecutionUtilities.isAlive(message) ? message.content : "",
                        initialReasoning: ChatExecutionUtilities.isAlive(message) ? message.reasoningContent : ""
                    )

                case .nonStreamingResponse:
                    break

                case .reasoningDelta(let delta):
                    guard !delta.isEmpty else { break }
                    remainingText -= delta.utf8.count
                    guard remainingText >= 0 else { throw LLMError.interruptedStream }
                    roundReasoning.append(delta)
                    if thinkingStartTime == nil {
                        thinkingStartTime = ContinuousClock.now
                    }
                    slotState.appendReasoning(delta)

                case .thinkingBlock(let block):
                    auxiliaryBytes += block.thinking.utf8.count + (block.signature?.utf8.count ?? 0) + (block.redactedData?.utf8.count ?? 0)
                    guard auxiliaryBytes <= 512 * 1024, collectedThinkingBlocks.count < 64 else { throw LLMError.interruptedStream }
                    collectedThinkingBlocks.append(block)

                case .responsesToolOutput(let items, let orderedIDs):
                    responsesToolOutput = items
                    let byID = Dictionary(collectedToolCalls.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    collectedToolCalls = orderedIDs.compactMap { byID[$0] }

                case .contentDelta(let delta):
                    guard !delta.isEmpty else { break }
                    remainingText -= delta.utf8.count
                    guard remainingText >= 0 else { throw LLMError.interruptedStream }
                    roundContent.append(delta)
                    var thinkingMs: Int?
                    if let tStart = thinkingStartTime, !recordedThinkingDuration {
                        thinkingMs = ChatExecutionUtilities.milliseconds(tStart.duration(to: ContinuousClock.now))
                        recordedThinkingDuration = true
                    }
                    let visibleDelta = sanitizer != nil ? sanitizer!.ingest(delta) : delta
                    if !visibleDelta.isEmpty {
                        slotState.appendContent(visibleDelta, thinkingDurationMs: thinkingMs)
                    } else if let thinkingMs {
                        slotState.setThinkingDurationIfNeeded(thinkingMs)
                    }

                case .attachmentDelta(let attachment):
                    remainingMedia -= attachment.dataBase64?.utf8.count ?? 0
                    guard remainingMedia >= 0, message.attachments.count < 8 else { throw LLMError.interruptedStream }
                    if ChatExecutionUtilities.isAlive(message) {
                        var current = message.attachments
                        current.append(attachment)
                        message.attachments = current
                    }

                case .toolCall(let call):
                    auxiliaryBytes += call.argumentsJSON.utf8.count
                    guard auxiliaryBytes <= 512 * 1024,
                          collectedToolCalls.count < AgentToolRunner.maxCallsPerTurn else { throw LLMError.unavailableTool }
                    guard request.tools.contains(where: { $0.name == call.name }) else {
                        throw LLMError.unavailableTool
                    }
                    collectedToolCalls.append(call)

                case .groundingSource(let title, let urlString):
                    guard ChatExecutionUtilities.isAlive(message), urlString.count <= 4096,
                          let url = URL(string: urlString),
                          (try? URLReader.validate(url)) != nil else { break }
                    var meta = message.assistanceMetadata
                    var evidence = meta.search ?? SearchEvidence(query: String(localized: "服务商原生联网"), searchedAt: Date(), sources: [], credits: nil, tavilyQueries: [])
                    if evidence.sources.count < 8 && !evidence.sources.contains(where: { $0.url.absoluteString == url.absoluteString }) {
                        evidence.sources.append(SearchSource(
                            id: evidence.sources.count + 1,
                            title: String(title.prefix(300)),
                            url: url,
                            snippet: ""
                        ))
                        meta.search = evidence
                        message.assistanceMetadata = meta
                    }

                case .usage(let prompt, let completion):
                    if ChatExecutionUtilities.isAlive(message) {
                        if let validPrompt = LLMUsage.valid(prompt) {
                            message.promptTokens = validPrompt
                        }
                        if let validCompletion = LLMUsage.valid(completion) {
                            message.completionTokens = validCompletion
                        }
                    }

                case .cacheUsage, .providerCost, .finished:
                    break

                case .done:
                    slotState.flushFrame(forceCheckpoint: false)
                }
            }

            try Task.checkCancellation()
            slotState.flushFrame(forceCheckpoint: false)

            var parsedGroupDirective: GroupTurnDirective?
            if var activeSanitizer = sanitizer {
                let finalized = activeSanitizer.finalize()
                parsedGroupDirective = finalized.directive
                let finalizedContent = appendToExisting
                    ? (prefixBeforeContinuation + finalized.visibleText)
                    : finalized.visibleText
                slotState.updateContentDirectly(finalizedContent)
                if ChatExecutionUtilities.isAlive(message) {
                    message.content = finalizedContent
                }
            }

            let totalElapsed = ChatExecutionUtilities.milliseconds(attemptStart.duration(to: .now))
            record.applyBufferedMetrics(metrics)

            guard ChatExecutionUtilities.isAlive(message) else {
                record.finish(.cancelled, elapsedMs: totalElapsed)
                return .completed(toolTurn: nil, groupDirective: parsedGroupDirective)
            }

            let fallbackThinkingMs = thinkingStartTime.map { ChatExecutionUtilities.milliseconds($0.duration(to: ContinuousClock.now)) }
            message.content = slotState.currentStagedContent
            message.reasoningContent = slotState.currentStagedReasoning
            if !recordedThinkingDuration, let fallbackThinkingMs {
                message.thinkingDurationMs = fallbackThinkingMs
            } else if let thinkingMs = slotState.thinkingDurationMs {
                message.thinkingDurationMs = thinkingMs
            }
            applyMetricsSnapshot(metrics, to: message, elapsedMs: totalElapsed)

            if !collectedToolCalls.isEmpty, metrics.finishReason == nil {
                record.finish(.succeeded, elapsedMs: totalElapsed)
                let turn = LLMPromptMessage(
                    role: .assistant,
                    content: roundContent,
                    reasoningContent: roundReasoning,
                    thinkingBlocks: collectedThinkingBlocks,
                    responsesToolOutput: responsesToolOutput,
                    toolCalls: collectedToolCalls
                )
                return .completed(toolTurn: turn, groupDirective: parsedGroupDirective)
            }

            if parsedGroupDirective?.isPass == true {
                record.finish(.succeeded, elapsedMs: totalElapsed)
            } else if message.content.isEmpty && message.attachments.isEmpty {
                switch metrics.finishReason {
                case .contentFilter:
                    message.errorMessage = LLMFinishReason.contentFilter.userNotice
                    record.finish(.incomplete, elapsedMs: totalElapsed)
                case .length:
                    message.errorMessage = message.reasoningContent.isEmpty
                        ? LLMFinishReason.length.userNotice
                        : String(localized: "思考过程用完了输出长度上限，未生成正文。请调大「最大输出 Tokens」或降低思考预算后重答。")
                    record.finish(.incomplete, elapsedMs: totalElapsed)
                case nil:
                    if message.reasoningContent.isEmpty {
                        message.errorMessage = String(localized: "服务端返回成功，但回复内容为空")
                        record.finish(.failed, elapsedMs: totalElapsed)
                    } else {
                        record.finish(.succeeded, elapsedMs: totalElapsed)
                    }
                }
            } else {
                record.finish(metrics.finishReason == nil ? .succeeded : .incomplete, elapsedMs: totalElapsed)
            }

            return .completed(toolTurn: nil, groupDirective: parsedGroupDirective)
        } catch {
            slotState.flushFrame(forceCheckpoint: true)
            let totalElapsed = ChatExecutionUtilities.milliseconds(attemptStart.duration(to: .now))
            record.applyBufferedMetrics(metrics)
            if ChatExecutionUtilities.isAlive(message) {
                message.content = slotState.currentStagedContent
                message.reasoningContent = slotState.currentStagedReasoning
                applyMetricsSnapshot(metrics, to: message, elapsedMs: totalElapsed)
            }
            if case LLMError.httpError(let status, _) = error {
                record.httpStatus = status
            }
            record.finish(ChatExecutionUtilities.isCancellation(error) ? .cancelled : .failed, elapsedMs: totalElapsed)
            return .failed(
                error: error,
                receivedOutput: metrics.receivedOutput,
                abnormalFinish: metrics.finishReason != nil
            )
        }
    }
}
