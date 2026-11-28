import Foundation

public enum APIProtocolType: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAICompatible = "openai_compatible"
    case openAIResponses = "openai_responses"
    case anthropic = "anthropic"
    case gemini = "gemini"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAICompatible:
            return String(localized: "OpenAI 兼容协议")
        case .openAIResponses:
            return String(localized: "OpenAI Responses API")
        case .anthropic:
            return String(localized: "Anthropic Claude 原生")
        case .gemini:
            return String(localized: "Google Gemini 原生")
        }
    }

    public var shortBadge: String {
        switch self {
        case .openAICompatible:
            return "Chat Completions"
        case .openAIResponses:
            return "Responses API"
        case .anthropic:
            return "Claude"
        case .gemini:
            return "Gemini"
        }
    }

    public var subtitle: String {
        switch self {
        case .openAICompatible:
            return String(localized: "支持 OpenAI / DeepSeek / OpenRouter / 硅基流动 / Ollama / 各类中转站")
        case .openAIResponses:
            return String(localized: "使用 /v1/responses 新一代接口，支持推理摘要、原生联网检索与多轮工具调用")
        case .anthropic:
            return String(localized: "使用 /v1/messages 接口，原生支持 Extended Thinking 与 PDF 文档")
        case .gemini:
            return String(localized: "使用 streamGenerateContent 接口，原生支持多模态与思考链")
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .openAICompatible, .openAIResponses:
            return "https://api.openai.com/v1"
        case .anthropic:
            return "https://api.anthropic.com/v1"
        case .gemini:
            return "https://generativelanguage.googleapis.com/v1beta"
        }
    }

    public var symbolName: String {
        switch self {
        case .openAICompatible:
            return "point.3.connected.trianglepath.dotted"
        case .openAIResponses:
            return "bolt.horizontal.circle"
        case .anthropic:
            return "sparkles"
        case .gemini:
            return "wand.and.stars"
        }
    }
}

public struct CustomHeader: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID = UUID()
    public var key: String
    /// For secret headers this is empty in the database; the real value lives in the Keychain.
    public var value: String
    public var isEnabled: Bool = true
    public var isSecret: Bool = false

    public init(id: UUID = UUID(), key: String, value: String, isEnabled: Bool = true, isSecret: Bool = false) {
        self.id = id
        self.key = key
        self.value = value
        self.isEnabled = isEnabled
        self.isSecret = isSecret
    }

    // Tolerates data saved before `isSecret` existed.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        key = try c.decode(String.self, forKey: .key)
        value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        isSecret = try c.decodeIfPresent(Bool.self, forKey: .isSecret) ?? false
    }

    /// Header names that typically carry credentials.
    public static func looksSensitive(_ key: String) -> Bool {
        let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "x-auth" || lower.hasSuffix("-key") || ["authorization", "api-key", "apikey", "api_key", "token", "secret", "cookie", "password", "x-key"]
            .contains { lower.contains($0) }
    }
}

public struct PracticeAudioRates: Codable, Hashable, Sendable {
    public var input: Double?
    public var output: Double?
    public var cachedInput: Double?
    public var perMinute: Double?

    public init(input: Double? = nil, output: Double? = nil, cachedInput: Double? = nil, perMinute: Double? = nil) {
        self.input = input
        self.output = output
        self.cachedInput = cachedInput
        self.perMinute = perMinute
    }
}

public enum ModelPriceSource: String, Codable, Sendable {
    case openAIStandard, openAIShortContext, openRouter, variableRoute, manual
}

public enum ModelMediaFeature: String, CaseIterable, Sendable {
    case imageInput, imageOutput, audioInput, audioOutput, videoInput, videoOutput

    public var title: String {
        switch self {
        case .imageInput: return String(localized: "图像输入")
        case .imageOutput: return String(localized: "图像输出")
        case .audioInput: return String(localized: "语音输入")
        case .audioOutput: return String(localized: "语音输出")
        case .videoInput: return String(localized: "视频输入")
        case .videoOutput: return String(localized: "视频输出")
        }
    }
}

/// Missing entries mean the provider hasn't supplied a value for that direction.
public struct ModelMediaCapabilities: Codable, Hashable, Sendable {
    private var values: [String: Bool] = [:]

    public subscript(_ feature: ModelMediaFeature) -> Bool? {
        get { values[feature.rawValue] }
        set { values[feature.rawValue] = newValue }
    }

    public var hasInformation: Bool { !values.isEmpty }

    public init(inputs: [String]? = nil, outputs: [String]? = nil) {
        if let input = Self.normalized(inputs) {
            self[.imageInput] = input.contains("image")
            self[.audioInput] = input.contains("audio")
            self[.videoInput] = input.contains("video")
        }
        if let output = Self.normalized(outputs) {
            self[.imageOutput] = output.contains("image")
            self[.audioOutput] = output.contains("audio")
            self[.videoOutput] = output.contains("video")
        }
    }

    public static func normalized(_ values: [String]?) -> Set<String>? {
        guard let values else { return nil }
        let result = Set(values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        return result.isEmpty ? nil : result
    }

    /// Exact public IDs checked against developers.openai.com/api/docs/models/<id>.md.
    /// Unknown models and third-party deployments do not inherit a similarly named model's capabilities.
    public static func documentedOpenAI(_ id: String) -> Self? {
        switch id {
        case "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6-luna", "gpt-5.4", "gpt-5.4-mini",
             "gpt-5", "gpt-5-mini", "gpt-4.1", "gpt-4.1-mini", "gpt-4.1-nano", "gpt-4o", "gpt-4o-mini":
            return Self(inputs: ["text", "image"], outputs: ["text"])
        case "gpt-audio", "gpt-audio-mini", "gpt-4o-audio-preview", "gpt-4o-mini-audio-preview":
            return Self(inputs: ["text", "audio"], outputs: ["text", "audio"])
        case "gpt-image-1", "gpt-image-2":
            return Self(inputs: ["text", "image"], outputs: ["image"])
        case "gpt-4o-transcribe", "whisper-1":
            return Self(inputs: ["audio"], outputs: ["text"])
        case "tts-1", "gpt-4o-mini-tts":
            return Self(inputs: ["text"], outputs: ["audio"])
        default: return nil
        }
    }
}

public struct ModelSpec: Codable, Hashable, Identifiable, Sendable {
    public enum CatalogStatus: String, Codable, Sendable {
        case listed, unlisted, manual
    }

    public var id: String
    public var displayName: String
    public var isEnabled: Bool = true
    public var supportsVision: Bool = true
    public var supportsReasoning: Bool = false
    /// Optional for backwards-compatible decoding of existing model configurations.
    public var inputPricePerMillion: Double?
    public var outputPricePerMillion: Double?
    public var cacheReadPricePerMillion: Double?
    public var cacheWritePricePerMillion: Double?
    public var longContextInputPricePerMillion: Double?
    public var longContextOutputPricePerMillion: Double?
    public var longContextCachedInputPricePerMillion: Double?
    public var priceCurrency: String?
    public var audioRates: PracticeAudioRates?
    public var priceSource: ModelPriceSource?
    public var reportedMedia: ModelMediaCapabilities?
    public var isFavorite: Bool?
    // Older configurations have no provenance until their next catalog refresh.
    public var catalogStatus: CatalogStatus?
    /// Set on untouched discoveries so refresh can retire them without losing user edits.
    public var discoveryDigest: String?
    public var retiredStarterDefault: Bool?

    public var isSelectable: Bool { isEnabled && catalogStatus != .unlisted }

    public var isStarred: Bool {
        get { isFavorite == true }
        set { isFavorite = newValue ? true : nil }
    }

    public init(
        id: String,
        displayName: String? = nil,
        isEnabled: Bool = true,
        supportsVision: Bool? = nil,
        supportsReasoning: Bool? = nil
    ) {
        self.id = id
        self.displayName = displayName?.isEmpty == false ? displayName! : id
        self.isEnabled = isEnabled
        self.supportsVision = supportsVision ?? Self.inferVisionSupport(modelID: id)
        self.supportsReasoning = supportsReasoning ?? Self.inferReasoningSupport(modelID: id)
    }

    public func mediaCapabilities(baseURL: String) -> ModelMediaCapabilities {
        var capabilities = reportedMedia ?? ModelMediaCapabilities()
        if URLComponents(string: baseURL)?.host?.lowercased() == "api.openai.com",
           let documented = ModelMediaCapabilities.documentedOpenAI(id) {
            for feature in ModelMediaFeature.allCases where capabilities[feature] == nil {
                capabilities[feature] = documented[feature]
            }
        }
        return capabilities
    }

    /// Default for newly added models; users can toggle it per model. This flag decides
    /// whether thinking / reasoning parameters are sent to the API.
    public static func inferReasoningSupport(modelID: String) -> Bool {
        let lower = modelID.lowercased()
        let keywords = [
            "reasoner", "r1", "deepseek-flash", "deepseek-v4", "qwq", "o1", "o3", "o4", "gpt-5", "gpt-6", "thinking", "magistral", "qwen3",
            "claude-3-7", "claude-sonnet-4", "claude-opus-4", "claude-haiku-4", "claude-4",
            "claude-sonnet-5", "claude-opus-5", "claude-haiku-5", "claude-fable-5", "gemini-2.5", "gemini-3", "gemini-4"
        ]
        return keywords.contains { lower.contains($0) }
    }

    public static func inferVisionSupport(modelID: String) -> Bool {
        let lower = modelID.lowercased()
        if lower.contains("deepseek-chat") || lower.contains("deepseek-reasoner") {
            return false
        }
        let keywords = ["gpt-4", "gpt-5", "gpt-6", "o1", "o3", "o4", "claude", "gemini", "vl", "vision", "pixtral", "qvq", "omni", "deepseek-flash", "deepseek-v4.1-flash"]
        return keywords.contains { lower.contains($0) }
    }
}

public struct ResolvedModelTarget: Codable, Hashable, Identifiable, Sendable {
    public var providerID: UUID
    public var providerName: String
    public var protocolType: APIProtocolType
    public var modelID: String
    public var modelDisplayName: String
    public var accentHex: String
    public var supportsVision: Bool
    public var supportsReasoning: Bool

    public var id: String {
        "\(providerID.uuidString)::\(modelID)"
    }

    public init(
        providerID: UUID,
        providerName: String,
        protocolType: APIProtocolType,
        modelID: String,
        modelDisplayName: String,
        accentHex: String,
        supportsVision: Bool,
        supportsReasoning: Bool
    ) {
        self.providerID = providerID
        self.providerName = providerName
        self.protocolType = protocolType
        self.modelID = modelID
        self.modelDisplayName = modelDisplayName
        self.accentHex = accentHex
        self.supportsVision = supportsVision
        self.supportsReasoning = supportsReasoning
    }
}
