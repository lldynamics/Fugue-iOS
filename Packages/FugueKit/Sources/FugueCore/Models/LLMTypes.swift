import CryptoKit
import Foundation

public enum PricingValidation {
    public static let currencies: [String] = ["USD", "CNY", "EUR", "GBP", "JPY", "HKD"]

    public static func validPrice(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0, value <= 1_000_000_000 else { return nil }
        return value
    }
}

public enum EndpointRedactor {
    public static func sanitizedAPIKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("bearer ") {
            return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    public static func redactedEndpointDisplay(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return String(localized: "未填写") }
        if let comp = URLComponents(string: trimmed),
           let scheme = comp.scheme, !scheme.isEmpty,
           let host = comp.host, !host.isEmpty {
            if let port = comp.port {
                return "\(scheme)://\(host):\(port)"
            }
            return "\(scheme)://\(host)"
        }
        return redactSecrets(in: String(trimmed.prefix(120)))
    }

    public static func redactSecrets(in text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = text
        out = out.replacing(#/(?i)(Bearer|Basic)\s+[A-Za-z0-9._+/=\-]{8,}/#) { match in
            "\(match.1) [REDACTED]"
        }
        out = out.replacing(#/(?:sk-[A-Za-z0-9_\-]{12,}|sk_[A-Za-z0-9_\-]{8,}|AIza[A-Za-z0-9_\-]{20,}|gsk_[A-Za-z0-9_\-]{16,}|xai-[A-Za-z0-9_\-]{16,}|tvly-[A-Za-z0-9_\-]{12,}|ghp_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{12,}|AKIA[0-9A-Z]{16})/#, with: "[REDACTED]")
        out = out.replacing(#/(?i)(x-(?:api|goog-api)-key\s*[:=]\s*)[^\s"',;]+/#) { match in
            "\(match.1)[REDACTED]"
        }
        out = out.replacing(#/(?i)([?&](?:api_)?key=)[^&\s"']+/#) { match in
            "\(match.1)[REDACTED]"
        }
        return out
    }
}

public enum MessageRole: String, Codable, Sendable {
    case system
    case user
    case assistant
    case tool
}

public enum LLMError: LocalizedError, Sendable {
    case invalidURL(String)
    case missingAPIKey(String)
    case httpError(Int, String)
    case apiError(String)
    case interruptedStream
    case emptyResponse
    case unavailableModel
    case unavailableTool

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            let safe = EndpointRedactor.redactedEndpointDisplay(raw)
            return String(localized: "无效的接口地址：\(safe)")
        case .missingAPIKey(let provider):
            return String(localized: "请先在「设置」页面为「\(provider)」配置 API Key（本地服务若免鉴权可忽略）")
        case .httpError(let code, let detail):
            return "HTTP \(code)：\(detail)"
        case .apiError(let msg):
            return msg
        case .interruptedStream:
            return String(localized: "连接提前结束，回复可能不完整，请重试。")
        case .emptyResponse:
            return String(localized: "服务端未返回有效内容")
        case .unavailableModel:
            return String(localized: "此服务商或模型已停用、删除或更改，请重新选择模型。")
        case .unavailableTool:
            return String(localized: "模型请求了本轮未启用的工具，已停止处理。")
        }
    }
}

public enum LLMUsage {
    // A billion tokens or milliseconds is far beyond any individual supported request.
    public static let maximum = 1_000_000_000

    public static func valid(_ value: Int?) -> Int? {
        guard let value, (0...maximum).contains(value) else { return nil }
        return value
    }

    public static func combined(_ values: Int?...) -> Int? {
        let validValues = values.compactMap(valid)
        guard !validValues.isEmpty else { return nil }
        return valid(validValues.reduce(0, saturatedSum))
    }

    public static func saturatedSum(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }
}

public struct LLMToolDefinition: Sendable, Codable, Equatable {
    public let name: String
    public let description: String
    public let parametersSchemaJSON: String

    public init(name: String, description: String, parametersSchemaJSON: String) {
        self.name = name
        self.description = description
        self.parametersSchemaJSON = parametersSchemaJSON
    }

    public var parametersObject: [String: Any] {
        guard let data = parametersSchemaJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["type": "object", "properties": [:]]
        }
        return obj
    }
}

public struct LLMThinkingBlock: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable, Equatable {
        case thinking
        case redactedThinking = "redacted_thinking"
    }

    public let kind: Kind
    public let thinking: String
    public let signature: String?
    public let redactedData: String?

    public init(thinking: String, signature: String?) {
        self.kind = .thinking
        self.thinking = thinking
        self.signature = signature
        self.redactedData = nil
    }

    public init(redactedData: String) {
        self.kind = .redactedThinking
        self.thinking = ""
        self.signature = nil
        self.redactedData = redactedData
    }
}

public struct LLMToolCall: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let argumentsJSON: String
    public let thoughtSignature: String?

    public init(id: String, name: String, argumentsJSON: String, thoughtSignature: String? = nil) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
        self.thoughtSignature = thoughtSignature
    }

    public var argumentsDictionary: [String: Any] {
        guard let data = argumentsJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }
}

public struct LLMPromptMessage: Sendable {
    public let role: MessageRole
    public let content: String
    public let reasoningContent: String
    public let thinkingBlocks: [LLMThinkingBlock]
    /// Original ordered Responses output for the current tool exchange. Never written to a ChatMessage.
    public let responsesToolOutput: [Data]
    public let attachments: [MessageAttachment]
    public let toolCalls: [LLMToolCall]
    public let toolCallID: String?
    public let toolName: String?

    public init(
        role: MessageRole,
        content: String,
        reasoningContent: String = "",
        thinkingBlocks: [LLMThinkingBlock] = [],
        responsesToolOutput: [Data] = [],
        attachments: [MessageAttachment] = [],
        toolCalls: [LLMToolCall] = [],
        toolCallID: String? = nil,
        toolName: String? = nil
    ) {
        self.role = role
        self.content = content
        self.reasoningContent = reasoningContent
        self.thinkingBlocks = thinkingBlocks
        self.responsesToolOutput = responsesToolOutput
        self.attachments = attachments
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.toolName = toolName
    }
}

public struct LLMChatRequest: Sendable {
    public let providerName: String
    public let protocolType: APIProtocolType
    public let baseURL: String
    public let apiKey: String
    public let apiKeys: [String]
    public let customHeaders: [CustomHeader]
    public let modelID: String
    /// Per-model capability flag (user-editable in provider settings). Drives whether
    /// thinking / reasoning parameters are sent at all.
    public let supportsReasoning: Bool
    public let systemPrompt: String
    public let messages: [LLMPromptMessage]
    public let temperature: Double?
    public let topP: Double
    public let maxOutputTokens: Int?
    public let enableThinking: Bool
    public let thinkingBudgetTokens: Int
    public let enablePromptCaching: Bool
    public let enableNativeSearch: Bool
    public let idleTimeoutSeconds: TimeInterval?
    public let tools: [LLMToolDefinition]
    public var outputSchema: String?
    public var wantsImage = false
    public var schemaObject: [String: Any]? {
        guard let outputSchema else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(outputSchema.utf8))) as? [String: Any]
    }
    public var chatGPTPlanToken: (@Sendable (_ rejectedToken: String?) async throws -> String)?
    public var validateBeforeSending: (@MainActor @Sendable () throws -> Void)?

    public init(
        providerName: String,
        protocolType: APIProtocolType,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader],
        modelID: String,
        supportsReasoning: Bool,
        systemPrompt: String,
        messages: [LLMPromptMessage],
        temperature: Double?,
        topP: Double,
        maxOutputTokens: Int?,
        enableThinking: Bool,
        thinkingBudgetTokens: Int,
        enablePromptCaching: Bool = false,
        enableNativeSearch: Bool = false,
        idleTimeoutSeconds: TimeInterval? = nil,
        tools: [LLMToolDefinition] = []
    ) {
        self.providerName = providerName
        self.protocolType = protocolType
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.apiKeys = apiKeys
        self.customHeaders = customHeaders
        self.modelID = modelID
        self.supportsReasoning = supportsReasoning
        self.systemPrompt = systemPrompt
        self.messages = messages
        self.temperature = temperature
        self.topP = topP
        self.maxOutputTokens = maxOutputTokens
        self.enableThinking = enableThinking
        self.thinkingBudgetTokens = thinkingBudgetTokens
        self.enablePromptCaching = enablePromptCaching
        self.enableNativeSearch = enableNativeSearch
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.tools = tools
    }
}

public struct LLMPingResult: Sendable {
    public let modelID: String
    public let ttftMs: Int
    public let totalMs: Int
    public var promptTokens: Int? = nil
    public var completionTokens: Int? = nil
    public var cachedTokens: Int? = nil
    public var cacheWriteTokens: Int? = nil
    public var providerCostUSD: Double? = nil

    public init(
        modelID: String,
        ttftMs: Int,
        totalMs: Int,
        promptTokens: Int? = nil,
        completionTokens: Int? = nil,
        cachedTokens: Int? = nil,
        cacheWriteTokens: Int? = nil,
        providerCostUSD: Double? = nil
    ) {
        self.modelID = modelID
        self.ttftMs = ttftMs
        self.totalMs = totalMs
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.providerCostUSD = providerCostUSD
    }
}

/// Abnormal reasons a generation stopped. A normal, complete answer emits nothing.
public enum LLMFinishReason: String, Codable, Sendable {
    /// Hit the max output token limit; the answer is likely incomplete.
    case length
    /// Blocked or truncated by the provider's safety / content policy.
    case contentFilter = "content_filter"

    public static func fromProviderValue(_ raw: String?) -> LLMFinishReason? {
        guard let value = raw?.lowercased(), !value.isEmpty else { return nil }
        switch value {
        case "length", "max_tokens", "model_context_window_exceeded":
            return .length
        case "content_filter", "refusal", "safety", "recitation", "prohibited_content",
             "blocklist", "spii", "image_safety":
            return .contentFilter
        default:
            return nil
        }
    }

    public var userNotice: String {
        switch self {
        case .length:
            return String(localized: "回复已达到最大输出长度，内容可能不完整。可在会话参数中调大「最大输出 Tokens」后重答。")
        case .contentFilter:
            return String(localized: "回复被模型服务商的安全策略拦截或截断。")
        }
    }
}

public enum LLMStreamEvent: Sendable {
    case retrying(httpStatus: Int)
    case nonStreamingResponse
    case reasoningDelta(String)
    case thinkingBlock(LLMThinkingBlock)
    case responsesToolOutput(items: [Data], orderedCallIDs: [String])
    case contentDelta(String)
    case attachmentDelta(MessageAttachment)
    case toolCall(LLMToolCall)
    case groundingSource(title: String, url: String)
    case usage(promptTokens: Int?, completionTokens: Int?)
    case cacheUsage(cachedTokens: Int?, cacheWriteTokens: Int?)
    case providerCost(Double)
    case finished(LLMFinishReason)
    case done
}
