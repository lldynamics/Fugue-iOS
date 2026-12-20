import Foundation
import FugueCore

public enum LLMMessagePreprocessor {
    public static func validateAttachmentBudget(
        for request: LLMChatRequest,
        casStore: CASBlobStore = .shared
    ) throws {
        var remaining = 2 * MessageAttachment.maximumEncodedBytesPerMessage
        for message in request.messages {
            guard let size = MessageAttachment.encodedPayloadSize(message.attachments, in: casStore),
                  size <= remaining else {
                throw LLMError.apiError(String(localized: "附件总量过大，请减少附件后重试。"))
            }
            remaining -= size
        }
    }

    public static func hydrateCASAttachmentsIfNeeded(
        _ request: LLMChatRequest,
        from casStore: CASBlobStore = .shared
    ) -> LLMChatRequest {
        let needsHydration = request.messages.contains { msg in
            msg.attachments.contains {
                ($0.dataBase64 == nil && $0.blobDigest != nil)
                    || ($0.extractedText == nil && $0.extractedTextDigest != nil)
            }
        }
        guard needsHydration else { return request }
        let hydratedMessages = request.messages.map { msg in
            LLMPromptMessage(
                role: msg.role,
                content: msg.content,
                reasoningContent: msg.reasoningContent,
                thinkingBlocks: msg.thinkingBlocks,
                responsesToolOutput: msg.responsesToolOutput,
                attachments: msg.attachments.map { $0.hydratedForRequest(from: casStore) },
                toolCalls: msg.toolCalls,
                toolCallID: msg.toolCallID,
                toolName: msg.toolName
            )
        }
        var copy = LLMChatRequest(
            providerName: request.providerName,
            protocolType: request.protocolType,
            baseURL: request.baseURL,
            apiKey: request.apiKey,
            apiKeys: request.apiKeys,
            customHeaders: request.customHeaders,
            modelID: request.modelID,
            supportsReasoning: request.supportsReasoning,
            systemPrompt: request.systemPrompt,
            messages: hydratedMessages,
            temperature: request.temperature,
            topP: request.topP,
            maxOutputTokens: request.maxOutputTokens,
            enableThinking: request.enableThinking,
            thinkingBudgetTokens: request.thinkingBudgetTokens,
            enablePromptCaching: request.enablePromptCaching,
            enableNativeSearch: request.enableNativeSearch,
            idleTimeoutSeconds: request.idleTimeoutSeconds,
            tools: request.tools
        )
        copy.chatGPTPlanToken = request.chatGPTPlanToken
        copy.outputSchema = request.outputSchema
        copy.wantsImage = request.wantsImage
        copy.validateBeforeSending = request.validateBeforeSending
        return copy
    }

    static func toolArgumentsJSON(_ value: Any?) throws -> String {
        guard let value else { return "{}" }
        guard let object = value as? [String: Any], JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object), data.count <= 64 * 1024 else {
            throw LLMError.unavailableTool
        }
        return String(decoding: data, as: UTF8.self)
    }

    public static func composeTextWithDocuments(
        text: String,
        attachments: [MessageAttachment],
        includePDFText: Bool
    ) -> String {
        var blocks: [String] = []
        for item in attachments where item.kind == .document {
            if item.mimeType == "application/pdf" && !includePDFText && item.dataBase64 != nil {
                continue
            }
            let safeName = xmlEscapedAttribute(item.fileName)
            if let extracted = item.extractedText, !extracted.isEmpty {
                let safeBody = extracted.replacingOccurrences(
                    of: "</attachment>",
                    with: "<\\/attachment>",
                    options: .caseInsensitive
                )
                blocks.append("<attachment name=\"\(safeName)\">\n\(safeBody)\n</attachment>")
            } else {
                blocks.append(String(localized: "[附件: \(item.fileName) (\(item.formattedSize))]"))
            }
        }
        if !text.isEmpty {
            blocks.append(text)
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func xmlEscapedAttribute(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    public static func sanitizeToolHistory(_ messages: [LLMPromptMessage]) -> [LLMPromptMessage] {
        var result: [LLMPromptMessage] = []
        var index = 0
        while index < messages.count {
            let msg = messages[index]
            if msg.role == .tool {
                index += 1
                continue
            }
            if msg.role == .assistant && !msg.toolCalls.isEmpty {
                var nextIdx = index + 1
                var toolResponses: [LLMPromptMessage] = []
                while nextIdx < messages.count && messages[nextIdx].role == .tool {
                    toolResponses.append(messages[nextIdx])
                    nextIdx += 1
                }
                if toolResponses.isEmpty {
                    if !msg.content.isEmpty || !msg.reasoningContent.isEmpty || !msg.attachments.isEmpty {
                        result.append(LLMPromptMessage(
                            role: .assistant,
                            content: msg.content.isEmpty ? "..." : msg.content,
                            reasoningContent: msg.reasoningContent,
                            thinkingBlocks: [],
                            attachments: msg.attachments,
                            toolCalls: []
                        ))
                    }
                    index = nextIdx
                    continue
                }

                result.append(msg)
                var remainingResponses = toolResponses
                for call in msg.toolCalls {
                    if let matchPos = remainingResponses.firstIndex(where: { $0.toolCallID == call.id }) {
                        result.append(remainingResponses.remove(at: matchPos))
                    } else if let namePos = remainingResponses.firstIndex(where: { ($0.toolCallID ?? "").isEmpty && $0.toolName == call.name }) {
                        let matched = remainingResponses.remove(at: namePos)
                        result.append(LLMPromptMessage(
                            role: .tool,
                            content: matched.content,
                            responsesToolOutput: matched.responsesToolOutput,
                            attachments: matched.attachments,
                            toolCallID: call.id,
                            toolName: call.name
                        ))
                    } else {
                        result.append(LLMPromptMessage(
                            role: .tool,
                            content: #"{"error":"Tool execution was interrupted"}"#,
                            toolCallID: call.id,
                            toolName: call.name
                        ))
                    }
                }
                index = nextIdx
                continue
            }
            result.append(msg)
            index += 1
        }
        return result
    }
}
