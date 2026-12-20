import Foundation
import FugueCore
import FugueLLM

enum WebSearchEngine: String, CaseIterable, Identifiable, Codable, Sendable {
    case tavily
    case exa
    case brave
    case searxng

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .tavily: return "Tavily"
        case .exa: return "Exa"
        case .brave: return "Brave Search"
        case .searxng: return "SearXNG"
        }
    }

    var keychainAccount: String {
        switch self {
        case .tavily: return TavilySearchClient.keychainAccount
        case .exa: return "search/exa"
        case .brave: return "search/brave"
        case .searxng: return "search/searxng"
        }
    }

    var requiresAPIKey: Bool {
        self != .searxng
    }

    var consoleURL: URL? {
        switch self {
        case .tavily: return URL(string: "https://app.tavily.com")
        case .exa: return URL(string: "https://dashboard.exa.ai/api-keys")
        case .brave: return URL(string: "https://api.search.brave.com/app/keys")
        case .searxng: return URL(string: "https://docs.searxng.org/dev/search_api.html")
        }
    }

    var ledgerProviderID: UUID {
        switch self {
        case .tavily: return TavilySearchClient.providerID
        case .exa: return UUID(uuidString: "9B7E43A0-37A1-4E53-9A41-19A561F3E201")!
        case .brave: return UUID(uuidString: "9B7E43A0-37A1-4E53-9A41-19A561F3E202")!
        case .searxng: return UUID(uuidString: "9B7E43A0-37A1-4E53-9A41-19A561F3E203")!
        }
    }

    var ledgerTarget: ResolvedModelTarget {
        switch self {
        case .tavily:
            return TavilySearchClient.ledgerTarget
        case .exa:
            return ResolvedModelTarget(
                providerID: ledgerProviderID, providerName: "Exa", protocolType: .openAICompatible,
                modelID: "web-search", modelDisplayName: "Exa Search", accentHex: "#2563EB",
                supportsVision: false, supportsReasoning: false
            )
        case .brave:
            return ResolvedModelTarget(
                providerID: ledgerProviderID, providerName: "Brave Search", protocolType: .openAICompatible,
                modelID: "web-search", modelDisplayName: "Brave Search", accentHex: "#EA580C",
                supportsVision: false, supportsReasoning: false
            )
        case .searxng:
            return ResolvedModelTarget(
                providerID: ledgerProviderID, providerName: "SearXNG", protocolType: .openAICompatible,
                modelID: "web-search", modelDisplayName: "SearXNG", accentHex: "#0F766E",
                supportsVision: false, supportsReasoning: false
            )
        }
    }
}

struct WebSearchDestination: Equatable, Sendable {
    let engine: WebSearchEngine
    let endpoint: URL

    var displayName: String { "\(engine.displayName) · \(endpoint.absoluteString)" }
}

enum WebSearchClient {
    @TaskLocal static var approvedDestination: WebSearchDestination?
    static let activeEngineDefaultsKey = "iosbox.pref.activeWebSearchEngine"
    static let searxngBaseURLDefaultsKey = "iosbox.pref.searxngBaseURL"
    static let maximumBytes = TavilySearchClient.maximumBytes
    static let maximumQueryCharacters = TavilySearchClient.maximumQueryCharacters

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    static func activeEngine(defaults: UserDefaults = .standard) -> WebSearchEngine {
        guard let raw = defaults.string(forKey: activeEngineDefaultsKey),
              let parsed = WebSearchEngine(rawValue: raw) else {
            return .tavily
        }
        return parsed
    }

    static func searxngBaseURL(defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: searxngBaseURLDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func destination(defaults: UserDefaults = .standard) -> WebSearchDestination? {
        let engine = activeEngine(defaults: defaults)
        let endpoint: URL?
        switch engine {
        case .tavily: endpoint = URL(string: "https://api.tavily.com/search")
        case .exa: endpoint = URL(string: "https://api.exa.ai/search")
        case .brave: endpoint = URL(string: "https://api.search.brave.com/res/v1/web/search")
        case .searxng: endpoint = try? validatedSearXNGEndpoint(searxngBaseURL(defaults: defaults))
        }
        return endpoint.map { WebSearchDestination(engine: engine, endpoint: $0) }
    }

    static func manualDestination(query: String?, defaults: UserDefaults = .standard) -> WebSearchDestination? {
        if let query, TavilySearchClient.explicitPageURL(query.trimmingCharacters(in: .whitespacesAndNewlines)) != nil {
            return .init(engine: .tavily, endpoint: TavilySearchClient.extractEndpoint)
        }
        return destination(defaults: defaults)
    }

    static var ledgerTarget: ResolvedModelTarget {
        activeEngine().ledgerTarget
    }

    static func isConfigured(
        engine: WebSearchEngine? = nil,
        defaults: UserDefaults = .standard,
        keychain: KeychainService = .shared
    ) -> Bool {
        let selected = engine ?? activeEngine(defaults: defaults)
        switch selected {
        case .tavily, .exa, .brave:
            return !keychain.loadSecret(account: selected.keychainAccount).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .searxng:
            return (try? validatedSearXNGEndpoint(searxngBaseURL(defaults: defaults))) != nil
        }
    }

    static var isConfigured: Bool {
        isConfigured()
    }

    static func exportExtraSearchSecrets(keychain: KeychainService = .shared) -> [String: String] {
        var out: [String: String] = [:]
        for engine in WebSearchEngine.allCases where engine != .tavily {
            let value = keychain.loadSecret(account: engine.keychainAccount).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                out[engine.rawValue] = value
            }
        }
        return out
    }

    static func sameSearXNGDestination(_ first: String?, _ second: String?) -> Bool {
        guard let first, let second,
              let a = try? validatedSearXNGEndpoint(first), let b = try? validatedSearXNGEndpoint(second) else { return false }
        return a == b
    }

    static func restorableExtraSearchSecrets(_ secrets: [String: String]?, sourceSearXNG: String?, localSearXNG: String) -> [String: String] {
        var allowed = secrets ?? [:]
        if !sameSearXNGDestination(sourceSearXNG, localSearXNG) {
            allowed.removeValue(forKey: WebSearchEngine.searxng.rawValue)
        }
        return allowed
    }

    @discardableResult
    static func restoreExtraSearchSecrets(_ secrets: [String: String]?, sourceSearXNG: String? = nil,
                                          keychain: KeychainService = .shared, defaults: UserDefaults = .standard) -> (confirmed: Int, failed: Int) {
        restoreExtraSearchSecrets(secrets, sourceSearXNG: sourceSearXNG, defaults: defaults,
                                  restoreSecret: keychain.restoreSecretIfMissing)
    }

    static func restoreExtraSearchSecrets(_ secrets: [String: String]?, sourceSearXNG: String?,
                                          defaults: UserDefaults = .standard,
                                          restoreSecret: (String, String) -> Bool) -> (confirmed: Int, failed: Int) {
        let secrets = restorableExtraSearchSecrets(secrets, sourceSearXNG: sourceSearXNG,
                                                   localSearXNG: searxngBaseURL(defaults: defaults))
        var confirmed = 0, failed = 0
        for engine in WebSearchEngine.allCases where engine != .tavily {
            guard let raw = secrets[engine.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            if restoreSecret(raw, engine.keychainAccount) { confirmed += 1 } else { failed += 1 }
        }
        return (confirmed, failed)
    }

    /// HTTPS is required except for a server on this device's loopback interface.
    static func validatedSearXNGEndpoint(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.fragment == nil || components.fragment == "" else {
            throw SearchError.missingKey
        }
        if scheme == "https" {
            // Public or private HTTPS allowed.
        } else if scheme == "http" && !NetworkLocation.isInsecureServiceURL(trimmed) {
            // Loopback only.
        } else {
            throw SearchError.invalidResponse
        }
        let cleanPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleanPath.isEmpty {
            components.path = "/search"
        } else if !cleanPath.hasSuffix("search") {
            components.path = "/" + cleanPath + "/search"
        } else {
            components.path = "/" + cleanPath
        }
        components.queryItems = nil
        guard let url = components.url else { throw SearchError.invalidResponse }
        return url
    }

    static func search(
        query: String,
        engine: WebSearchEngine? = nil,
        apiKeyOverride: String? = nil,
        baseURLOverride: String? = nil,
        defaults: UserDefaults = .standard,
        keychain: KeychainService = .shared,
        session: URLSession? = nil
    ) async throws -> SearchEvidence {
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty, cleanQuery.count <= maximumQueryCharacters else {
            throw SearchError.invalidQuery
        }
        let selected = engine ?? approvedDestination?.engine ?? activeEngine(defaults: defaults)
        let key = LLMHTTPPolicy.sanitizedAPIKey(apiKeyOverride ?? keychain.loadSecret(account: selected.keychainAccount))

        switch selected {
        case .tavily:
            return try await TavilySearchClient.search(query: cleanQuery, apiKey: key, session: session)
        case .exa:
            return try await searchExa(query: cleanQuery, apiKey: key, session: session)
        case .brave:
            return try await searchBrave(query: cleanQuery, apiKey: key, session: session)
        case .searxng:
            let rawBase = baseURLOverride ?? approvedDestination?.endpoint.absoluteString ?? searxngBaseURL(defaults: defaults)
            return try await searchSearXNG(query: cleanQuery, baseURL: rawBase, token: key, session: session)
        }
    }

    // MARK: - Exa Search

    private static func searchExa(query: String, apiKey: String, session: URLSession?) async throws -> SearchEvidence {
        guard !apiKey.isEmpty else { throw SearchError.missingKey }
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: "https://api.exa.ai/search")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": query,
            "numResults": 5,
            "contents": [
                "text": ["maxCharacters": 1800]
            ]
        ])
        let data = try await executeBounded(request, session: session)
        return try decodeExa(data, query: query)
    }

    static func decodeExa(_ data: Data, query: String, now: Date = Date()) throws -> SearchEvidence {
        struct Response: Decodable {
            struct Item: Decodable {
                var title: String?
                var url: String
                var text: String?
                var highlights: [String]?
            }
            var results: [Item]
        }
        guard data.count <= maximumBytes else { throw SearchError.tooLarge }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw SearchError.invalidResponse
        }
        let items = decoded.results.map { item -> (title: String?, url: String, snippet: String) in
            let text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallback = (item.highlights ?? []).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return (item.title, item.url, text.isEmpty ? fallback : text)
        }
        return try buildEvidence(from: items, query: query, now: now)
    }

    // MARK: - Brave Search

    private static func searchBrave(query: String, apiKey: String, session: URLSession?) async throws -> SearchEvidence {
        guard !apiKey.isEmpty else { throw SearchError.missingKey }
        try Task.checkCancellation()
        var components = URLComponents(string: "https://api.search.brave.com/res/v1/web/search")!
        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "count", value: "5")
        ]
        guard let url = components.url else { throw SearchError.invalidQuery }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue(apiKey, forHTTPHeaderField: "X-Subscription-Token")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await executeBounded(request, session: session)
        return try decodeBrave(data, query: query)
    }

    static func decodeBrave(_ data: Data, query: String, now: Date = Date()) throws -> SearchEvidence {
        struct Response: Decodable {
            struct WebBlock: Decodable {
                struct Item: Decodable {
                    var title: String?
                    var url: String
                    var description: String?
                    var extra_snippets: [String]?
                }
                var results: [Item]
            }
            var web: WebBlock?
        }
        guard data.count <= maximumBytes else { throw SearchError.tooLarge }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw SearchError.invalidResponse
        }
        let items = (decoded.web?.results ?? []).map { item -> (title: String?, url: String, snippet: String) in
            let parts = ([item.description] + (item.extra_snippets ?? []).map(Optional.some))
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return (item.title, item.url, parts.joined(separator: " "))
        }
        return try buildEvidence(from: items, query: query, now: now)
    }

    // MARK: - SearXNG

    private static func searchSearXNG(query: String, baseURL: String, token: String, session: URLSession?) async throws -> SearchEvidence {
        let endpoint = try validatedSearXNGEndpoint(baseURL)
        try Task.checkCancellation()
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw SearchError.invalidResponse
        }
        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = components.url else { throw SearchError.invalidQuery }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let data = try await executeBounded(request, session: session)
        return try decodeSearXNG(data, query: query)
    }

    static func decodeSearXNG(_ data: Data, query: String, now: Date = Date()) throws -> SearchEvidence {
        struct Response: Decodable {
            struct Item: Decodable {
                var title: String?
                var url: String
                var content: String?
            }
            var results: [Item]
        }
        guard data.count <= maximumBytes else { throw SearchError.tooLarge }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw SearchError.invalidResponse
        }
        let items = decoded.results.map { ($0.title, $0.url, $0.content ?? "") }
        return try buildEvidence(from: items, query: query, now: now)
    }

    // MARK: - Shared Bounded HTTP + Sanitizer

    static func executeBounded(_ request: URLRequest, session: URLSession?) async throws -> Data {
        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await BoundedHTTPDataReader.data(
                for: request,
                session: session ?? Self.session,
                maxBytes: maximumBytes,
                errorMaxBytes: 4096,
                truncateErrorBody: true,
                redirectPolicy: .disallow
            )
        } catch BoundedHTTPDataError.payloadTooLarge {
            throw SearchError.tooLarge
        } catch BoundedHTTPDataError.nonHTTPResponse {
            throw SearchError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            if let detail = extractErrorMessage(from: data) {
                throw SearchError.httpDetail(http.statusCode, detail)
            }
            throw SearchError.http(http.statusCode)
        }
        return data
    }

    static func buildEvidence(
        from items: [(title: String?, url: String, snippet: String)],
        query: String,
        now: Date,
        credits: Double? = nil,
        preserveEmptyTitle: Bool = false
    ) throws -> SearchEvidence {
        var seen = Set<String>()
        var sources: [SearchSource] = []
        for item in items {
            guard sources.count < 5 else { break }
            guard item.url.count <= 4096,
                  let url = URL(string: item.url),
                  (try? URLReader.validate(url)) != nil,
                  seen.insert(url.absoluteString).inserted else { continue }
            let snippet = String(item.snippet.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
            guard !snippet.isEmpty else { continue }
            let rawTitle: String = if preserveEmptyTitle {
                item.title ?? url.host ?? ""
            } else {
                item.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? item.title! : (url.host ?? "")
            }
            let title = String(rawTitle.prefix(300))
            sources.append(SearchSource(id: sources.count + 1, title: title, url: url, snippet: snippet))
        }
        guard !sources.isEmpty else { throw SearchError.noResults }
        return SearchEvidence(query: query, searchedAt: now, sources: sources, credits: credits)
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for key in ["detail", "error", "message"] {
            if let nested = json[key] as? [String: Any],
               let msg = (nested["error"] as? String) ?? (nested["message"] as? String) {
                let cleaned = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { return EndpointRedactor.redactSecrets(in: String(cleaned.prefix(200))) }
            } else if let value = json[key] as? String {
                let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { return EndpointRedactor.redactSecrets(in: String(cleaned.prefix(200))) }
            }
        }
        return nil
    }
}
