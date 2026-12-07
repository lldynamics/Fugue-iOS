import Foundation

public enum EndpointResolver {
    /// Provider authentication belongs in the credential store. Keep only known routing options in the URL.
    public static func isSafeProviderAddress(_ raw: String) -> Bool {
        let cleaned = sanitizeInput(raw)
        let address = cleaned.hasSuffix("#") ? String(cleaned.dropLast()) : cleaned
        guard let components = URLComponents(string: address),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              components.host?.isEmpty == false,
              components.user == nil, components.password == nil, components.fragment == nil else { return false }
        for item in components.queryItems ?? [] {
            guard let value = item.value else { return false }
            switch item.name {
            case "api-version":
                guard value.range(of: #"^\d{4}-\d{2}-\d{2}(-preview)?$"#, options: .regularExpression) != nil else { return false }
            case "alt":
                guard ["sse", "json"].contains(value) else { return false }
            case "pageSize":
                guard value.count <= 4, let size = Int(value), (1...1_000).contains(size) else { return false }
            case "workspace", "channel":
                guard value.utf8.count <= 64 else { return false }
                let segments = value.split(separator: "/", omittingEmptySubsequences: false)
                guard segments.allSatisfy({
                    $0.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,31}$"#, options: .regularExpression) != nil
                        && !looksLikeProviderCredential(String($0))
                }) else { return false }
            default:
                return false
            }
        }
        let path = components.path.removingPercentEncoding ?? components.path
        return !path.split(whereSeparator: { "/=;?".contains($0) }).contains { segment in
            looksLikeProviderCredential(String(segment))
        }
    }

    private static let credentialPrefixes = ["sk-", "sk_", "gsk_", "xai-", "aiza", "ghp_", "github_pat_"]
    private static let openAIVersionSegments: Set<String> = ["v1", "v2", "v3", "v4", "v1beta", "openai"]
    private static let anthropicVersionSegments: Set<String> = ["v1"]
    private static let geminiVersionSegments: Set<String> = ["v1beta", "v1"]
    private static let forbiddenGeminiChars: Set<Character> = ["/", "\\", "?", "#", "%"]

    private static func looksLikeProviderCredential(_ value: String) -> Bool {
        let normalized = value.lowercased()
        return credentialPrefixes.contains { normalized.hasPrefix($0) }
    }

    public static func requireSafeProviderAddress(_ raw: String) throws {
        guard isSafeProviderAddress(raw) else {
            throw LLMError.apiError(String(localized: "服务商地址无效或含有认证信息。请将密钥填写在 API Key 或机密请求头中。"))
        }
    }

    public static func chatEndpoint(
        baseURL: String,
        protocolType: APIProtocolType,
        modelID: String = ""
    ) throws -> URL {
        var (components, path, forceRaw) = try parseBaseComponents(baseURL)

        switch protocolType {
        case .openAICompatible:
            path = appendVersionedEndpoint(
                path: path, suffix: "/chat/completions", forceRaw: forceRaw,
                defaultPrefix: "/v1", recognized: openAIVersionSegments
            )

        case .openAIResponses:
            path = stripFirstMatchingSuffix(path, suffixes: ["/chat/completions"])
            path = appendVersionedEndpoint(
                path: path, suffix: "/responses", forceRaw: forceRaw,
                defaultPrefix: "/v1", recognized: openAIVersionSegments
            )

        case .anthropic:
            path = appendVersionedEndpoint(
                path: path, suffix: "/messages", forceRaw: forceRaw,
                defaultPrefix: "/v1", recognized: anthropicVersionSegments
            )

        case .gemini:
            let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedModel.contains(where: \.isWhitespace) || !isSafeGeminiModelIdentifier(trimmedModel) {
                throw LLMError.invalidURL(baseURL)
            }
            let encodedModel = normalizeGeminiModelPath(trimmedModel)
            if path.contains(":streamGenerateContent") {
                guard let segment = path.range(of: "/models/", options: .backwards),
                      path.hasSuffix(":streamGenerateContent") else { throw LLMError.invalidURL(baseURL) }
                path = String(path[..<segment.lowerBound]) + "/" + encodedModel + ":streamGenerateContent"
            } else {
                let root = forceRaw ? path : ensureVersionPrefix(path: path, defaultPrefix: "/v1beta", recognized: geminiVersionSegments)
                path = "\(root)/\(encodedModel):streamGenerateContent"
            }
            ensureQueryItem(name: "alt", value: "sse", in: &components)
        }

        return try finalizeURL(components: components, path: path, forceRaw: forceRaw, rawInput: baseURL)
    }

    public static func modelsEndpoint(
        baseURL: String,
        protocolType: APIProtocolType
    ) throws -> URL {
        var (components, path, forceRaw) = try parseBaseComponents(baseURL)

        let stripped = stripFirstMatchingSuffix(path, suffixes: ["/chat/completions", "/responses", "/messages"])
        if stripped != path {
            path = stripped
        } else if protocolType == .gemini,
                  (path.contains(":streamGenerateContent") || path.contains(":generateContent")),
                  let modelsRange = path.range(of: "/models/") {
            path = stripTrailingSlash(String(path[..<modelsRange.lowerBound]))
        }

        switch protocolType {
        case .openAICompatible, .openAIResponses:
            path = appendVersionedEndpoint(
                path: path, suffix: "/models", forceRaw: forceRaw,
                defaultPrefix: "/v1", recognized: openAIVersionSegments
            )
        case .anthropic:
            path = appendVersionedEndpoint(
                path: path, suffix: "/models", forceRaw: forceRaw,
                defaultPrefix: "/v1", recognized: anthropicVersionSegments
            )
        case .gemini:
            if !path.hasSuffix("/models") {
                path = appendVersionedEndpoint(
                    path: path, suffix: "/models", forceRaw: forceRaw,
                    defaultPrefix: "/v1beta", recognized: geminiVersionSegments
                )
                ensureQueryItem(name: "pageSize", value: "200", in: &components)
            }
        }

        return try finalizeURL(components: components, path: path, forceRaw: forceRaw, rawInput: baseURL)
    }

    public static func previewChatEndpoint(
        baseURL: String,
        protocolType: APIProtocolType,
        sampleModel: String = "model-id"
    ) -> String {
        (try? chatEndpoint(baseURL: baseURL, protocolType: protocolType, modelID: sampleModel).absoluteString)
            ?? String(localized: "URL 格式待完善")
    }

    public static func audioTranscriptionsEndpoint(baseURL: String) throws -> URL {
        try openAIAudioEndpoint(baseURL: baseURL, suffix: "/audio/transcriptions", siblingSuffix: "/audio/speech")
    }

    public static func audioSpeechEndpoint(baseURL: String) throws -> URL {
        try openAIAudioEndpoint(baseURL: baseURL, suffix: "/audio/speech", siblingSuffix: "/audio/transcriptions")
    }

    private static func openAIAudioEndpoint(baseURL: String, suffix: String, siblingSuffix: String) throws -> URL {
        let (components, rawPath, forceRaw) = try parseBaseComponents(baseURL)
        let path = appendVersionedEndpoint(
            path: stripFirstMatchingSuffix(rawPath, suffixes: ["/chat/completions", "/responses", "/models", siblingSuffix]),
            suffix: suffix, forceRaw: forceRaw, defaultPrefix: "/v1", recognized: openAIVersionSegments
        )
        return try finalizeURL(components: components, path: path, forceRaw: forceRaw, rawInput: baseURL)
    }

    // MARK: - Helpers

    private static func sanitizeInput(_ input: String) -> String {
        input.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripTrailingSlash(_ value: String) -> String {
        var copy = value
        while copy.hasSuffix("/") {
            copy.removeLast()
        }
        return copy
    }

    private static func parseBaseComponents(_ baseURL: String) throws -> (URLComponents, String, Bool) {
        try requireSafeProviderAddress(baseURL)
        let cleaned = sanitizeInput(baseURL)
        let forceRaw = cleaned.hasSuffix("#")
        let raw = forceRaw ? String(cleaned.dropLast()) : cleaned
        let trimmed = stripTrailingSlash(raw)

        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw LLMError.invalidURL(baseURL)
        }

        let normalizedPath = stripTrailingSlash(components.path)
        return (components, normalizedPath, forceRaw)
    }

    private static func finalizeURL(
        components: URLComponents,
        path: String,
        forceRaw: Bool,
        rawInput: String
    ) throws -> URL {
        var updated = components
        updated.path = path.hasPrefix("/") || path.isEmpty ? path : "/\(path)"
        if forceRaw {
            updated.fragment = nil
        }
        guard let url = updated.url, url.scheme != nil, url.host != nil else {
            throw LLMError.invalidURL(rawInput)
        }
        return url
    }

    private static func ensureQueryItem(name: String, value: String, in components: inout URLComponents) {
        let existingItems = components.queryItems ?? []
        if existingItems.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return
        }
        if let existingQuery = components.percentEncodedQuery, !existingQuery.isEmpty {
            components.percentEncodedQuery = "\(existingQuery)&\(name)=\(value)"
        } else {
            components.percentEncodedQuery = "\(name)=\(value)"
        }
    }

    private static func stripFirstMatchingSuffix(_ path: String, suffixes: [String]) -> String {
        guard let matched = suffixes.first(where: { path.hasSuffix($0) }) else { return path }
        return stripTrailingSlash(String(path.dropLast(matched.count)))
    }

    private static func ensureVersionPrefix(path: String, defaultPrefix: String, recognized: Set<String>) -> String {
        if path.isEmpty || path == "/" { return defaultPrefix }
        let segments = path.lowercased().split(separator: "/").map(String.init)
        return segments.contains(where: recognized.contains) ? path : "\(path)\(defaultPrefix)"
    }

    private static func appendVersionedEndpoint(
        path: String, suffix: String, forceRaw: Bool, defaultPrefix: String, recognized: Set<String>
    ) -> String {
        if path.hasSuffix(suffix) { return path }
        let base = forceRaw ? path : ensureVersionPrefix(path: path, defaultPrefix: defaultPrefix, recognized: recognized)
        return "\(base)\(suffix)"
    }

    private static func isSafeGeminiModelIdentifier(_ modelID: String) -> Bool {
        if modelID.isEmpty { return true }
        let bare = modelID.hasPrefix("models/") ? String(modelID.dropFirst("models/".count)) : modelID
        return !bare.isEmpty && !bare.contains("..") && !bare.contains(where: forbiddenGeminiChars.contains)
    }

    private static func normalizeGeminiModelPath(_ modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("models/") {
            return trimmed
        }
        return "models/\(trimmed.isEmpty ? "gemini-2.5-flash" : trimmed)"
    }
}
