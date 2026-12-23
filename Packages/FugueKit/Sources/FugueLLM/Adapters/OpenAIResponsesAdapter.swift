import CryptoKit
import Foundation
import FugueCore

/// Native adapter for the OpenAI Responses API (`/v1/responses`), supporting SSE text deltas,
/// reasoning summaries, native `web_search_preview`, and multi-turn `function_call` / `function_call_output`.
public enum OpenAIResponsesAdapter {
    private struct WireOptions: Sendable {
        var useReasoningOption: Bool
        var useReasoningSummary: Bool
        var includeEncryptedReasoning: Bool
        var useNativeSearch: Bool
        var useStoreFalse: Bool
        var useSamplingParams: Bool
    }

    public struct StreamParserState: Sendable {
        public var activeFunctionCalls: [String: (callID: String, name: String, arguments: String)] = [:]
        public var emittedToolCallIDs: Set<String> = []
        public var emittedImageIDs: Set<String> = []
        public var emittedGroundingURLs: Set<String> = []
        public var emittedVisibleItemKeys: Set<String> = []
        public var emittedVisibleText: Bool { !emittedVisibleItemKeys.isEmpty }
        public var completed = false
        public var reportedFinish = false
        private let retainsToolOutput: Bool
        private var toolOutput: [Int: (data: Data, callID: String?)] = [:]
        private var byteCount = 0
        private var hasReasoningItem = false

        private var positions: [String: Int] = [:]

        fileprivate mutating func resetReplay() {
            toolOutput.removeAll(keepingCapacity: true)
            positions.removeAll(keepingCapacity: true)
            byteCount = 0
            hasReasoningItem = false
        }

        public mutating func retain(_ item: [String: Any], at index: Int?) throws {
            guard retainsToolOutput, let type = item["type"] as? String,
                  ["reasoning", "function_call", "web_search_call", "message"].contains(type),
                  type != "message" || item["role"] as? String == "assistant" else { return }
            let identifier = (item["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let position = identifier.flatMap { positions[$0] } ?? index ?? ((toolOutput.keys.max() ?? -1) + 1)
            guard (0..<128).contains(position) else { throw LLMError.interruptedStream }
            let data = try JSONSerialization.data(withJSONObject: item)
            byteCount += data.count - (toolOutput[position]?.data.count ?? 0)
            guard byteCount <= 4 * 1024 * 1024 else { throw LLMError.interruptedStream }
            if type == "reasoning" { hasReasoningItem = true }
            if toolOutput[position] != nil { positions = positions.filter { $0.value != position } }
            if let identifier { positions[identifier] = position }
            toolOutput[position] = (data, type == "function_call" ? item["call_id"] as? String : nil)
        }

        public func replayEvent() -> LLMStreamEvent? {
            guard hasReasoningItem, !emittedToolCallIDs.isEmpty else { return nil }
            let items = toolOutput.sorted { $0.key < $1.key }.map(\.value)
            let calls = items.compactMap(\.callID)
            guard calls.count == emittedToolCallIDs.count, Set(calls) == emittedToolCallIDs else { return nil }
            return .responsesToolOutput(items: items.map(\.data), orderedCallIDs: calls)
        }

        public init(retainsToolOutput: Bool = true) {
            self.retainsToolOutput = retainsToolOutput
        }
    }

    private static func isReasoningFamilyModel(_ modelID: String) -> Bool {
        let lower = modelID.lowercased()
        let base = lower.split(separator: "/").last.map(String.init) ?? lower
        if base.contains("-chat") { return false }
        return base.contains("reasoner") || ["o1", "o3", "o4", "gpt-5", "gpt-6"].contains { base.hasPrefix($0) }
    }

    private static func usesStatelessToolReasoning(_ request: LLMChatRequest) -> Bool {
        request.messages.contains { !$0.responsesToolOutput.isEmpty }
            || (!request.tools.isEmpty && (request.supportsReasoning || isReasoningFamilyModel(request.modelID)))
    }

    public static func streamChat(
        _ request: LLMChatRequest,
        capabilityCache: GatewayCapabilityCache = .shared,
        keyRouter: APIKeyPoolRouter = .shared,
        session: URLSession
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let wantsReasoning = request.supportsReasoning && request.enableThinking
        let statelessToolReasoning = usesStatelessToolReasoning(request)
        let unsupported = capabilityCache.unsupportedFeatures(
            protocolType: .openAIResponses,
            baseURL: request.baseURL,
            modelID: request.modelID, chatGPTPlan: request.chatGPTPlanToken != nil
        )
        let initial = WireOptions(
            useReasoningOption: wantsReasoning && !unsupported.contains(.reasoningParams),
            useReasoningSummary: wantsReasoning && !unsupported.contains(.reasoningSummary),
            includeEncryptedReasoning: statelessToolReasoning && !request.tools.isEmpty && !unsupported.contains(.encryptedReasoning),
            useNativeSearch: request.enableNativeSearch && !unsupported.contains(.nativeSearch),
            useStoreFalse: statelessToolReasoning || !unsupported.contains(.storeFlag),
            useSamplingParams: !unsupported.contains(.samplingParams)
        )

        let omitSamplingByModel = isReasoningFamilyModel(request.modelID) || wantsReasoning
        let hasSamplingParams = !omitSamplingByModel && (request.temperature != nil || request.topP < 0.999)

        return LLMResilienceExecutor.streamWithResilience(
            request: request,
            initialState: initial,
            capabilityCache: capabilityCache,
            keyRouter: keyRouter,
            session: session,
            buildURLRequest: { activeKey, state in
                let body = buildRequestBody(
                    request,
                    includeReasoning: state.useReasoningOption,
                    includeReasoningSummary: state.useReasoningSummary,
                    includeEncryptedReasoning: state.includeEncryptedReasoning,
                    includeNativeSearch: state.useNativeSearch,
                    includeStoreFalse: state.useStoreFalse,
                    includeSamplingParams: state.useSamplingParams
                )
                return try LLMHTTPPolicy.makeStreamingPOSTRequest(
                    for: request,
                    protocolType: .openAIResponses,
                    authHeader: activeKey.isEmpty ? nil : ("Authorization", "Bearer \(activeKey)"),
                    body: body
                )
            },
            degradeOn400: { _, detail, state, newlyDisabled in
                let lower = detail.lowercased()
                if LLMHTTPPolicy.isUnrecoverable400(lower) {
                    return false
                }
                if state.includeEncryptedReasoning && (lower.contains("encrypted_content")
                    || (lower.contains("include") && LLMHTTPPolicy.isGenericParameterRejection400(lower))) {
                    state.includeEncryptedReasoning = false
                    newlyDisabled.insert(.encryptedReasoning)
                    return true
                }
                if request.chatGPTPlanToken == nil && !statelessToolReasoning && state.useStoreFalse && lower.contains("store") {
                    state.useStoreFalse = false
                    newlyDisabled.insert(.storeFlag)
                    return true
                }
                if state.useReasoningOption && state.useReasoningSummary
                    && lower.contains("reasoning") && lower.contains("summar") {
                    state.useReasoningSummary = false
                    newlyDisabled.insert(.reasoningSummary)
                    return true
                }
                if state.useReasoningOption && (lower.contains("reasoning") || lower.contains("effort")) {
                    state.useReasoningOption = false
                    newlyDisabled.insert(.reasoningParams)
                    return true
                }
                if hasSamplingParams && state.useSamplingParams && (lower.contains("temperature") || lower.contains("top_p")) {
                    state.useSamplingParams = false
                    newlyDisabled.insert(.samplingParams)
                    return true
                }
                let mentionsNativeSearch = LLMHTTPPolicy.mentionsNativeSearchIdentifier(lower)
                if state.useNativeSearch && (mentionsNativeSearch || (request.tools.isEmpty && (lower.contains("tools") || lower.contains("tool")))) {
                    state.useNativeSearch = false
                    newlyDisabled.insert(.nativeSearch)
                    return true
                }
                let mentionsCustomToolsOnly = !request.tools.isEmpty
                    && !mentionsNativeSearch
                    && (lower.contains("tools") || lower.contains("tool"))
                // An unspecified rejection is evidence for this request only.
                if !mentionsCustomToolsOnly && LLMHTTPPolicy.isGenericParameterRejection400(lower) {
                    if state.useNativeSearch && request.tools.isEmpty {
                        state.useNativeSearch = false
                        return true
                    }
                    if state.useReasoningOption && state.useReasoningSummary {
                        state.useReasoningSummary = false
                        return true
                    }
                    if state.useReasoningOption {
                        state.useReasoningOption = false
                        return true
                    }
                }
                return false
            },
            consumeStream: { bytes, response, touch, continuation in
                try await consumeAcceptedResponse(
                    bytes: bytes,
                    response: response,
                    expectsImage: request.wantsImage,
                    requiresCompletedEvent: request.chatGPTPlanToken != nil,
                    retainsToolOutput: !request.tools.isEmpty,
                    onActivity: touch,
                    continuation: continuation
                )
            }
        )
    }

    // MARK: - Request Builder

    public static func reasoningEffort(for budgetTokens: Int) -> String {
        switch budgetTokens {
        case ..<4096: return "low"
        case 4096..<12288: return "medium"
        default: return "high"
        }
    }

    public static func attachmentPlaceholder(for attachments: [MessageAttachment]) -> String {
        if attachments.contains(where: { $0.kind == .image }) {
            return "[图片]"
        }
        return "[附件]"
    }

    public static func buildRequestBody(
        _ request: LLMChatRequest,
        includeReasoning: Bool = true,
        includeReasoningSummary: Bool = true,
        includeEncryptedReasoning: Bool = true,
        includeNativeSearch: Bool = false,
        includeStoreFalse: Bool = true,
        includeSamplingParams: Bool = true
    ) -> [String: Any] {
        let sanitizedMessages = LLMMessagePreprocessor.sanitizeToolHistory(request.messages)
        var inputItems: [[String: Any]] = []

        for msg in sanitizedMessages {
            switch msg.role {
            case .system:
                continue

            case .user:
                var contentParts: [[String: Any]] = []
                if !msg.content.isEmpty {
                    contentParts.append([
                        "type": "input_text",
                        "text": msg.content
                    ])
                }
                for att in msg.attachments {
                    switch att.kind {
                    case .image:
                        if let b64 = att.dataBase64, !b64.isEmpty {
                            contentParts.append([
                                "type": "input_image",
                                "image_url": "data:\(att.mimeType);base64,\(b64)"
                            ])
                        }
                    case .document:
                        if att.mimeType == "application/pdf", let b64 = att.dataBase64, !b64.isEmpty {
                            contentParts.append([
                                "type": "input_file",
                                "filename": att.fileName,
                                "file_data": "data:application/pdf;base64,\(b64)"
                            ])
                        } else if (att.extractedText?.isEmpty == false) || (att.dataBase64?.isEmpty == false) {
                            let composed = LLMMessagePreprocessor.composeTextWithDocuments(text: "", attachments: [att], includePDFText: true)
                            if !composed.isEmpty {
                                contentParts.append([
                                    "type": "input_text",
                                    "text": composed
                                ])
                            }
                        }
                    }
                }
                if contentParts.isEmpty {
                    contentParts.append([
                        "type": "input_text",
                        "text": attachmentPlaceholder(for: msg.attachments)
                    ])
                }
                inputItems.append([
                    "type": "message",
                    "role": "user",
                    "content": contentParts
                ])

            case .assistant:
                if !msg.responsesToolOutput.isEmpty {
                    let originalItems = msg.responsesToolOutput.compactMap { data in
                        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    }
                    inputItems.append(contentsOf: originalItems)
                    continue
                }
                if !msg.content.isEmpty {
                    inputItems.append([
                        "type": "message",
                        "role": "assistant",
                        "content": [
                            ["type": "output_text", "text": msg.content]
                        ]
                    ])
                } else if msg.toolCalls.isEmpty {
                    inputItems.append([
                        "type": "message",
                        "role": "assistant",
                        "content": [
                            ["type": "output_text", "text": attachmentPlaceholder(for: msg.attachments)]
                        ]
                    ])
                }
                for call in msg.toolCalls {
                    inputItems.append([
                        "type": "function_call",
                        "call_id": call.id,
                        "name": call.name,
                        "arguments": call.argumentsJSON
                    ])
                }

            case .tool:
                if let callID = msg.toolCallID, !callID.isEmpty {
                    inputItems.append([
                        "type": "function_call_output",
                        "call_id": callID,
                        "output": msg.content
                    ])
                }
            }
        }

        var body: [String: Any] = [
            "model": request.modelID,
            "input": inputItems,
            "stream": true
        ]
        let statelessToolReasoning = usesStatelessToolReasoning(request)
        if request.chatGPTPlanToken != nil || includeStoreFalse || statelessToolReasoning {
            body["store"] = false
            if includeEncryptedReasoning, statelessToolReasoning, !request.tools.isEmpty {
                body["include"] = ["reasoning.encrypted_content"]
            }
        }

        let instructions = request.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instructions.isEmpty {
            body["instructions"] = instructions
        }

        let isReasoningEnabled = request.supportsReasoning && request.enableThinking
        if includeReasoning && isReasoningEnabled {
            var reasoningObj: [String: Any] = [
                "effort": reasoningEffort(for: request.thinkingBudgetTokens)
            ]
            if includeReasoningSummary {
                reasoningObj["summary"] = "auto"
            }
            body["reasoning"] = reasoningObj
        }

        let omitSampling = !includeSamplingParams || isReasoningFamilyModel(request.modelID) || isReasoningEnabled
        if !omitSampling {
            if let temp = request.temperature {
                body["temperature"] = temp
            }
            if request.topP < 0.999 {
                body["top_p"] = request.topP
            }
        }

        if let maxTokens = request.maxOutputTokens, maxTokens > 0 {
            body["max_output_tokens"] = maxTokens
        }

        var tools: [[String: Any]] = []
        for tool in request.tools {
            tools.append([
                "type": "function",
                "name": tool.name,
                "description": tool.description,
                "parameters": tool.parametersObject,
                "strict": false
            ])
        }
        if request.wantsImage {
            tools.append(["type": "image_generation", "action": "edit", "output_format": "png"])
            body["tool_choice"] = ["type": "image_generation"]
        }
        if includeNativeSearch {
            tools.append(["type": "web_search_preview"])
        }
        if !tools.isEmpty {
            body["tools"] = tools
        }

        if let schema = request.schemaObject { body["text"] = ["format": ["type": "json_schema", "name": "result", "strict": true, "schema": schema]] }
        return body
    }

    // MARK: - Stream Consumer & Event Parser

    private static func consumeAcceptedResponse(
        bytes: URLSession.AsyncBytes,
        response: URLResponse,
        expectsImage: Bool,
        requiresCompletedEvent: Bool,
        retainsToolOutput: Bool,
        onActivity: @escaping @Sendable () -> Void,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        if !requiresCompletedEvent, try await LLMHTTPPolicy.consumeNonStreamingJSONIfNeeded(
            bytes: bytes,
            response: response,
            maximumBytes: expectsImage ? 20 * 1024 * 1024 : 16 * 1024 * 1024,
            onActivity: onActivity,
            continuation: continuation,
            handle: { fullData in
                for event in try parseNonStreamingResponse(fullData, retainsToolOutput: retainsToolOutput) {
                    continuation.yield(event)
                }
            }
        ) {
            return
        }

        var state = StreamParserState(retainsToolOutput: retainsToolOutput)
        for try await dataPart in SSEDecoder.events(bytes, maximumBytes: expectsImage ? 20 * 1024 * 1024 : SSEDecoder.defaultMaximumBytes, onActivity: onActivity) {
            try Task.checkCancellation()
            if dataPart == "[DONE]" {
                if requiresCompletedEvent { throw LLMError.interruptedStream }
                if let replay = state.replayEvent() { continuation.yield(replay) }
                state.completed = true
                break
            }
            if dataPart.isEmpty { continue }
            let obj = try SSEDecoder.jsonObject(dataPart)
            if requiresCompletedEvent, obj["type"] as? String == "response.incomplete" { throw LLMError.interruptedStream }
            let events = try parseSSEEventObject(obj, state: &state)
            for event in events {
                continuation.yield(event)
            }
            if state.completed { break }
        }

        guard state.completed else {
            throw LLMError.interruptedStream
        }
    }

    private static func generatedImage(_ item: [String: Any], state: inout StreamParserState) -> LLMStreamEvent? {
        guard item["type"] as? String == "image_generation_call",
              let encoded = item["result"] as? String, !encoded.isEmpty else { return nil }
        let rawID = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dedupKey: String
        if !rawID.isEmpty {
            dedupKey = rawID
        } else {
            let digest = SHA256.hash(data: Data(encoded.utf8))
            dedupKey = "sha256:" + digest.lowercaseHexString()
        }
        if state.emittedImageIDs.contains(dedupKey) { return nil }
        let padding = encoded.hasSuffix("==") ? 2 : (encoded.hasSuffix("=") ? 1 : 0)
        let attachment = MessageAttachment(
            kind: .image,
            fileName: "edited.png",
            mimeType: "image/png",
            dataBase64: encoded,
            extractedText: nil,
            byteSize: max(0, encoded.utf8.count / 4 * 3 - padding)
        ).withBoundedImagePayload
        guard attachment.dataBase64 != nil else { return nil }
        state.emittedImageIDs.insert(dedupKey)
        return .attachmentDelta(attachment)
    }

    private static func groundingEvent(
        from annotation: [String: Any],
        state: inout StreamParserState
    ) -> LLMStreamEvent? {
        let type = (annotation["type"] as? String ?? "").lowercased()
        guard type == "url_citation" || type == "citation" else { return nil }
        guard let rawURL = (annotation["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty,
              let parsed = URL(string: rawURL),
              ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""),
              state.emittedGroundingURLs.insert(rawURL).inserted else {
            return nil
        }
        let rawTitle = (annotation["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = rawTitle.isEmpty ? (parsed.host ?? rawURL) : rawTitle
        return .groundingSource(title: title, url: rawURL)
    }

    private static func extractAnnotations(
        from item: [String: Any],
        state: inout StreamParserState
    ) -> [LLMStreamEvent] {
        var found: [LLMStreamEvent] = []
        if let content = item["content"] as? [[String: Any]] {
            for part in content {
                if let annotations = part["annotations"] as? [[String: Any]] {
                    for annotation in annotations {
                        if let ev = groundingEvent(from: annotation, state: &state) {
                            found.append(ev)
                        }
                    }
                }
            }
        }
        return found
    }

    private static let maximumFunctionCalls = 64
    private static let maximumToolIdentifierBytes = 256

    public static func parseSSEEventObject(
        _ obj: [String: Any],
        state: inout StreamParserState
    ) throws -> [LLMStreamEvent] {
        if let err = obj["error"] as? [String: Any],
           let message = err["message"] as? String {
            throw LLMError.apiError(EndpointRedactor.redactSecrets(in: message))
        }

        let eventType = obj["type"] as? String ?? ""
        var emitted: [LLMStreamEvent] = []

        func visibleItemKey(from dict: [String: Any], fallbackIndex: Int? = nil) -> String {
            if let itemID = dict["item_id"] as? String ?? dict["id"] as? String, !itemID.isEmpty {
                return "id:\(itemID)"
            }
            if let outIdx = dict["output_index"] as? Int ?? fallbackIndex {
                return "idx:\(outIdx)"
            }
            return "default"
        }

        switch eventType {
        case "response.output_text.delta", "response.refusal.delta":
            if let delta = obj["delta"] as? String, !delta.isEmpty {
                state.emittedVisibleItemKeys.insert(visibleItemKey(from: obj))
                emitted.append(.contentDelta(delta))
            }

        case "response.output_text.done":
            let key = visibleItemKey(from: obj)
            if !state.emittedVisibleItemKeys.contains(key),
               let text = obj["text"] as? String, !text.isEmpty {
                state.emittedVisibleItemKeys.insert(key)
                emitted.append(.contentDelta(text))
            }

        case "response.refusal.done":
            let key = visibleItemKey(from: obj)
            if !state.emittedVisibleItemKeys.contains(key),
               let refusal = obj["refusal"] as? String, !refusal.isEmpty {
                state.emittedVisibleItemKeys.insert(key)
                emitted.append(.contentDelta(refusal))
            }

        case "response.output_text.annotation.added":
            if let annotation = obj["annotation"] as? [String: Any],
               let ev = groundingEvent(from: annotation, state: &state) {
                emitted.append(ev)
            }

        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            if let delta = obj["delta"] as? String, !delta.isEmpty {
                emitted.append(.reasoningDelta(delta))
            }

        case "response.output_item.added":
            if let item = obj["item"] as? [String: Any],
               (item["type"] as? String) == "function_call" {
                let itemID = (item["id"] as? String) ?? (item["call_id"] as? String) ?? UUID().uuidString
                let callID = (item["call_id"] as? String) ?? itemID
                let name = (item["name"] as? String) ?? ""
                let args = (item["arguments"] as? String) ?? ""
                guard (state.activeFunctionCalls[itemID] != nil || state.activeFunctionCalls.count < maximumFunctionCalls),
                      itemID.utf8.count <= maximumToolIdentifierBytes,
                      callID.utf8.count <= maximumToolIdentifierBytes,
                      name.utf8.count <= maximumToolIdentifierBytes,
                      args.utf8.count <= 64 * 1024 else { throw LLMError.unavailableTool }
                state.activeFunctionCalls[itemID] = (callID: callID, name: name, arguments: args)
            }

        case "response.function_call_arguments.delta":
            let itemID = (obj["item_id"] as? String) ?? ""
            let delta = (obj["delta"] as? String) ?? ""
            if !itemID.isEmpty, var entry = state.activeFunctionCalls[itemID] {
                guard entry.arguments.utf8.count + delta.utf8.count <= 64 * 1024 else {
                    throw LLMError.unavailableTool
                }
                entry.arguments += delta
                state.activeFunctionCalls[itemID] = entry
            }

        case "response.function_call_arguments.done":
            let itemID = (obj["item_id"] as? String) ?? ""
            let finalArgs = (obj["arguments"] as? String)
            if var entry = state.activeFunctionCalls.removeValue(forKey: itemID) {
                if let finalArgs {
                    guard finalArgs.utf8.count <= 64 * 1024 else { throw LLMError.unavailableTool }
                    entry.arguments = finalArgs
                }
                if !entry.name.isEmpty {
                    guard state.emittedToolCallIDs.contains(entry.callID) || state.emittedToolCallIDs.count < maximumFunctionCalls else {
                        throw LLMError.unavailableTool
                    }
                    if state.emittedToolCallIDs.insert(entry.callID).inserted {
                        emitted.append(.toolCall(LLMToolCall(
                            id: entry.callID,
                            name: entry.name,
                            argumentsJSON: entry.arguments.isEmpty ? "{}" : entry.arguments
                        )))
                    }
                }
            }

        case "response.output_item.done":
            if let item = obj["item"] as? [String: Any] {
                try state.retain(item, at: obj["output_index"] as? Int)
                emitted.append(contentsOf: extractAnnotations(from: item, state: &state))
            }
            if let item = obj["item"] as? [String: Any], let image = generatedImage(item, state: &state) { emitted.append(image) }
            if let item = obj["item"] as? [String: Any],
               (item["type"] as? String) == "function_call" {
                let itemID = (item["id"] as? String) ?? (item["call_id"] as? String) ?? ""
                let cached = state.activeFunctionCalls.removeValue(forKey: itemID)
                let callID = (item["call_id"] as? String) ?? cached?.callID ?? itemID
                let name = (item["name"] as? String) ?? cached?.name ?? ""
                let args = (item["arguments"] as? String) ?? cached?.arguments ?? "{}"
                guard callID.utf8.count <= maximumToolIdentifierBytes,
                      name.utf8.count <= maximumToolIdentifierBytes,
                      args.utf8.count <= 64 * 1024 else { throw LLMError.unavailableTool }
                if !name.isEmpty && !callID.isEmpty {
                    guard state.emittedToolCallIDs.contains(callID) || state.emittedToolCallIDs.count < maximumFunctionCalls else {
                        throw LLMError.unavailableTool
                    }
                    if state.emittedToolCallIDs.insert(callID).inserted {
                        emitted.append(.toolCall(LLMToolCall(
                            id: callID,
                            name: name,
                            argumentsJSON: args.isEmpty ? "{}" : args
                        )))
                    }
                }
            }

        case "response.completed", "response.incomplete":
            let isIncomplete = eventType == "response.incomplete"
            state.completed = true
            if let resp = obj["response"] as? [String: Any] {
                let outputs = resp["output"] as? [[String: Any]] ?? []
                if !outputs.isEmpty { state.resetReplay() }
                let hadUntrackedVisible = state.emittedVisibleItemKeys.contains("default")
                for (index, item) in outputs.enumerated() {
                    try state.retain(item, at: index)
                    if let image = generatedImage(item, state: &state) { emitted.append(image) }
                    emitted.append(contentsOf: extractAnnotations(from: item, state: &state))
                    let kind = item["type"] as? String ?? ""
                    let itemKey = visibleItemKey(from: item, fallbackIndex: index)
                    let idxKey = "idx:\(index)"
                    let allowTextFallback = !hadUntrackedVisible
                        && !state.emittedVisibleItemKeys.contains(itemKey)
                        && !state.emittedVisibleItemKeys.contains(idxKey)
                    if kind == "function_call" {
                        let itemID = (item["id"] as? String) ?? (item["call_id"] as? String) ?? ""
                        let cached = state.activeFunctionCalls.removeValue(forKey: itemID)
                        let callID = (item["call_id"] as? String) ?? cached?.callID ?? (itemID.isEmpty ? UUID().uuidString : itemID)
                        let name = (item["name"] as? String) ?? cached?.name ?? ""
                        let args = (item["arguments"] as? String) ?? cached?.arguments ?? "{}"
                        guard callID.utf8.count <= maximumToolIdentifierBytes,
                              name.utf8.count <= maximumToolIdentifierBytes,
                              args.utf8.count <= 64 * 1024 else { throw LLMError.unavailableTool }
                        if !name.isEmpty {
                            guard state.emittedToolCallIDs.contains(callID) || state.emittedToolCallIDs.count < maximumFunctionCalls else {
                                throw LLMError.unavailableTool
                            }
                            if state.emittedToolCallIDs.insert(callID).inserted {
                                emitted.append(.toolCall(LLMToolCall(
                                    id: callID,
                                    name: name,
                                    argumentsJSON: args.isEmpty ? "{}" : args
                                )))
                            }
                        }
                    } else if allowTextFallback && kind == "message", let content = item["content"] as? [[String: Any]] {
                        for part in content {
                            let partType = part["type"] as? String ?? ""
                            if partType == "refusal", let refusal = part["refusal"] as? String, !refusal.isEmpty {
                                state.emittedVisibleItemKeys.insert(itemKey)
                                state.emittedVisibleItemKeys.insert(idxKey)
                                emitted.append(.contentDelta(refusal))
                            } else if let text = part["text"] as? String, !text.isEmpty {
                                state.emittedVisibleItemKeys.insert(itemKey)
                                state.emittedVisibleItemKeys.insert(idxKey)
                                emitted.append(.contentDelta(text))
                            }
                        }
                    } else if allowTextFallback && kind == "refusal", let refusal = item["refusal"] as? String, !refusal.isEmpty {
                        state.emittedVisibleItemKeys.insert(itemKey)
                        state.emittedVisibleItemKeys.insert(idxKey)
                        emitted.append(.contentDelta(refusal))
                    }
                }
                emitted.append(contentsOf: extractUsageAndFinishEvents(from: resp, state: &state, isIncompleteEvent: isIncomplete))
            } else if isIncomplete && !state.reportedFinish {
                state.reportedFinish = true
                emitted.append(.finished(.length))
            }
            if let replay = state.replayEvent() { emitted.append(replay) }

        case "response.failed":
            let resp = obj["response"] as? [String: Any]
            let errObj = resp?["error"] as? [String: Any]
            let msg = (errObj?["message"] as? String) ?? String(localized: "Responses API 请求失败")
            throw LLMError.apiError(EndpointRedactor.redactSecrets(in: msg))

        case "error":
            let msg = (obj["message"] as? String) ?? String(localized: "Responses API 流式错误")
            throw LLMError.apiError(EndpointRedactor.redactSecrets(in: msg))

        default:
            break
        }

        return emitted
    }

    private static func extractUsageAndFinishEvents(
        from resp: [String: Any],
        state: inout StreamParserState,
        isIncompleteEvent: Bool = false
    ) -> [LLMStreamEvent] {
        var events: [LLMStreamEvent] = []
        if let usage = resp["usage"] as? [String: Any] {
            let inputTokens = LLMUsage.valid(usage["input_tokens"] as? Int)
            let outputTokens = LLMUsage.valid(usage["output_tokens"] as? Int)
            if inputTokens != nil || outputTokens != nil {
                events.append(.usage(promptTokens: inputTokens, completionTokens: outputTokens))
            }
            if let details = usage["input_tokens_details"] as? [String: Any],
               let cached = LLMUsage.valid(details["cached_tokens"] as? Int), cached > 0 {
                events.append(.cacheUsage(cachedTokens: cached, cacheWriteTokens: nil))
            }
        }
        if !state.reportedFinish,
           let incomplete = resp["incomplete_details"] as? [String: Any],
           let reasonRaw = incomplete["reason"] as? String {
            if reasonRaw == "max_output_tokens" {
                state.reportedFinish = true
                events.append(.finished(.length))
            } else if let mapped = LLMFinishReason.fromProviderValue(reasonRaw) {
                state.reportedFinish = true
                events.append(.finished(mapped))
            } else if isIncompleteEvent {
                state.reportedFinish = true
                events.append(.finished(.length))
            }
        } else if isIncompleteEvent && !state.reportedFinish {
            state.reportedFinish = true
            events.append(.finished(.length))
        }
        return events
    }

    public static func readNonStreamingData<Bytes: AsyncSequence>(
        _ bytes: Bytes,
        maximumBytes: Int = 16 * 1024 * 1024,
        onActivity: @escaping @Sendable () -> Void
    ) async throws -> Data where Bytes.Element == UInt8 {
        try await LLMHTTPPolicy.readNonStreamingData(bytes, maximumBytes: maximumBytes, onActivity: onActivity)
    }

    public static func parseNonStreamingResponse(_ data: Data, retainsToolOutput: Bool = true) throws -> [LLMStreamEvent] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.emptyResponse
        }
        if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
            throw LLMError.apiError(EndpointRedactor.redactSecrets(in: msg))
        }
        var state = StreamParserState(retainsToolOutput: retainsToolOutput)
        var events: [LLMStreamEvent] = []
        if let outputs = obj["output"] as? [[String: Any]] {
            for (index, item) in outputs.enumerated() {
                try state.retain(item, at: index)
                let kind = item["type"] as? String ?? ""
                if let image = generatedImage(item, state: &state) { events.append(image) }
                else if kind == "message", let content = item["content"] as? [[String: Any]] {
                    events.append(contentsOf: extractAnnotations(from: item, state: &state))
                    for part in content {
                        let partType = part["type"] as? String ?? ""
                        if partType == "refusal", let refusal = part["refusal"] as? String, !refusal.isEmpty {
                            events.append(.contentDelta(refusal))
                        } else if let text = part["text"] as? String, !text.isEmpty {
                            events.append(.contentDelta(text))
                        } else if let refusal = part["refusal"] as? String, !refusal.isEmpty {
                            events.append(.contentDelta(refusal))
                        }
                    }
                } else if kind == "refusal",
                          let refusal = (item["refusal"] as? String) ?? (item["text"] as? String),
                          !refusal.isEmpty {
                    events.append(.contentDelta(refusal))
                } else if kind == "reasoning", let summaries = item["summary"] as? [[String: Any]] {
                    for s in summaries {
                        if let text = s["text"] as? String, !text.isEmpty {
                            events.append(.reasoningDelta(text))
                        }
                    }
                } else if kind == "function_call",
                          let name = item["name"] as? String, !name.isEmpty {
                    let callID = (item["call_id"] as? String) ?? (item["id"] as? String) ?? UUID().uuidString
                    let args = (item["arguments"] as? String) ?? "{}"
                    guard callID.utf8.count <= maximumToolIdentifierBytes,
                          name.utf8.count <= maximumToolIdentifierBytes,
                          args.utf8.count <= 64 * 1024,
                          state.emittedToolCallIDs.contains(callID) || state.emittedToolCallIDs.count < maximumFunctionCalls else {
                        throw LLMError.unavailableTool
                    }
                    if state.emittedToolCallIDs.insert(callID).inserted {
                        events.append(.toolCall(LLMToolCall(id: callID, name: name, argumentsJSON: args.isEmpty ? "{}" : args)))
                    }
                }
            }
        } else if let text = obj["output_text"] as? String, !text.isEmpty {
            events.append(.contentDelta(text))
        } else if let refusal = obj["refusal"] as? String, !refusal.isEmpty {
            events.append(.contentDelta(refusal))
        }
        events.append(contentsOf: extractUsageAndFinishEvents(from: obj, state: &state))
        if let replay = state.replayEvent() { events.append(replay) }
        return events
    }

    public static let protocolAdapter: any LLMProtocolAdapter = ClosureLLMProtocolAdapter(
        protocolType: .openAIResponses,
        streamChat: { request, capabilityCache, keyRouter, session in
            streamChat(request, capabilityCache: capabilityCache, keyRouter: keyRouter, session: session)
        },
        fetchModels: { baseURL, apiKey, customHeaders, session in
            try await OpenAICompatibleAdapter.fetchModels(baseURL: baseURL, apiKey: apiKey, customHeaders: customHeaders, session: session)
        }
    )
}
