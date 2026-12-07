import Foundation

struct ClipboardProviderCandidate: Equatable {
    let apiKey: String
    let baseURL: String
    let protocolType: APIProtocolType
    let providerName: String
    let templateID: String
    let accentHex: String
    let iconSymbol: String
    let confidenceNote: String
    let suggestedModels: [ModelSpec]
    let isGenericOpenAIKey: Bool
    var extractedModelID: String? = nil
    var explicitProtocol: APIProtocolType? = nil
}

enum ClipboardProviderParser {
    static let maxInputChars = 8192

    private static let nonChatFragments = [
        "whisper", "tts", "dall-e", "embedding", "moderation",
        "sora", "realtime", "transcribe", "gpt-image",
        "-image", "image-", "imagen", "flux", "kolors",
        "rerank", "bge-", "audio", "speech", "asr", "ocr",
        "video", "veo", "lyria", "davinci", "babbage",
        "codex", "aqa", "computer-use", "search-preview"
    ]

    private static let preferredModelPatterns = [
        "gpt-4o-mini", "gpt-4.1-mini", "gpt-4.1", "gpt-4o", "gpt-6",
        "deepseek-chat", "deepseek-flash", "deepseek-v4",
        "claude-sonnet", "claude-haiku",
        "gemini-2.5-flash", "gemini-3", "gemini-4",
        "llama-3.3-70b", "qwen", "openrouter/auto"
    ]

    static func parse(_ rawInput: String) -> ClipboardProviderCandidate? {
        let trimmed = String(rawInput.prefix(maxInputChars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let deepLinkCandidate = parseDeepLinkOrStructuredJSON(trimmed) {
            return deepLinkCandidate
        }

        let rawURLs = extractURLs(from: trimmed)
        let hasExplicitPublicHTTP = rawURLs.contains { NetworkLocation.isInsecureServiceURL($0) }
        let safeURLs = rawURLs.filter(isSafeServiceURL)
        if hasExplicitPublicHTTP && safeURLs.isEmpty {
            return nil
        }

        let detectedKey = detectKey(in: trimmed)
        let extractedURL: String? = {
            guard let detectedKey else { return safeURLs.first }
            return safeURLs.first(where: { isOfficialHost($0, for: detectedKey.origin) }) ?? safeURLs.first
        }()
        let extractedModel = detectModelID(in: trimmed, excludingKey: detectedKey?.value)
        let explicitProtocol = detectExplicitProtocol(in: trimmed)

        if detectedKey == nil && extractedURL == nil {
            return nil
        }

        var candidate: ClipboardProviderCandidate
        if let detectedKey, detectedKey.origin != .genericSK && detectedKey.origin != .labeled {
            candidate = buildKnownKeyCandidate(detectedKey, extractedURL: extractedURL)
        } else if let extractedURL {
            candidate = buildURLMatchedCandidate(url: extractedURL, apiKey: detectedKey?.value ?? "")
        } else {
            guard let genericKey = detectedKey?.value else { return nil }
            let openaiTemplate = template(id: "openai")
            candidate = ClipboardProviderCandidate(
                apiKey: genericKey,
                baseURL: openaiTemplate?.baseURL ?? "https://api.openai.com/v1",
                protocolType: .openAICompatible,
                providerName: String(localized: "OpenAI / 兼容服务"),
                templateID: "openai",
                accentHex: openaiTemplate?.accentHex ?? "#10A37F",
                iconSymbol: openaiTemplate?.iconSymbol ?? "circle.hexagongrid.fill",
                confidenceNote: String(localized: "识别到通用 sk- 密钥，请在下方确认实际服务商或中转站地址。"),
                suggestedModels: openaiTemplate?.suggestedModels ?? [],
                isGenericOpenAIKey: true
            )
        }
        candidate.extractedModelID = extractedModel
        if let explicitProtocol {
            candidate.explicitProtocol = explicitProtocol
        }
        return candidate
    }

    static func pickBestStarterModel(
        from models: [ModelSpec],
        protocolType: APIProtocolType
    ) -> ModelSpec? {
        let eligible = models.filter { spec in
            let lower = spec.id.lowercased()
            return !nonChatFragments.contains { lower.contains($0) }
        }
        let pool = eligible.isEmpty ? models : eligible
        for pattern in preferredModelPatterns {
            if let hit = pool.first(where: { $0.id.lowercased().contains(pattern) }) {
                return hit
            }
        }
        if protocolType == .anthropic,
           let claude = pool.first(where: { $0.id.lowercased().contains("claude") }) {
            return claude
        }
        if protocolType == .gemini,
           let gemini = pool.first(where: { $0.id.lowercased().contains("gemini") }) {
            return gemini
        }
        return pool.first
    }

    /// Selects up to `limit` diverse chat-capable models (always keeping `primaryID` first when present)
    /// so newly verified providers start with a practical model set instead of a single model.
    static func pickRecommendedStarterModels(
        from models: [ModelSpec],
        primaryID: String? = nil,
        protocolType: APIProtocolType,
        limit: Int = 4
    ) -> [ModelSpec] {
        guard limit > 0, !models.isEmpty else { return [] }
        let eligible = models.filter { spec in
            guard spec.catalogStatus != .unlisted else { return false }
            let lower = spec.id.lowercased()
            return !nonChatFragments.contains { lower.contains($0) }
        }
        let pool = eligible.isEmpty ? models.filter { $0.catalogStatus != .unlisted } : eligible
        var selected: [ModelSpec] = []
        var seen = Set<String>()

        func appendIfNew(_ spec: ModelSpec?) {
            guard let spec, selected.count < limit, seen.insert(spec.id).inserted else { return }
            selected.append(spec)
        }

        if let primaryID, !primaryID.isEmpty {
            appendIfNew(models.first { $0.id == primaryID } ?? ModelSpec(id: primaryID))
        }
        if selected.isEmpty {
            appendIfNew(pickBestStarterModel(from: pool, protocolType: protocolType))
        }
        for pattern in preferredModelPatterns where selected.count < limit {
            appendIfNew(pool.first { $0.id.lowercased().contains(pattern) })
        }
        if selected.count < limit {
            appendIfNew(pool.first { $0.supportsReasoning })
        }
        if selected.count < limit {
            appendIfNew(pool.first { $0.supportsVision })
        }
        for item in pool where selected.count < min(limit, 3) {
            appendIfNew(item)
        }
        return selected
    }

    /// Returns true when pasted text contains more than a bare single-line token (e.g. URL + key, JSON, or DeepLink snippet).
    static func looksLikeMultiFieldSnippet(_ rawInput: String) -> Bool {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.contains("http://") || lower.contains("https://")
            || lower.hasPrefix("iosbox://") || lower.hasPrefix("ccswitch://")
            || lower.hasPrefix("cherrystudio://") || lower.hasPrefix("oneapi://")
            || lower.hasPrefix("newapi://") {
            return true
        }
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
            return true
        }
        let nonEmptyLines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return nonEmptyLines.count >= 2
    }

    private static func parseDeepLinkOrStructuredJSON(_ trimmed: String) -> ClipboardProviderCandidate? {
        let lower = trimmed.lowercased()
        let supportedSchemes = ["iosbox://", "ccswitch://", "cherrystudio://", "oneapi://", "newapi://"]
        if supportedSchemes.contains(where: { lower.hasPrefix($0) }),
           let comp = URLComponents(string: trimmed) {
            let items = Dictionary(
                (comp.queryItems ?? []).compactMap { item -> (String, String)? in
                    guard let val = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty else { return nil }
                    return (item.name.lowercased(), val)
                },
                uniquingKeysWith: { first, _ in first }
            )
            // Check base64 payload in `data` or `config` query param first
            for payloadKey in ["data", "config", "payload"] {
                if let encoded = items[payloadKey],
                   let decoded = decodeBase64UTF8(encoded),
                   let nested = parseJSONConfigObject(decoded) {
                    return nested
                }
            }
            let urlVal = firstValue(in: items, keys: ["url", "baseurl", "base_url", "endpoint", "api_url", "host"])
            let keyVal = firstValue(in: items, keys: ["key", "apikey", "api_key", "token"]) ?? ""
            let nameVal = firstValue(in: items, keys: ["name", "title", "provider"])
            let modelVal = firstValue(in: items, keys: ["model", "model_id", "modelid"])
            let protoVal = firstValue(in: items, keys: ["protocol", "type"])
            if let candidate = buildStructuredCandidate(baseURL: urlVal, apiKey: keyVal, customName: nameVal, modelID: modelVal, protocolHint: protoVal) {
                return candidate
            }
        }

        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
            return parseJSONConfigObject(trimmed)
        }
        return nil
    }

    private static func decodeBase64UTF8(_ raw: String) -> String? {
        var normalized = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = normalized.count % 4
        if rem > 0 {
            normalized += String(repeating: "=", count: 4 - rem)
        }
        guard let data = Data(base64Encoded: normalized),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseJSONConfigObject(_ jsonText: String) -> ClipboardProviderCandidate? {
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var flat: [String: String] = [:]
        func collectStrings(from dict: [String: Any]) {
            for (k, v) in dict {
                if let s = v as? String {
                    let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { flat[k.lowercased()] = clean }
                } else if let nested = v as? [String: Any] {
                    collectStrings(from: nested)
                }
            }
        }
        collectStrings(from: obj)
        let urlVal = firstValue(in: flat, keys: ["baseurl", "base_url", "endpoint", "url", "apihost", "api_host"])
        let keyVal = firstValue(in: flat, keys: ["apikey", "api_key", "key", "token"]) ?? ""
        let nameVal = firstValue(in: flat, keys: ["name", "provider", "title"])
        let modelVal = firstValue(in: flat, keys: ["model", "defaultmodel", "default_model", "model_id"])
        let protoVal = firstValue(in: flat, keys: ["protocol", "type", "apitype"])
        return buildStructuredCandidate(baseURL: urlVal, apiKey: keyVal, customName: nameVal, modelID: modelVal, protocolHint: protoVal)
    }

    private static func buildStructuredCandidate(
        baseURL: String?,
        apiKey: String,
        customName: String?,
        modelID: String?,
        protocolHint: String?
    ) -> ClipboardProviderCandidate? {
        let cleanKey = LLMHTTPPolicy.sanitizedAPIKey(apiKey)
        let cleanURL = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanURL, !cleanURL.isEmpty, !isSafeServiceURL(cleanURL) {
            return nil
        }
        guard (cleanURL?.isEmpty == false) || !cleanKey.isEmpty else { return nil }

        var baseCandidate: ClipboardProviderCandidate
        if let detected = detectKey(in: cleanKey), detected.origin != .genericSK && detected.origin != .labeled {
            baseCandidate = buildKnownKeyCandidate(detected, extractedURL: cleanURL)
        } else if let cleanURL, !cleanURL.isEmpty {
            baseCandidate = buildURLMatchedCandidate(url: cleanURL, apiKey: cleanKey)
        } else {
            return nil
        }

        let explicitProto = parseProtocolHint(protocolHint, allowCompatibleAlias: false)
        let finalName = (customName?.isEmpty == false) ? customName! : baseCandidate.providerName
        return ClipboardProviderCandidate(
            apiKey: baseCandidate.apiKey,
            baseURL: baseCandidate.baseURL,
            protocolType: explicitProto ?? baseCandidate.protocolType,
            providerName: finalName,
            templateID: baseCandidate.templateID,
            accentHex: baseCandidate.accentHex,
            iconSymbol: baseCandidate.iconSymbol,
            confidenceNote: String(localized: "已识别一键配置信息（\(finalName)）。"),
            suggestedModels: baseCandidate.suggestedModels,
            isGenericOpenAIKey: false,
            extractedModelID: modelID,
            explicitProtocol: explicitProto
        )
    }

    private enum KeyOrigin {
        case anthropic
        case gemini
        case openRouter
        case groq
        case xai
        case openAIPrefixed
        case genericSK
        case labeled
    }

    private struct DetectedKey {
        let value: String
        let origin: KeyOrigin
    }

    private static let urlRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s"'<>)\],;]+"#,
        options: [.caseInsensitive]
    )
    private static let modelIDRegex = try! NSRegularExpression(
        pattern: #"(?:^|\n)\s*[-*•]?\s*(?:model(?:\s*id|_id)?|模型(?:\s*ID)?)\s*[:=：]\s*["'`]?([A-Za-z0-9][A-Za-z0-9._:/\-]{1,119})["'`]?"#,
        options: [.caseInsensitive]
    )
    private static let protocolRegex = try! NSRegularExpression(
        pattern: #"(?:^|\n)\s*[-*•]?\s*(?:protocol|api[_\-\s]?protocol|协议)\s*[:=：]\s*["'`]?([A-Za-z0-9_\-\s/]+?)["'`]?\s*(?:\n|$)"#,
        options: [.caseInsensitive]
    )
    private static let keyRules: [(regex: NSRegularExpression, captureGroup: Int, origin: KeyOrigin)] = [
        (try! NSRegularExpression(pattern: #"\bsk-ant-[A-Za-z0-9_\-]{12,}"#), 0, .anthropic),
        (try! NSRegularExpression(pattern: #"\bAIza[0-9A-Za-z_\-]{20,}"#), 0, .gemini),
        (try! NSRegularExpression(pattern: #"\bsk-or-v1-[A-Za-z0-9]{16,}"#), 0, .openRouter),
        (try! NSRegularExpression(pattern: #"\bgsk_[A-Za-z0-9]{16,}"#), 0, .groq),
        (try! NSRegularExpression(pattern: #"\bxai-[A-Za-z0-9_\-]{16,}"#), 0, .xai),
        (try! NSRegularExpression(pattern: #"\bsk-(?:proj|svcacct|live|test)-[A-Za-z0-9_\-]{16,}"#), 0, .openAIPrefixed),
        (try! NSRegularExpression(pattern: #"\bsk-[A-Za-z0-9_\-]{16,}"#), 0, .genericSK),
        (try! NSRegularExpression(pattern: #"(?:api[_\-\s]?key|access[_\-\s]?token|token)\s*[:=]\s*["']?([A-Za-z0-9._\-]{16,})["']?"#, options: [.caseInsensitive]), 1, .labeled),
        (try! NSRegularExpression(pattern: #"Bearer\s+([A-Za-z0-9._\-]{16,})"#, options: [.caseInsensitive]), 1, .labeled)
    ]

    private static func strippingTrailingHash(_ rawURL: String) -> String {
        rawURL.hasSuffix("#") ? String(rawURL.dropLast()) : rawURL
    }

    private static func isSafeServiceURL(_ url: String) -> Bool {
        let scheme = URL(string: strippingTrailingHash(url))?.scheme?.lowercased()
        return (scheme == "https" || scheme == "http")
            && !NetworkLocation.isInsecureServiceURL(url)
            && !url.localizedCaseInsensitiveContains("api.example.com")
    }

    private static func firstValue(in map: [String: String], keys: [String]) -> String? {
        for key in keys {
            if let value = map[key] { return value }
        }
        return nil
    }

    private static func template(id: String) -> ProviderTemplate? {
        ProviderTemplate.catalog.first { $0.id == id }
    }

    private static func parseProtocolHint(_ raw: String?, allowCompatibleAlias: Bool) -> APIProtocolType? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !trimmed.isEmpty else {
            return nil
        }
        if let direct = APIProtocolType(rawValue: trimmed) { return direct }
        if trimmed.contains("response") { return .openAIResponses }
        if trimmed.contains("anthropic") || trimmed.contains("claude") { return .anthropic }
        if trimmed.contains("gemini") { return .gemini }
        if trimmed.contains("openai") || trimmed.contains("chat") || (allowCompatibleAlias && trimmed.contains("compatible")) {
            return .openAICompatible
        }
        return nil
    }

    private static func extractURLs(from text: String) -> [String] {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var seen = Set<String>()
        var result: [String] = []
        for match in urlRegex.matches(in: text, range: nsRange) {
            guard let range = Range(match.range, in: text) else { continue }
            let cleaned = String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
            if seen.insert(cleaned).inserted {
                result.append(cleaned)
            }
        }
        return result
    }

    private static func firstMatch(_ regex: NSRegularExpression, in text: String, captureGroup: Int = 0) -> String? {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: nsRange),
              captureGroup < match.numberOfRanges,
              let range = Range(match.range(at: captureGroup), in: text) else {
            return nil
        }
        let value = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func detectKey(in text: String) -> DetectedKey? {
        for rule in keyRules {
            if let value = firstMatch(rule.regex, in: text, captureGroup: rule.captureGroup) {
                return DetectedKey(value: value, origin: rule.origin)
            }
        }
        return nil
    }

    private static func detectModelID(in text: String, excludingKey: String?) -> String? {
        guard let value = firstMatch(modelIDRegex, in: text, captureGroup: 1) else {
            return nil
        }
        if value.lowercased().hasPrefix("http://") || value.lowercased().hasPrefix("https://") || value == excludingKey {
            return nil
        }
        return value
    }

    private static func detectExplicitProtocol(in text: String) -> APIProtocolType? {
        parseProtocolHint(firstMatch(protocolRegex, in: text, captureGroup: 1), allowCompatibleAlias: true)
    }

    private static func normalizedHost(of rawURL: String) -> String? {
        let withoutHash = strippingTrailingHash(rawURL.trimmingCharacters(in: .whitespacesAndNewlines))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard var host = URLComponents(string: withoutHash)?.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        while host.hasSuffix(".") { host.removeLast() }
        return host.isEmpty ? nil : host
    }

    private static func hostMatches(_ host: String?, domain: String) -> Bool {
        guard let host else { return false }
        let d = domain.lowercased()
        return host == d || host.hasSuffix("." + d)
    }

    private static func isOfficialHost(_ url: String, for origin: KeyOrigin) -> Bool {
        let host = normalizedHost(of: url)
        switch origin {
        case .anthropic:
            return hostMatches(host, domain: "anthropic.com")
        case .gemini:
            return host == "generativelanguage.googleapis.com"
        case .openRouter:
            return hostMatches(host, domain: "openrouter.ai")
        case .groq:
            return host == "api.groq.com" || hostMatches(host, domain: "groq.com")
        case .xai:
            return host == "api.x.ai" || hostMatches(host, domain: "x.ai")
        case .openAIPrefixed:
            return hostMatches(host, domain: "openai.com")
        case .genericSK, .labeled:
            return false
        }
    }

    private static func makeKnownKeyCandidate(
        _ key: DetectedKey,
        extractedURL: String?,
        template tpl: ProviderTemplate?,
        fallbackBaseURL: String,
        officialProtocol: APIProtocolType = .openAICompatible,
        relayProtocol: APIProtocolType = .openAICompatible,
        officialName: String? = nil,
        relayFallbackName: String,
        fallbackTemplateID: String,
        fallbackAccentHex: String = "#10A37F",
        fallbackIconSymbol: String = "circle.hexagongrid.fill",
        confidenceNote: String
    ) -> ClipboardProviderCandidate {
        let useURL = extractedURL ?? tpl?.baseURL ?? fallbackBaseURL
        let isRelay = extractedURL != nil && !isOfficialHost(useURL, for: key.origin)
        return ClipboardProviderCandidate(
            apiKey: key.value,
            baseURL: useURL,
            protocolType: isRelay ? relayProtocol : officialProtocol,
            providerName: isRelay ? hostDisplayName(for: useURL, fallback: relayFallbackName) : (officialName ?? tpl?.name ?? relayFallbackName),
            templateID: isRelay ? "custom_openai" : (tpl?.id ?? fallbackTemplateID),
            accentHex: tpl?.accentHex ?? fallbackAccentHex,
            iconSymbol: tpl?.iconSymbol ?? fallbackIconSymbol,
            confidenceNote: confidenceNote,
            suggestedModels: tpl?.suggestedModels ?? [],
            isGenericOpenAIKey: false
        )
    }

    private static func buildKnownKeyCandidate(
        _ key: DetectedKey,
        extractedURL: String?
    ) -> ClipboardProviderCandidate {
        switch key.origin {
        case .anthropic:
            return makeKnownKeyCandidate(
                key, extractedURL: extractedURL, template: template(id: "anthropic"),
                fallbackBaseURL: "https://api.anthropic.com/v1",
                officialProtocol: .anthropic, relayProtocol: .openAICompatible,
                officialName: template(id: "anthropic")?.name ?? "Anthropic Claude",
                relayFallbackName: "Claude Relay", fallbackTemplateID: "anthropic",
                fallbackAccentHex: "#D97757", fallbackIconSymbol: "sparkles",
                confidenceNote: String(localized: "已识别 Anthropic Key (sk-ant-...)")
            )
        case .gemini:
            return makeKnownKeyCandidate(
                key, extractedURL: extractedURL, template: template(id: "gemini"),
                fallbackBaseURL: "https://generativelanguage.googleapis.com/v1beta",
                officialProtocol: .gemini, relayProtocol: .gemini,
                officialName: template(id: "gemini")?.name ?? "Google Gemini",
                relayFallbackName: "Gemini Relay", fallbackTemplateID: "gemini",
                fallbackAccentHex: "#2563EB", fallbackIconSymbol: "wand.and.stars",
                confidenceNote: String(localized: "已识别 Google Gemini Key (AIza...)")
            )
        case .openRouter:
            return makeKnownKeyCandidate(
                key, extractedURL: extractedURL, template: template(id: "openrouter"),
                fallbackBaseURL: "https://openrouter.ai/api/v1",
                officialName: "OpenRouter", relayFallbackName: "OpenRouter Relay",
                fallbackTemplateID: "openrouter", fallbackAccentHex: "#6366F1", fallbackIconSymbol: "arrow.triangle.branch",
                confidenceNote: String(localized: "已识别 OpenRouter Key (sk-or-v1-...)")
            )
        case .groq:
            let tpl = ProviderTemplate.groq
            return makeKnownKeyCandidate(
                key, extractedURL: extractedURL, template: tpl,
                fallbackBaseURL: tpl.baseURL, relayFallbackName: "Groq Relay", fallbackTemplateID: tpl.id,
                confidenceNote: String(localized: "已识别 Groq Key (gsk_...)，同时支持极速对话与 Whisper 转写。")
            )
        case .xai:
            let tpl = ProviderTemplate.xai
            return makeKnownKeyCandidate(
                key, extractedURL: extractedURL, template: tpl,
                fallbackBaseURL: tpl.baseURL, relayFallbackName: "xAI Relay", fallbackTemplateID: tpl.id,
                confidenceNote: String(localized: "已识别 xAI Key (xai-...)。")
            )
        case .openAIPrefixed:
            return makeKnownKeyCandidate(
                key, extractedURL: extractedURL, template: template(id: "openai"),
                fallbackBaseURL: "https://api.openai.com/v1",
                officialName: "OpenAI", relayFallbackName: String(localized: "OpenAI 中转"),
                fallbackTemplateID: "openai",
                confidenceNote: String(localized: "已识别 OpenAI Key。")
            )
        case .genericSK, .labeled:
            return buildURLMatchedCandidate(
                url: extractedURL ?? "https://api.openai.com/v1",
                apiKey: key.value
            )
        }
    }

    private static func buildURLMatchedCandidate(url: String, apiKey: String) -> ClipboardProviderCandidate {
        let host = normalizedHost(of: url)
        let hostRules: [(domains: [String], exactHost: String?, resolve: () -> ProviderTemplate?)] = [
            (["deepseek.com"], nil, { template(id: "deepseek") }),
            (["siliconflow.cn", "siliconflow.com"], nil, { template(id: "siliconflow") }),
            (["dashscope.aliyuncs.com"], nil, { ProviderTemplate.dashScope }),
            (["groq.com"], "api.groq.com", { ProviderTemplate.groq }),
            (["x.ai"], "api.x.ai", { ProviderTemplate.xai }),
            (["moonshot.cn", "moonshot.ai"], nil, { ProviderTemplate.moonshot }),
            (["bigmodel.cn"], nil, { ProviderTemplate.zhipu }),
            (["openrouter.ai"], nil, { template(id: "openrouter") }),
            (["anthropic.com"], nil, { template(id: "anthropic") }),
            ([], "generativelanguage.googleapis.com", { template(id: "gemini") }),
            (["openai.com"], nil, { template(id: "openai") })
        ]
        var matched: ProviderTemplate? = hostRules.first { rule in
            (rule.exactHost != nil && host == rule.exactHost)
                || rule.domains.contains { hostMatches(host, domain: $0) }
        }?.resolve()
        if matched == nil, NetworkLocation.isLocalOrPrivate(baseURL: url) {
            matched = template(id: "ollama")
        }

        if let matched {
            return ClipboardProviderCandidate(
                apiKey: apiKey,
                baseURL: url,
                protocolType: matched.protocolType,
                providerName: matched.name,
                templateID: matched.id,
                accentHex: matched.accentHex,
                iconSymbol: matched.iconSymbol,
                confidenceNote: String(localized: "已从地址自动匹配服务商「\(matched.name)」。"),
                suggestedModels: matched.suggestedModels,
                isGenericOpenAIKey: false
            )
        }

        let pathLower = (URLComponents(string: strippingTrailingHash(url))?.path ?? "").lowercased()
        let proto: APIProtocolType = {
            if pathLower.hasSuffix("/v1/messages") || pathLower.hasSuffix("/messages") { return .anthropic }
            if host == "generativelanguage.googleapis.com" { return .gemini }
            return .openAICompatible
        }()
        return ClipboardProviderCandidate(
            apiKey: apiKey,
            baseURL: url,
            protocolType: proto,
            providerName: hostDisplayName(for: url, fallback: String(localized: "自定义服务商")),
            templateID: "custom_openai",
            accentHex: "#3F6EF6",
            iconSymbol: "slider.horizontal.below.square.and.square.filled",
            confidenceNote: NetworkLocation.isLocalOrPrivate(baseURL: url)
                ? String(localized: "已识别局域网本地服务地址（可免 Key）。")
                : String(localized: "已提取自定义 Base URL 与凭证，可直接测通。"),
            suggestedModels: [],
            isGenericOpenAIKey: false
        )
    }

    private static func hostDisplayName(for rawURL: String, fallback: String) -> String {
        let withoutHash = strippingTrailingHash(rawURL.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let host = URLComponents(string: withoutHash)?.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return fallback
        }
        return host.hasPrefix("api.") ? String(host.dropFirst(4)) : host
    }
}
