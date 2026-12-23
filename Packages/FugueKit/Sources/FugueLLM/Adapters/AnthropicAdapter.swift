import Foundation
import FugueCore

public enum AnthropicAdapter {
    private static let anthropicVersion = "2023-06-01"

    static func boundedThinkingPrefix(_ text: String) -> String {
        let prefix = text.utf8.prefix(512 * 1024)
        // A partial UTF-8 scalar can leave at most three trailing bytes.
        for trim in 0...min(3, prefix.count) {
            if let chunk = String(bytes: prefix.dropLast(trim), encoding: .utf8) { return chunk }
        }
        return ""
    }

    private struct WireOptions: Sendable {
        var useCache: Bool
        var useNativeSearch: Bool
        var useThinking: Bool
        var clampMaxTokensTo4096: Bool
    }

    public static func streamChat(
        _ request: LLMChatRequest,
        capabilityCache: GatewayCapabilityCache = .shared,
        keyRouter: APIKeyPoolRouter = .shared,
        session: URLSession
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let unsupported = capabilityCache.unsupportedFeatures(
            protocolType: .anthropic,
            baseURL: request.baseURL,
            modelID: request.modelID
        )
        let initial = WireOptions(
            useCache: request.enablePromptCaching && !unsupported.contains(.promptCaching),
            useNativeSearch: request.enableNativeSearch && !unsupported.contains(.nativeSearch),
            useThinking: thinkingPlan(request, messages: LLMMessagePreprocessor.sanitizeToolHistory(request.messages),
                                      includeThinking: !unsupported.contains(.thinkingConfig), maxTokensCap: nil).enabled,
            clampMaxTokensTo4096: false
        )
        return LLMResilienceExecutor.streamWithResilience(
            request: request,
            initialState: initial,
            capabilityCache: capabilityCache,
            keyRouter: keyRouter,
            session: session,
            buildURLRequest: { activeKey, state in
                let payload = buildRequestBody(
                    request,
                    includeCacheControl: state.useCache,
                    includeNativeSearch: state.useNativeSearch,
                    includeThinking: state.useThinking,
                    maxTokensCap: state.clampMaxTokensTo4096 ? 4096 : nil
                )
                return try LLMHTTPPolicy.makeStreamingPOSTRequest(
                    for: request,
                    protocolType: .anthropic,
                    authHeader: activeKey.isEmpty ? nil : ("x-api-key", activeKey),
                    extraHeaders: [("anthropic-version", anthropicVersion)],
                    body: payload
                )
            },
            degradeOn400: { _, detail, state, newlyDisabled in
                let lower = detail.lowercased()
                if LLMHTTPPolicy.isUnrecoverable400(lower) {
                    return false
                }
                if state.useCache && lower.contains("cache_control") {
                    state.useCache = false
                    newlyDisabled.insert(.promptCaching)
                    return true
                }
                if state.useThinking && (lower.contains("thinking") || lower.contains("budget_tokens")) {
                    state.useThinking = false
                    // A signature belongs to one conversation. A budget error is request-specific too.
                    if !lower.contains("signature"), !lower.contains("budget_tokens"),
                       !lower.contains("max_tokens"), !lower.contains("thinking block") {
                        newlyDisabled.insert(.thinkingConfig)
                    }
                    return true
                }
                let mentionsNativeSearch = LLMHTTPPolicy.mentionsNativeSearchIdentifier(lower)
                if state.useNativeSearch && (mentionsNativeSearch || (request.tools.isEmpty && (lower.contains("tools") || lower.contains("tool")))) {
                    state.useNativeSearch = false
                    newlyDisabled.insert(.nativeSearch)
                    return true
                }
                let requestedMax = request.maxOutputTokens ?? 0
                let effectiveUnclamped = requestedMax > 0 ? requestedMax : defaultMaxTokens(for: request.modelID)
                if !state.clampMaxTokensTo4096 && effectiveUnclamped > 4096 && lower.contains("max_tokens") {
                    state.clampMaxTokensTo4096 = true
                    return true
                }
                return false
            },
            consumeStream: { bytes, response, touch, continuation in
                try await consumeAcceptedResponse(
                    bytes: bytes,
                    response: response,
                    onActivity: touch,
                    continuation: continuation
                )
            }
        )
    }

    private static func consumeAcceptedResponse(
        bytes: URLSession.AsyncBytes,
        response: URLResponse,
        onActivity: @escaping @Sendable () -> Void,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        if try await LLMHTTPPolicy.consumeNonStreamingJSONIfNeeded(
            bytes: bytes,
            response: response,
            onActivity: onActivity,
            continuation: continuation,
            handle: { fullData in
                for event in try parseNonStreamingResponse(fullData) {
                    continuation.yield(event)
                }
            }
        ) {
            return
        }
        var completed = false
        var baseInputTokens: Int?
        var inputTokens: Int?
        var outputTokens: Int?
        var cachedTokens: Int?
        var cacheWriteTokens: Int?
        var pendingToolBlocks: [Int: (id: String, name: String, json: String, initialInput: Any?)] = [:]
        var pendingThinkingBlocks: [Int: (thinking: String, signature: String, truncated: Bool)] = [:]

        eventLoop: for try await dataPart in SSEDecoder.events(bytes, onActivity: onActivity) {
            try Task.checkCancellation()
            if dataPart == "[DONE]" { completed = true; break }
            if dataPart.isEmpty { continue }
            let obj = try SSEDecoder.jsonObject(dataPart)
            guard let eventType = obj["type"] as? String else { throw LLMError.interruptedStream }

            switch eventType {
            case "message_stop":
                completed = true
                break eventLoop

            case "message_start":
                if let msg = obj["message"] as? [String: Any],
                   let usage = msg["usage"] as? [String: Any] {
                    let baseIn = LLMUsage.valid(usage["input_tokens"] as? Int)
                    let cacheRead = LLMUsage.valid(usage["cache_read_input_tokens"] as? Int)
                    let cacheWrite = LLMUsage.valid(usage["cache_creation_input_tokens"] as? Int)
                    if let baseIn { baseInputTokens = baseIn }
                    if let cacheRead, cacheRead > 0 { cachedTokens = cacheRead }
                    if let cacheWrite, cacheWrite > 0 { cacheWriteTokens = cacheWrite }
                    inputTokens = LLMUsage.combined(baseIn, cacheRead, cacheWrite)
                    if inputTokens != nil || outputTokens != nil {
                        continuation.yield(.usage(promptTokens: inputTokens, completionTokens: outputTokens))
                    }
                    if cachedTokens != nil || cacheWriteTokens != nil {
                        continuation.yield(.cacheUsage(cachedTokens: cachedTokens, cacheWriteTokens: cacheWriteTokens))
                    }
                }

            case "content_block_start":
                if let index = obj["index"] as? Int,
                   let block = obj["content_block"] as? [String: Any],
                   let blockType = block["type"] as? String {
                    if blockType == "tool_use",
                       let name = block["name"] as? String {
                        guard (0..<64).contains(index) else { throw LLMError.unavailableTool }
                        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let rawID = (block["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let resolvedID = rawID.isEmpty ? UUID().uuidString : rawID
                        guard !trimmedName.isEmpty, trimmedName.utf8.count <= 128, resolvedID.utf8.count <= 256 else {
                            throw LLMError.unavailableTool
                        }
                        pendingToolBlocks[index] = (id: resolvedID, name: trimmedName, json: "", initialInput: block["input"])
                    } else if blockType == "thinking" {
                        let initialThinking = block["thinking"] as? String ?? ""
                        let initialSig = block["signature"] as? String ?? ""
                        if !initialThinking.isEmpty {
                            continuation.yield(.reasoningDelta(initialThinking))
                        }
                        if (0..<64).contains(index),
                           initialThinking.utf8.count <= 512 * 1024,
                           initialSig.utf8.count <= 64 * 1024 {
                            pendingThinkingBlocks[index] = (thinking: initialThinking, signature: initialSig, truncated: false)
                        } else if (0..<64).contains(index) {
                            pendingThinkingBlocks[index] = (thinking: boundedThinkingPrefix(initialThinking), signature: "", truncated: true)
                        }
                    } else if blockType == "redacted_thinking",
                              let data = block["data"] as? String, !data.isEmpty, data.utf8.count <= 256 * 1024 {
                        continuation.yield(.thinkingBlock(LLMThinkingBlock(redactedData: data)))
                    } else if blockType == "web_search_tool_result",
                              let items = block["content"] as? [[String: Any]] {
                        for item in items where (item["type"] as? String) == "web_search_result" {
                            if let url = item["url"] as? String, !url.isEmpty {
                                let title = (item["title"] as? String) ?? url
                                continuation.yield(.groundingSource(title: title, url: url))
                            }
                        }
                    }
                }

            case "content_block_delta":
                if let delta = obj["delta"] as? [String: Any],
                   let deltaType = delta["type"] as? String {
                    let blockIndex = obj["index"] as? Int
                    if deltaType == "thinking_delta", let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                        if let blockIndex, (0..<64).contains(blockIndex) {
                            var entry = pendingThinkingBlocks.removeValue(forKey: blockIndex) ?? (thinking: "", signature: "", truncated: false)
                            if !entry.truncated && entry.thinking.utf8.count + thinking.utf8.count <= 512 * 1024 {
                                entry.thinking += thinking
                            } else {
                                entry.truncated = true
                                entry.signature = ""
                            }
                            pendingThinkingBlocks[blockIndex] = entry
                        }
                        continuation.yield(.reasoningDelta(thinking))
                    } else if deltaType == "signature_delta", let sig = delta["signature"] as? String, !sig.isEmpty {
                        if let blockIndex, (0..<64).contains(blockIndex) {
                            var entry = pendingThinkingBlocks.removeValue(forKey: blockIndex) ?? (thinking: "", signature: "", truncated: false)
                            if !entry.truncated && entry.signature.utf8.count + sig.utf8.count <= 64 * 1024 {
                                entry.signature += sig
                            } else {
                                entry.truncated = true
                                entry.signature = ""
                            }
                            pendingThinkingBlocks[blockIndex] = entry
                        }
                    } else if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                        continuation.yield(.contentDelta(text))
                    } else if deltaType == "input_json_delta",
                              let index = blockIndex,
                              let partial = delta["partial_json"] as? String,
                              var entry = pendingToolBlocks.removeValue(forKey: index) {
                        guard entry.json.utf8.count + partial.utf8.count <= 64 * 1024 else {
                            throw LLMError.unavailableTool
                        }
                        entry.json += partial
                        pendingToolBlocks[index] = entry
                    }
                }

            case "content_block_stop":
                if let index = obj["index"] as? Int {
                    if let thinkingEntry = pendingThinkingBlocks.removeValue(forKey: index) {
                        continuation.yield(.thinkingBlock(LLMThinkingBlock(
                            thinking: thinkingEntry.thinking,
                            signature: (thinkingEntry.truncated || thinkingEntry.signature.isEmpty) ? nil : thinkingEntry.signature
                        )))
                    }
                    if let entry = pendingToolBlocks.removeValue(forKey: index) {
                        try emitToolCall(entry, to: continuation)
                    }
                }

            case "message_delta":
                if let delta = obj["delta"] as? [String: Any],
                   let reason = LLMFinishReason.fromProviderValue(delta["stop_reason"] as? String) {
                    continuation.yield(.finished(reason))
                }
                if let usage = obj["usage"] as? [String: Any] {
                    if let deltaIn = LLMUsage.valid(usage["input_tokens"] as? Int) {
                        baseInputTokens = max(baseInputTokens ?? 0, deltaIn)
                    }
                    if let deltaCacheRead = LLMUsage.valid(usage["cache_read_input_tokens"] as? Int), deltaCacheRead > 0 {
                        cachedTokens = max(cachedTokens ?? 0, deltaCacheRead)
                    }
                    if let deltaCacheWrite = LLMUsage.valid(usage["cache_creation_input_tokens"] as? Int), deltaCacheWrite > 0 {
                        cacheWriteTokens = max(cacheWriteTokens ?? 0, deltaCacheWrite)
                    }
                    if let updatedCombined = LLMUsage.combined(baseInputTokens, cachedTokens, cacheWriteTokens) {
                        inputTokens = max(inputTokens ?? 0, updatedCombined)
                    }
                    if let outTok = LLMUsage.valid(usage["output_tokens"] as? Int) {
                        outputTokens = max(outputTokens ?? 0, outTok)
                    }
                    if inputTokens != nil || outputTokens != nil {
                        continuation.yield(.usage(promptTokens: inputTokens, completionTokens: outputTokens))
                    }
                    if cachedTokens != nil || cacheWriteTokens != nil {
                        continuation.yield(.cacheUsage(cachedTokens: cachedTokens, cacheWriteTokens: cacheWriteTokens))
                    }
                }

            case "error":
                let nested = (obj["error"] as? [String: Any])?["message"] as? String
                let topLevel = obj["message"] as? String
                let rawMsg = [nested, topLevel].compactMap { $0 }.first(where: { !$0.isEmpty }) ?? "Anthropic stream error"
                throw LLMError.apiError(EndpointRedactor.redactSecrets(in: rawMsg))

            default:
                break
            }
        }

        guard completed else { throw LLMError.interruptedStream }
        for index in pendingThinkingBlocks.keys.sorted() {
            if let thinkingEntry = pendingThinkingBlocks.removeValue(forKey: index) {
                continuation.yield(.thinkingBlock(LLMThinkingBlock(
                    thinking: thinkingEntry.thinking,
                    signature: (thinkingEntry.truncated || thinkingEntry.signature.isEmpty) ? nil : thinkingEntry.signature
                )))
            }
        }
        for index in pendingToolBlocks.keys.sorted() {
            if let entry = pendingToolBlocks.removeValue(forKey: index) {
                try emitToolCall(entry, to: continuation)
            }
        }
        if inputTokens != nil || outputTokens != nil {
            continuation.yield(.usage(promptTokens: inputTokens, completionTokens: outputTokens))
        }
        if cachedTokens != nil || cacheWriteTokens != nil {
            continuation.yield(.cacheUsage(cachedTokens: cachedTokens, cacheWriteTokens: cacheWriteTokens))
        }
    }

    private static func emitToolCall(
        _ entry: (id: String, name: String, json: String, initialInput: Any?),
        to continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws {
        let trimmedName = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        let finalJSON: String
        if !entry.json.isEmpty {
            finalJSON = entry.json
        } else {
            finalJSON = try LLMMessagePreprocessor.toolArgumentsJSON(entry.initialInput)
        }
        let resolvedID = entry.id.isEmpty ? UUID().uuidString : entry.id
        continuation.yield(.toolCall(LLMToolCall(id: resolvedID, name: trimmedName, argumentsJSON: finalJSON)))
    }

    public static func parseNonStreamingResponse(_ data: Data) throws -> [LLMStreamEvent] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.emptyResponse
        }
        if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
            throw LLMError.apiError(EndpointRedactor.redactSecrets(in: msg))
        }
        var events: [LLMStreamEvent] = []
        if let blocks = obj["content"] as? [[String: Any]] {
            for block in blocks {
                let blockType = block["type"] as? String ?? ""
                switch blockType {
                case "text":
                    if let text = block["text"] as? String, !text.isEmpty {
                        events.append(.contentDelta(text))
                    }
                case "thinking":
                    let thinking = block["thinking"] as? String ?? ""
                    let sig = block["signature"] as? String
                    if !thinking.isEmpty {
                        events.append(.reasoningDelta(thinking))
                    }
                    if !thinking.isEmpty || (sig?.isEmpty == false) {
                        events.append(.thinkingBlock(LLMThinkingBlock(
                            thinking: thinking,
                            signature: (sig?.isEmpty == false) ? sig : nil
                        )))
                    }
                case "redacted_thinking":
                    if let redacted = block["data"] as? String, !redacted.isEmpty, redacted.utf8.count <= 256 * 1024 {
                        events.append(.thinkingBlock(LLMThinkingBlock(redactedData: redacted)))
                    }
                case "tool_use":
                    if let name = block["name"] as? String {
                        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmedName.isEmpty, trimmedName.utf8.count <= 128 else { continue }
                        let rawID = (block["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let resolvedID = rawID.isEmpty ? UUID().uuidString : rawID
                        let finalJSON = try LLMMessagePreprocessor.toolArgumentsJSON(block["input"])
                        events.append(.toolCall(LLMToolCall(id: resolvedID, name: trimmedName, argumentsJSON: finalJSON)))
                    }
                case "web_search_tool_result":
                    if let items = block["content"] as? [[String: Any]] {
                        for item in items where (item["type"] as? String) == "web_search_result" {
                            if let url = item["url"] as? String, !url.isEmpty {
                                let title = (item["title"] as? String) ?? url
                                events.append(.groundingSource(title: title, url: url))
                            }
                        }
                    }
                default:
                    break
                }
            }
        }
        if let usage = obj["usage"] as? [String: Any] {
            let baseIn = LLMUsage.valid(usage["input_tokens"] as? Int)
            let cacheRead = LLMUsage.valid(usage["cache_read_input_tokens"] as? Int)
            let cacheWrite = LLMUsage.valid(usage["cache_creation_input_tokens"] as? Int)
            let inputTok = LLMUsage.combined(baseIn, cacheRead, cacheWrite)
            let outputTok = LLMUsage.valid(usage["output_tokens"] as? Int)
            if inputTok != nil || outputTok != nil {
                events.append(.usage(promptTokens: inputTok, completionTokens: outputTok))
            }
            if (cacheRead ?? 0) > 0 || (cacheWrite ?? 0) > 0 {
                events.append(.cacheUsage(
                    cachedTokens: (cacheRead ?? 0) > 0 ? cacheRead : nil,
                    cacheWriteTokens: (cacheWrite ?? 0) > 0 ? cacheWrite : nil
                ))
            }
        }
        if let reason = LLMFinishReason.fromProviderValue(obj["stop_reason"] as? String) {
            events.append(.finished(reason))
        }
        return events
    }

    private static func thinkingPlan(
        _ request: LLMChatRequest, messages sanitizedMessages: [LLMPromptMessage],
        includeThinking: Bool, maxTokensCap: Int?
    ) -> (enabled: Bool, adaptive: Bool, maximum: Int, budget: Int) {
        let lastUserTextIndex = sanitizedMessages.lastIndex { $0.role == .user }
        let activeToolChain = lastUserTextIndex.map { sanitizedMessages[$0...] } ?? sanitizedMessages[...]
        let hasUnsignedAssistantToolTurn = activeToolChain.contains { msg in
            guard msg.role == .assistant && !msg.toolCalls.isEmpty else { return false }
            return !msg.thinkingBlocks.contains { block in
                switch block.kind {
                case .thinking: return block.signature?.isEmpty == false
                case .redactedThinking: return block.redactedData?.isEmpty == false
                }
            }
        }
        let wantsThinking = includeThinking && request.enableThinking && request.supportsReasoning && !hasUnsignedAssistantToolTurn
        let model = request.modelID.lowercased()
        let usesAdaptiveThinking = ["claude-sonnet-5", "claude-opus-5", "claude-haiku-5", "claude-fable-5",
                                    "claude-mythos-5", "claude-opus-4-7", "claude-opus-4-8"].contains { model.contains($0) }

        let requestedMax = request.maxOutputTokens ?? 0
        let unclampedMaxTokens: Int
        var budget = min(thinkingOutputCap, max(1024, request.thinkingBudgetTokens))
        if usesAdaptiveThinking {
            unclampedMaxTokens = requestedMax > 0 ? requestedMax : defaultMaxTokens(for: request.modelID)
        } else if wantsThinking {
            if requestedMax > 0 {
                unclampedMaxTokens = requestedMax
            } else {
                unclampedMaxTokens = min(budget + 8192, thinkingOutputCap)
            }
            budget = max(1024, min(budget, unclampedMaxTokens - 1024))
        } else if requestedMax > 0 {
            unclampedMaxTokens = requestedMax
        } else {
            unclampedMaxTokens = defaultMaxTokens(for: request.modelID)
        }

        let finalMaxTokens = maxTokensCap.map { min(unclampedMaxTokens, $0) } ?? unclampedMaxTokens
        let shouldSendThinking: Bool
        if wantsThinking {
            if usesAdaptiveThinking {
                shouldSendThinking = finalMaxTokens > 0
            } else if finalMaxTokens > 1024 {
                budget = max(1024, min(budget, finalMaxTokens - 1024))
                shouldSendThinking = budget < finalMaxTokens
            } else {
                shouldSendThinking = false
            }
        } else {
            shouldSendThinking = false
        }

        return (shouldSendThinking, usesAdaptiveThinking, finalMaxTokens, budget)
    }

    public static func buildRequestBody(
        _ request: LLMChatRequest,
        includeCacheControl: Bool? = nil,
        includeNativeSearch: Bool? = nil,
        includeThinking: Bool = true,
        maxTokensCap: Int? = nil
    ) -> [String: Any] {
        let useCache = includeCacheControl ?? request.enablePromptCaching
        let useNativeSearch = includeNativeSearch ?? request.enableNativeSearch
        let sanitizedMessages = LLMMessagePreprocessor.sanitizeToolHistory(request.messages)
        let (shouldSendThinking, usesAdaptiveThinking, finalMaxTokens, budget) = thinkingPlan(
            request, messages: sanitizedMessages, includeThinking: includeThinking, maxTokensCap: maxTokensCap
        )

        var wireMessages: [[String: Any]] = []

        for msg in sanitizedMessages {
            let roleStr = msg.role == .assistant ? "assistant" : "user"
            var blocks: [[String: Any]] = []

            if msg.role == .tool {
                blocks.append([
                    "type": "tool_result",
                    "tool_use_id": msg.toolCallID ?? "",
                    "content": msg.content
                ])
            } else if msg.role == .assistant && !msg.toolCalls.isEmpty {
                if shouldSendThinking {
                    for tb in msg.thinkingBlocks {
                        switch tb.kind {
                        case .thinking:
                            if let sig = tb.signature, !sig.isEmpty {
                                blocks.append([
                                    "type": "thinking",
                                    "thinking": tb.thinking,
                                    "signature": sig
                                ])
                            }
                        case .redactedThinking:
                            if let data = tb.redactedData, !data.isEmpty {
                                blocks.append([
                                    "type": "redacted_thinking",
                                    "data": data
                                ])
                            }
                        }
                    }
                }
                if !msg.content.isEmpty {
                    blocks.append(["type": "text", "text": msg.content])
                }
                for call in msg.toolCalls {
                    blocks.append([
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.name,
                        "input": call.argumentsDictionary
                    ])
                }
            } else {
                if msg.role == .user {
                    for att in msg.attachments {
                        if att.kind == .image, let base64 = att.dataBase64 {
                            blocks.append([
                                "type": "image",
                                "source": [
                                    "type": "base64",
                                    "media_type": att.mimeType,
                                    "data": base64
                                ]
                            ])
                        } else if att.kind == .document, att.mimeType == "application/pdf", let base64 = att.dataBase64 {
                            blocks.append([
                                "type": "document",
                                "source": [
                                    "type": "base64",
                                    "media_type": "application/pdf",
                                    "data": base64
                                ]
                            ])
                        }
                    }
                }

                let textPart = LLMMessagePreprocessor.composeTextWithDocuments(
                    text: msg.content,
                    attachments: msg.attachments,
                    includePDFText: false
                )
                if !textPart.isEmpty {
                    blocks.append([
                        "type": "text",
                        "text": textPart
                    ])
                } else if blocks.isEmpty {
                    let placeholder = (msg.role == .assistant && !msg.attachments.isEmpty)
                        ? "[Generated image: \(msg.attachments.map(\.fileName).joined(separator: ", "))]"
                        : "..."
                    blocks.append([
                        "type": "text",
                        "text": placeholder
                    ])
                }
            }

            if let last = wireMessages.last, (last["role"] as? String) == roleStr,
               var existingBlocks = last["content"] as? [[String: Any]] {
                let incomingHasThinking = blocks.contains {
                    let t = ($0["type"] as? String) ?? ""
                    return t == "thinking" || t == "redacted_thinking"
                }
                let existingHasNonThinking = existingBlocks.contains {
                    let t = ($0["type"] as? String) ?? ""
                    return t != "thinking" && t != "redacted_thinking"
                }
                if roleStr == "assistant" && incomingHasThinking && existingHasNonThinking {
                    wireMessages.append([
                        "role": "user",
                        "content": [["type": "text", "text": "Continue"]]
                    ])
                    wireMessages.append([
                        "role": roleStr,
                        "content": blocks
                    ])
                } else {
                    existingBlocks.append(contentsOf: blocks)
                    wireMessages[wireMessages.count - 1]["content"] = existingBlocks
                }
            } else {
                wireMessages.append([
                    "role": roleStr,
                    "content": blocks
                ])
            }
        }

        if let firstRole = wireMessages.first?["role"] as? String, firstRole != "user" {
            wireMessages.insert([
                "role": "user",
                "content": [["type": "text", "text": "Continue"]]
            ], at: 0)
        }

        if useCache && !wireMessages.isEmpty {
            let indicesToTag = wireMessages.count >= 2
                ? [wireMessages.count - 2, wireMessages.count - 1]
                : [wireMessages.count - 1]
            for idx in indicesToTag {
                if var blocks = wireMessages[idx]["content"] as? [[String: Any]], !blocks.isEmpty {
                    var lastBlock = blocks[blocks.count - 1]
                    lastBlock["cache_control"] = ["type": "ephemeral"]
                    blocks[blocks.count - 1] = lastBlock
                    wireMessages[idx]["content"] = blocks
                }
            }
        }

        var body: [String: Any] = [
            "model": request.modelID,
            "max_tokens": finalMaxTokens,
            "messages": wireMessages,
            "stream": true
        ]

        let trimmedSystem = request.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSystem.isEmpty {
            if useCache {
                body["system"] = [[
                    "type": "text",
                    "text": trimmedSystem,
                    "cache_control": ["type": "ephemeral"]
                ]]
            } else {
                body["system"] = trimmedSystem
            }
        }

        var allTools: [[String: Any]] = request.tools.map { tool in
            [
                "name": tool.name,
                "description": tool.description,
                "input_schema": tool.parametersObject
            ]
        }
        if useNativeSearch && !allTools.contains(where: { ($0["name"] as? String) == "web_search" }) {
            allTools.append([
                "type": "web_search_20250305",
                "name": "web_search",
                "max_uses": 3
            ])
        }
        if !allTools.isEmpty {
            body["tools"] = allTools
        }

        if shouldSendThinking {
            if usesAdaptiveThinking {
                body["thinking"] = ["type": "adaptive", "display": "summarized"]
            } else {
                body["thinking"] = [
                    "type": "enabled",
                    "budget_tokens": budget
                ]
            }
        } else if let temp = request.temperature {
            body["temperature"] = min(1.0, max(0.0, temp))
        }

        if let schema = request.schemaObject { body["output_config"] = ["format": ["type": "json_schema", "schema": schema]] }
        return body
    }

    public static let thinkingOutputCap = 32_000

    public static func defaultMaxTokens(for modelID: String) -> Int {
        let lower = modelID.lowercased()
        let isLegacyClaude3 = lower.contains("claude-3-")
            && !lower.contains("claude-3-5")
            && !lower.contains("claude-3-7")
        return isLegacyClaude3 ? 4096 : 8192
    }

    public static func fetchModels(
        baseURL: String,
        apiKey: String,
        customHeaders: [CustomHeader],
        session: URLSession
    ) async throws -> [ModelSpec] {
        let req = try LLMHTTPPolicy.makeModelsGETRequest(
            baseURL: baseURL,
            protocolType: .anthropic,
            authHeader: apiKey.isEmpty ? nil : ("x-api-key", apiKey),
            extraHeaders: [("anthropic-version", anthropicVersion)],
            customHeaders: customHeaders
        )

        return try await ModelListTransport.pages(request: req, session: session, itemsKey: "data", cursorName: "after_id") { page, items in
            let models = try items.map { item -> ModelSpec in
                guard let id = item["id"] as? String, !id.isEmpty else { throw URLError(.cannotParseResponse) }
                let capabilities = item["capabilities"] as? [String: Any]
                let imageInput = capabilities?["image_input"] as? [String: Any]
                let vision = imageInput?["supported"] as? Bool
                var model = ModelSpec(id: id, displayName: item["display_name"] as? String, supportsVision: vision)
                if let vision {
                    var media = ModelMediaCapabilities()
                    media[.imageInput] = vision
                    model.reportedMedia = media
                }
                return model
            }
            guard page["has_more"] as? Bool == true else { return (models, nil) }
            guard let last = page["last_id"] as? String, !last.isEmpty else { throw URLError(.cannotParseResponse) }
            return (models, last)
        }
    }

    public static let protocolAdapter: any LLMProtocolAdapter = ClosureLLMProtocolAdapter(
        protocolType: .anthropic,
        streamChat: { request, capabilityCache, keyRouter, session in
            streamChat(request, capabilityCache: capabilityCache, keyRouter: keyRouter, session: session)
        },
        fetchModels: { baseURL, apiKey, customHeaders, session in
            try await fetchModels(baseURL: baseURL, apiKey: apiKey, customHeaders: customHeaders, session: session)
        }
    )
}
