import Foundation
import FugueCore

public final class LLMTransportRuntime: Sendable {
    public static let shared = LLMTransportRuntime()

    public static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }

    public let session: URLSession
    public let casStore: CASBlobStore
    public let capabilityCache: GatewayCapabilityCache
    public let keyRouter: APIKeyPoolRouter
    private let adapters: [APIProtocolType: any LLMProtocolAdapter]

    public init(
        session: URLSession = LLMTransportRuntime.makeDefaultSession(),
        casStore: CASBlobStore = .shared,
        capabilityCache: GatewayCapabilityCache = .shared,
        keyRouter: APIKeyPoolRouter = .shared,
        adapters: [APIProtocolType: any LLMProtocolAdapter] = LLMProtocolAdapterRegistry.defaultAdapters
    ) {
        self.session = session
        self.casStore = casStore
        self.capabilityCache = capabilityCache
        self.keyRouter = keyRouter
        self.adapters = adapters
    }

    public func streamChat(
        _ request: LLMChatRequest,
        consentDefaults: UserDefaults = AppCompliance.consentDefaults
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        do { try AppCompliance.requireConsent(defaults: consentDefaults) }
        catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
        var checked = request
        nonisolated(unsafe) let defaults = consentDefaults
        let validate = request.validateBeforeSending
        checked.validateBeforeSending = {
            try AppCompliance.requireConsent(defaults: defaults)
            try validate?()
        }
        return startStream(checked, session: session)
    }

    private func startStream(_ request: LLMChatRequest, session: URLSession) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let needsAsyncPrep = request.messages.contains { !$0.attachments.isEmpty }
        guard needsAsyncPrep else {
            return dispatchAdapterStream(request, session: session)
        }
        let store = self.casStore
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    try LLMMessagePreprocessor.validateAttachmentBudget(for: request, casStore: store)
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
                let hydratedRequest = LLMMessagePreprocessor.hydrateCASAttachmentsIfNeeded(request, from: store)
                let inner = self.dispatchAdapterStream(hydratedRequest, session: session)
                do {
                    for try await event in inner {
                        try Task.checkCancellation()
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func dispatchAdapterStream(
        _ hydratedRequest: LLMChatRequest,
        session: URLSession
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        guard let adapter = adapters[hydratedRequest.protocolType] else {
            return AsyncThrowingStream { $0.finish(throwing: LLMError.invalidURL(hydratedRequest.baseURL)) }
        }
        return adapter.streamChat(
            hydratedRequest,
            capabilityCache: capabilityCache,
            keyRouter: keyRouter,
            session: session
        )
    }

    public static func buildPingRequest(
        providerName: String,
        protocolType: APIProtocolType,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader],
        modelID: String,
        supportsReasoning: Bool = false,
        idleTimeoutSeconds: TimeInterval? = nil
    ) -> LLMChatRequest {
        let effectiveReasoning = supportsReasoning || ModelSpec.inferReasoningSupport(modelID: modelID)
        return LLMChatRequest(
            providerName: providerName,
            protocolType: protocolType,
            baseURL: baseURL,
            apiKey: apiKey,
            apiKeys: apiKeys,
            customHeaders: customHeaders,
            modelID: modelID,
            supportsReasoning: effectiveReasoning,
            systemPrompt: "",
            messages: [
                LLMPromptMessage(role: .user, content: "Reply with: OK", attachments: [])
            ],
            temperature: nil,
            topP: 1.0,
            maxOutputTokens: effectiveReasoning ? 1024 : 64,
            enableThinking: false,
            thinkingBudgetTokens: 1024,
            idleTimeoutSeconds: idleTimeoutSeconds
        )
    }

    /// Sends a minimal 1-turn probe request to verify credentials/endpoint and measure TTFT.
    public func pingModel(
        providerName: String,
        protocolType: APIProtocolType,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader],
        modelID: String,
        supportsReasoning: Bool = false,
        idleTimeoutSeconds: TimeInterval? = nil,
        session customSession: URLSession? = nil
    ) async throws -> LLMPingResult {
        let req = Self.buildPingRequest(
            providerName: providerName,
            protocolType: protocolType,
            baseURL: baseURL,
            apiKey: apiKey,
            apiKeys: apiKeys,
            customHeaders: customHeaders,
            modelID: modelID,
            supportsReasoning: supportsReasoning,
            idleTimeoutSeconds: idleTimeoutSeconds
        )

        let start = ContinuousClock.now
        var firstMs: Int?
        var sawOutput = false
        var visibleCharacters = 0
        var promptTokens: Int?
        var completionTokens: Int?
        var cachedTokens: Int?
        var cacheWriteTokens: Int?
        var providerCostUSD: Double?

        // The user explicitly requested this fixed probe; it has no conversation data.
        streamLoop: for try await event in startStream(req, session: customSession ?? session) {
            switch event {
            case .reasoningDelta(let r) where !r.isEmpty:
                if firstMs == nil { firstMs = LLMResilienceExecutor.elapsedMs(since: start) }
                sawOutput = true
            case .thinkingBlock:
                if firstMs == nil { firstMs = LLMResilienceExecutor.elapsedMs(since: start) }
                sawOutput = true
            case .contentDelta(let c) where !c.isEmpty:
                if firstMs == nil { firstMs = LLMResilienceExecutor.elapsedMs(since: start) }
                sawOutput = true
                visibleCharacters += c.count
                if visibleCharacters >= 32 {
                    break streamLoop
                }
            case .usage(let prompt, let completion):
                if let valid = LLMUsage.valid(prompt) { promptTokens = valid }
                if let valid = LLMUsage.valid(completion) { completionTokens = valid }
            case .cacheUsage(let cached, let write):
                if let valid = LLMUsage.valid(cached) { cachedTokens = valid }
                if let valid = LLMUsage.valid(write) { cacheWriteTokens = valid }
            case .providerCost(let cost):
                providerCostUSD = PricingValidation.validPrice(cost)
            default:
                break
            }
        }

        let total = LLMResilienceExecutor.elapsedMs(since: start)
        guard sawOutput else { throw LLMError.emptyResponse }
        return LLMPingResult(
            modelID: modelID,
            ttftMs: firstMs ?? total,
            totalMs: total,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cachedTokens: cachedTokens,
            cacheWriteTokens: cacheWriteTokens,
            providerCostUSD: providerCostUSD
        )
    }

    public func fetchModels(
        providerName _: String,
        protocolType: APIProtocolType,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader],
        keyRouter customKeyRouter: APIKeyPoolRouter? = nil,
        session customSession: URLSession? = nil
    ) async throws -> [ModelSpec] {
        let endpoint = try EndpointResolver.modelsEndpoint(baseURL: baseURL, protocolType: protocolType)
        guard ["http", "https"].contains(endpoint.scheme?.lowercased() ?? ""),
              !NetworkLocation.isInsecureServiceURL(baseURL) else {
            throw LLMError.invalidURL(baseURL)
        }
        let router = customKeyRouter ?? self.keyRouter
        let orderedKeys = try router.orderedKeys(
            from: [apiKey] + apiKeys,
            protocolType: protocolType,
            baseURL: baseURL
        )
        guard let adapter = adapters[protocolType] else {
            throw LLMError.invalidURL(baseURL)
        }
        let activeSession = customSession ?? session
        var lastError: Error?

        for (index, candidateKey) in orderedKeys.prefix(4).enumerated() {
            do {
                let specs = try await adapter.fetchModels(
                    baseURL: baseURL,
                    apiKey: candidateKey,
                    customHeaders: customHeaders,
                    session: activeSession
                )
                router.markHealthy(key: candidateKey, protocolType: protocolType, baseURL: baseURL)
                return specs
            } catch LLMError.httpError(let code, let msg) where [401, 402, 403, 429].contains(code) {
                if orderedKeys.count > 1 {
                    router.markUnhealthy(
                        key: candidateKey,
                        protocolType: protocolType,
                        baseURL: baseURL,
                        statusCode: code
                    )
                }
                let err = LLMError.httpError(code, msg)
                if index + 1 < min(orderedKeys.count, 4) {
                    lastError = err
                    continue
                }
                throw err
            } catch {
                throw error
            }
        }
        throw lastError ?? LLMError.emptyResponse
    }
}
