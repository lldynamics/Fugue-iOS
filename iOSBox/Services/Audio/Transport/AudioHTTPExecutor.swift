import Foundation

/// Bounded ephemeral HTTP executor with API key pool rotation, consent verification,
/// and same-origin redirect enforcement for cloud audio endpoints.
enum AudioHTTPExecutor {
    static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config)
    }()

    static func executeWithKeyRotation(
        baseURL: String,
        primaryKey: String,
        extraKeys: [String],
        keyRouter: APIKeyPoolRouter,
        session: URLSession,
        maxResponseBytes: Int,
        consentDefaults: UserDefaults,
        validateBeforeSending: (@MainActor @Sendable () throws -> Void)? = nil,
        buildURLRequest: (String) throws -> URLRequest
    ) async throws -> (Data, String?) {
        try AppCompliance.requireConsent(defaults: consentDefaults)
        guard !NetworkLocation.isInsecureServiceURL(baseURL) else {
            throw LLMError.invalidURL(baseURL)
        }

        let orderedKeys = try keyRouter.orderedKeys(
            from: [primaryKey] + extraKeys,
            protocolType: .openAICompatible,
            baseURL: baseURL
        )
        let activeSession = session
        var lastError: Error?

        for (index, candidateKey) in orderedKeys.prefix(4).enumerated() {
            try Task.checkCancellation()
            try AppCompliance.requireConsent(defaults: consentDefaults)
            try await validateBeforeSending?()
            var req = try buildURLRequest(candidateKey)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            do {
                let (bytes, response) = try await activeSession.bytes(for: req, delegate: SameOriginRedirectDelegate.shared)
                defer { bytes.task.cancel() }
                try await LLMHTTPPolicy.validateHTTPResponse(response, bytes: bytes)
                if response.expectedContentLength > Int64(maxResponseBytes) {
                    throw LLMError.apiError(String(localized: "音频响应数据超出大小上限。"))
                }
                var data = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    guard data.count < maxResponseBytes else {
                        throw LLMError.apiError(String(localized: "音频响应数据超出大小上限。"))
                    }
                    data.append(byte)
                }
                keyRouter.markHealthy(key: candidateKey, protocolType: .openAICompatible, baseURL: baseURL)
                let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
                return (data, contentType)
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                throw CancellationError()
            } catch let err as LLMError {
                if case .httpError(let status, _) = err,
                   [401, 402, 403, 429].contains(status),
                   index + 1 < min(orderedKeys.count, 4) {
                    keyRouter.markUnhealthy(
                        key: candidateKey,
                        protocolType: .openAICompatible,
                        baseURL: baseURL,
                        statusCode: status
                    )
                    lastError = err
                    continue
                }
                throw err
            }
        }
        throw lastError ?? LLMError.emptyResponse
    }
}
