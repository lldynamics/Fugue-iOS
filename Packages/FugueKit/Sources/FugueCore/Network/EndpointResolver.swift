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

    private static func looksLikeProviderCredential(_ value: String) -> Bool {
        let normalized = value.lowercased()
        return ["sk-", "sk_", "gsk_", "xai-", "aiza", "ghp_", "github_pat_"].contains { normalized.hasPrefix($0) }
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
            if path.hasSuffix("/chat/completions") {
                break
            } else if forceRaw {
                path += "/chat/completions"
            } else {
                let versioned = ensureOpenAIVersionPrefix(path: path)
                path = "\(versioned)/chat/completions"
            }

        case .openAIResponses:
            if path.hasSuffix("/chat/completions") {
                path = stripTrailingSlash(String(path.dropLast("/chat/completions".count)))
            }
            if path.hasSuffix("/responses") {
                break
            } else if forceRaw {
                path += "/responses"
            } else {
                let versioned = ensureOpenAIVersionPrefix(path: path)
                path = "\(versioned)/responses"
            }

        case .anthropic:
            if path.hasSuffix("/messages") {
                break
            } else if forceRaw {
                path += "/messages"
            } else {
                let versioned = ensureAnthropicVersionPrefix(path: path)
                path = "\(versioned)/messages"
            }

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
                ensureQueryItem(name: "alt", value: "sse", in: &components)
            } else {
                let root = forceRaw ? path : ensureGeminiVersionPrefix(path: path)
                path = "\(root)/\(encodedModel):streamGenerateContent"
                ensureQueryItem(name: "alt", value: "sse", in: &components)
            }
        }

        return try finalizeURL(components: components, path: path, forceRaw: forceRaw, rawInput: baseURL)
    }

    public static func modelsEndpoint(
        baseURL: String,
        protocolType: APIProtocolType
    ) throws -> URL {
        var (components, path, forceRaw) = try parseBaseComponents(baseURL)

        if path.hasSuffix("/chat/completions") {
            path = stripTrailingSlash(String(path.dropLast("/chat/completions".count)))
        } else if path.hasSuffix("/responses") {
            path = stripTrailingSlash(String(path.dropLast("/responses".count)))
        } else if path.hasSuffix("/messages") {
            path = stripTrailingSlash(String(path.dropLast("/messages".count)))
        } else if protocolType == .gemini,
                  (path.contains(":streamGenerateContent") || path.contains(":generateContent")),
                  let modelsRange = path.range(of: "/models/") {
            path = stripTrailingSlash(String(path[..<modelsRange.lowerBound]))
        }

        switch protocolType {
        case .openAICompatible, .openAIResponses:
            if path.hasSuffix("/models") {
                break
            } else if forceRaw {
                path += "/models"
            } else {
                path = "\(ensureOpenAIVersionPrefix(path: path))/models"
            }

        case .anthropic:
            if path.hasSuffix("/models") {
                break
            } else if forceRaw {
                path += "/models"
            } else {
                path = "\(ensureAnthropicVersionPrefix(path: path))/models"
            }

        case .gemini:
            if path.hasSuffix("/models") {
                break
            } else {
                let root = forceRaw ? path : ensureGeminiVersionPrefix(path: path)
                path = "\(root)/models"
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
        var path = rawPath
        if path.hasSuffix("/chat/completions") {
            path = stripTrailingSlash(String(path.dropLast("/chat/completions".count)))
        } else if path.hasSuffix("/responses") {
            path = stripTrailingSlash(String(path.dropLast("/responses".count)))
        } else if path.hasSuffix("/models") {
            path = stripTrailingSlash(String(path.dropLast("/models".count)))
        } else if path.hasSuffix(siblingSuffix) {
            path = stripTrailingSlash(String(path.dropLast(siblingSuffix.count)))
        }
        if !path.hasSuffix(suffix) {
            path = forceRaw ? "\(path)\(suffix)" : "\(ensureOpenAIVersionPrefix(path: path))\(suffix)"
        }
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

    private static func ensureOpenAIVersionPrefix(path: String) -> String {
        let lower = path.lowercased()
        if lower.isEmpty || lower == "/" {
            return "/v1"
        }
        let segments = lower.split(separator: "/").map(String.init)
        let hasVersionSegment = segments.contains { seg in
            seg == "v1" || seg == "v2" || seg == "v3" || seg == "v4" || seg == "v1beta" || seg == "openai"
        }
        return hasVersionSegment ? path : "\(path)/v1"
    }

    private static func ensureAnthropicVersionPrefix(path: String) -> String {
        if path.isEmpty || path == "/" {
            return "/v1"
        }
        let segments = path.lowercased().split(separator: "/").map(String.init)
        return segments.contains("v1") ? path : "\(path)/v1"
    }

    private static func ensureGeminiVersionPrefix(path: String) -> String {
        if path.isEmpty || path == "/" {
            return "/v1beta"
        }
        let segments = path.lowercased().split(separator: "/").map(String.init)
        return (segments.contains("v1beta") || segments.contains("v1")) ? path : "\(path)/v1beta"
    }

    private static func isSafeGeminiModelIdentifier(_ modelID: String) -> Bool {
        if modelID.isEmpty { return true }
        let bare = modelID.hasPrefix("models/") ? String(modelID.dropFirst("models/".count)) : modelID
        guard !bare.isEmpty,
              !bare.contains(".."),
              !bare.contains("/"),
              !bare.contains("\\"),
              !bare.contains("?"),
              !bare.contains("#"),
              !bare.contains("%") else {
            return false
        }
        return true
    }

    private static func normalizeGeminiModelPath(_ modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("models/") {
            return trimmed
        }
        return "models/\(trimmed.isEmpty ? "gemini-2.5-flash" : trimmed)"
    }
}
