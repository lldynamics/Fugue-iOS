import Foundation
import FugueCore
import FugueLLM

/// Unsaved connection fields shared by guided setup and manual creation.
struct ProviderSetupDraft: Equatable, Identifiable {
    let id = UUID()
    var name: String
    var protocolType: APIProtocolType {
        didSet {
            if protocolType != oldValue {
                manualModelID = ""
                importedModels = []
            }
        }
    }
    var baseURL: String {
        didSet {
            guard baseURL != oldValue else { return }
            manualModelID = ""
            importedModels = []
            if !Self.sameOrigin(oldValue, baseURL) {
                apiKey = ""
                if ProviderTemplate.setupChoices.contains(where: { $0.setupName == name }),
                   let template = ProviderTemplate.setupChoices.first(where: { $0.id == serviceID }) {
                    name = template.setupName
                    accentHex = template.accentHex
                    iconSymbol = template.iconSymbol
                }
            }
        }
    }
    var apiKey: String
    var manualModelID = ""
    var accentHex: String
    var iconSymbol: String
    private var importedModels: [ModelSpec] = []

    init(template: ProviderTemplate = .openAIResponses, apiKey: String = "") {
        name = template.setupName
        protocolType = template.protocolType
        baseURL = template.baseURL
        self.apiKey = apiKey
        accentHex = template.accentHex
        iconSymbol = template.iconSymbol
    }

    var suggestedModels: [ModelSpec] {
        ProviderTemplate.matching(baseURL: baseURL, protocolType: protocolType)?.suggestedModels ?? importedModels
    }

    var serviceID: String {
        let host = Self.cleanedComponents(for: baseURL)?.host?.lowercased()
        if let host, let known = ProviderTemplate.setupChoices.first(where: { Self.cleanedComponents(for: $0.baseURL)?.host?.lowercased() == host }) {
            return known.id
        }
        return NetworkLocation.isLocalOrPrivate(baseURL: baseURL) ? "ollama" : "custom_openai"
    }

    mutating func select(_ template: ProviderTemplate) {
        let retainedKey = Self.sameOrigin(baseURL, template.baseURL) ? apiKey : ""
        self = Self(template: template, apiKey: retainedKey)
    }

    mutating func apply(_ candidate: ClipboardProviderCandidate) {
        // A bare, generic sk- key carries no information about its issuer.
        if candidate.isGenericOpenAIKey {
            apiKey = candidate.apiKey
            return
        }
        let previousProtocol = protocolType
        let sameOrigin = Self.sameOrigin(baseURL, candidate.baseURL)
        baseURL = candidate.baseURL
        name = candidate.providerName
        iconSymbol = candidate.iconSymbol
        accentHex = candidate.accentHex
        var newProtocol = candidate.explicitProtocol ?? candidate.protocolType
        if candidate.explicitProtocol == nil, serviceID == ProviderTemplate.openAIResponses.id {
            name = ProviderTemplate.openAIResponses.setupName
            let path = URL(string: baseURL)?.standardized.path
            if path?.hasSuffix("/chat/completions") == true {
                newProtocol = .openAICompatible
            } else if path?.hasSuffix("/responses") == true || !sameOrigin || previousProtocol != .openAICompatible {
                newProtocol = .openAIResponses
            }
        }
        protocolType = newProtocol
        importedModels = candidate.suggestedModels
        if let extractedModel = candidate.extractedModelID, !extractedModel.isEmpty {
            manualModelID = extractedModel
        }
        if !candidate.apiKey.isEmpty { apiKey = candidate.apiKey }
    }

    fileprivate static func cleanedComponents(for raw: String) -> URLComponents? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutHash = trimmed.hasSuffix("#") ? String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
        return URLComponents(string: withoutHash)
    }

    static func sameOrigin(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = cleanedComponents(for: lhs), let right = cleanedComponents(for: rhs),
              let host = left.host?.lowercased(), let scheme = left.scheme?.lowercased() else { return false }
        let defaultPort = scheme == "https" ? 443 : 80
        return host == right.host?.lowercased() && scheme == right.scheme?.lowercased()
            && (left.port ?? defaultPort) == (right.port ?? defaultPort)
    }
}

enum ProviderKeyIssuer {
    case preset(ProviderTemplate)
    case custom(String)

    var setupName: String {
        switch self {
        case .preset(let template): return template.setupName
        case .custom(let name): return name
        }
    }
}

extension ProviderTemplate {
    // Protocol variants of the same service belong in advanced settings.
    static let setupChoices = [openAIResponses]
        + catalog.filter { !["openai_responses", "openai", "custom_openai"].contains($0.id) }
        + catalog.filter { $0.id == "custom_openai" }

    var setupName: String {
        switch id {
        case "openai_responses", "openai": return String(localized: "OpenAI 官方")
        case "custom_openai": return String(localized: "自定义服务商")
        default: return name
        }
    }

    /// Identify distinct issuer prefixes when pasted against a mismatched official destination.
    /// Custom relay hosts return nil so proxy gateways that pass upstream keys keep working.
    static func mismatchedIssuer(apiKey: String, baseURL: String) -> ProviderKeyIssuer? {
        let key = LLMHTTPPolicy.sanitizedAPIKey(apiKey)
        let cleanedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty,
              let rawHost = ProviderSetupDraft.cleanedComponents(for: cleanedURL)?.host?.lowercased() else { return nil }
        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        let officialHosts: Set<String> = [
            "api.openai.com", "openrouter.ai", "api.deepseek.com", "api.siliconflow.cn", "api.siliconflow.com",
            "api.anthropic.com", "generativelanguage.googleapis.com", "api.groq.com",
            "api.x.ai", "dashscope.aliyuncs.com", "api.moonshot.cn", "api.moonshot.ai", "open.bigmodel.cn"
        ]
        let isOpenRouterDest = OpenAICompatibleAdapter.isOpenRouter(cleanedURL)
        let isKnownOfficial = officialHosts.contains(host) || isOpenRouterDest
        guard isKnownOfficial else { return nil }

        if key.hasPrefix("sk-or-"), !isOpenRouterDest {
            return .custom("OpenRouter")
        }
        if (key.hasPrefix("sk-proj-") || key.hasPrefix("sk-svcacct-")), host != "api.openai.com" {
            return .preset(openAIResponses)
        }
        if key.hasPrefix("sk-ant-"), host != "api.anthropic.com" {
            return catalog.first { $0.id == "anthropic" }.map(ProviderKeyIssuer.preset)
        }
        if key.hasPrefix("AIza"), host != "generativelanguage.googleapis.com" {
            return catalog.first { $0.id == "gemini" }.map(ProviderKeyIssuer.preset)
        }
        if key.hasPrefix("gsk_"), host != "api.groq.com" {
            return .custom("Groq")
        }
        if key.hasPrefix("xai-"), host != "api.x.ai" {
            return .preset(xai)
        }
        return nil
    }
}
