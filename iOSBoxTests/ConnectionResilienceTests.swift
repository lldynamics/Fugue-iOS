import Foundation
import SwiftData
import XCTest
@testable import iOSBox
import FugueCore
import FugueLLM
import FuguePersistence

private final class ResilienceMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, Int, URLProtocol, URLProtocolClient) -> Void

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var authHeaders: [String: [String]] = [:]
    nonisolated(unsafe) private static var stopHooks: [String: @Sendable () -> Void] = [:]

    static func register(
        host: String,
        onStop: (@Sendable () -> Void)? = nil,
        handler: @escaping Handler
    ) {
        let key = host.lowercased()
        lock.lock()
        defer { lock.unlock() }
        handlers[key] = handler
        counts[key] = 0
        authHeaders[key] = []
        if let onStop {
            stopHooks[key] = onStop
        } else {
            stopHooks.removeValue(forKey: key)
        }
    }

    static func count(for host: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[host.lowercased(), default: 0]
    }

    static func recordedAuthHeaders(for host: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return authHeaders[host.lowercased(), default: []]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let client else { return }
        let host = request.url?.host?.lowercased() ?? ""
        let auth = request.value(forHTTPHeaderField: "Authorization")
            ?? request.value(forHTTPHeaderField: "x-api-key")
            ?? request.value(forHTTPHeaderField: "x-goog-api-key")
            ?? ""

        Self.lock.lock()
        let attempt = Self.counts[host, default: 0] + 1
        Self.counts[host] = attempt
        Self.authHeaders[host, default: []].append(auth)
        let handler = Self.handlers[host]
        Self.lock.unlock()

        guard let handler else {
            client.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        handler(request, attempt, self, client)
    }

    override func stopLoading() {
        let host = request.url?.host?.lowercased() ?? ""
        Self.lock.lock()
        let hook = Self.stopHooks.removeValue(forKey: host)
        Self.lock.unlock()
        hook?()
    }
}

@MainActor
final class ConnectionResilienceTests: XCTestCase {

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResilienceMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    func testRetryBudgetCombinesDowngradesAndRotationsAndStopsOnExhausted429() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        for exhausted in [false, true] {
            let host = UUID().uuidString.lowercased() + ".invalid"
            ResilienceMockURLProtocol.register(host: host) { request, attempt, proto, client in
                let status = exhausted ? 429 : (attempt.isMultiple(of: 2) ? 401 : 400)
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: Data("{}".utf8))
                client.urlProtocolDidFinishLoading(proto)
            }
            let base = "https://\(host)/v1"
            let request = LLMChatRequest(providerName: "Test", protocolType: .openAICompatible, baseURL: base,
                apiKey: "a", apiKeys: exhausted ? ["b"] : ["b", "c", "d"], customHeaders: [], modelID: "demo",
                supportsReasoning: false, systemPrompt: "", messages: [], temperature: nil, topP: 1,
                maxOutputTokens: nil, enableThinking: false, thinkingBudgetTokens: 0)
            let stream = LLMResilienceExecutor.streamWithResilience(
                request: request, initialState: 0, capabilityCache: GatewayCapabilityCache(defaults: nil),
                keyRouter: APIKeyPoolRouter(), session: session,
                buildURLRequest: { _, _ in URLRequest(url: URL(string: base)!) },
                degradeOn400: { _, _, state, _ in state += 1; return true },
                consumeStream: { _, _, _, _ in XCTFail("Unexpected successful response") })
            do {
                for try await _ in stream {}
                XCTFail("Expected terminal HTTP error")
            } catch LLMError.httpError(let code, _) {
                XCTAssertEqual(code, exhausted ? 429 : 401)
            }
            XCTAssertEqual(ResilienceMockURLProtocol.count(for: host), exhausted ? 2 : 6)
        }
    }

    // MARK: - 1. Stream Idle Watchdog & Heartbeat Keep-Alive

    func testStreamIdleWatchdogFailsHungStreamTriggersFallbackAndHonorsHeartbeats() async throws {
        // Verify smart default idle timeouts
        let stdReq = LLMChatRequest(
            providerName: "Cloud",
            protocolType: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            apiKey: "sk-1",
            customHeaders: [],
            modelID: "gpt-4.1",
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "hi")],
            temperature: nil,
            topP: 1,
            maxOutputTokens: nil,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )
        let reasoningReq = LLMChatRequest(
            providerName: "Cloud",
            protocolType: .openAICompatible,
            baseURL: "https://api.deepseek.com/v1",
            apiKey: "sk-1",
            customHeaders: [],
            modelID: "deepseek-reasoner",
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "hi")],
            temperature: nil,
            topP: 1,
            maxOutputTokens: nil,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )
        let customReq = LLMChatRequest(
            providerName: "Custom",
            protocolType: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            apiKey: "sk-1",
            customHeaders: [],
            modelID: "gpt-4.1",
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "hi")],
            temperature: nil,
            topP: 1,
            maxOutputTokens: nil,
            enableThinking: false,
            thinkingBudgetTokens: 1024,
            idleTimeoutSeconds: 30
        )
        XCTAssertEqual(LLMResilienceExecutor.resolvedIdleTimeout(for: stdReq), 45)
        XCTAssertEqual(LLMResilienceExecutor.resolvedIdleTimeout(for: reasoningReq), 120)
        XCTAssertEqual(LLMResilienceExecutor.resolvedIdleTimeout(for: customReq), 30)

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        // 1a. Hung stream after HTTP 200 headers times out fast, closes socket, and triggers backup fallback in ChatRuntime
        let hungHost = "hung-\(UUID().uuidString.lowercased()).invalid"
        let backupHost = "backup-\(UUID().uuidString.lowercased()).invalid"
        let hungClosed = expectation(description: "Hung upstream socket closed by watchdog")

        ResilienceMockURLProtocol.register(host: hungHost, onStop: { hungClosed.fulfill() }) { req, _, proto, client in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(proto, didReceive: resp, cacheStoragePolicy: .notAllowed)
            // Intentionally never finish or send body bytes
        }
        ResilienceMockURLProtocol.register(host: backupHost) { req, _, proto, client in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(proto, didReceive: resp, cacheStoragePolicy: .notAllowed)
            let body = "data: {\"choices\":[{\"delta\":{\"content\":\"Backup rescued!\"}}]}\n\ndata: [DONE]\n\n"
            client.urlProtocol(proto, didLoad: Data(body.utf8))
            client.urlProtocolDidFinishLoading(proto)
        }

        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext

        let primaryProvider = ProviderConfig(name: "HungRelay", protocolType: .openAICompatible, baseURL: "https://\(hungHost)/v1", models: [ModelSpec(id: "m1")])
        let backupProvider = ProviderConfig(name: "HealthyBackup", protocolType: .openAICompatible, baseURL: "https://\(backupHost)/v1", models: [ModelSpec(id: "m2")])
        context.insert(primaryProvider)
        context.insert(backupProvider)
        defer {
            KeychainService.shared.deleteAPIKey(for: primaryProvider.id)
            KeychainService.shared.deleteAPIKey(for: backupProvider.id)
        }
        _ = KeychainService.shared.saveAPIKey("sk-p", for: primaryProvider.id)
        _ = KeychainService.shared.saveAPIKey("sk-b", for: backupProvider.id)

        let conv = Conversation(primaryTarget: primaryProvider.makeTarget(for: primaryProvider.models[0]))
        conv.assistanceSettings.fallbackEnabled = true
        conv.assistanceSettings.fallbackTargets = [backupProvider.makeTarget(for: backupProvider.models[0])]
        context.insert(conv)
        try context.save()

        let engine = ChatRuntime { req in
            let fastReq = LLMChatRequest(
                providerName: req.providerName,
                protocolType: req.protocolType,
                baseURL: req.baseURL,
                apiKey: req.apiKey,
                apiKeys: req.apiKeys,
                customHeaders: req.customHeaders,
                modelID: req.modelID,
                supportsReasoning: req.supportsReasoning,
                systemPrompt: req.systemPrompt,
                messages: req.messages,
                temperature: req.temperature,
                topP: req.topP,
                maxOutputTokens: req.maxOutputTokens,
                enableThinking: req.enableThinking,
                thinkingBudgetTokens: req.thinkingBudgetTokens,
                idleTimeoutSeconds: 0.10
            )
            return OpenAICompatibleAdapter.streamChat(fastReq, session: session)
        }

        XCTAssertEqual(engine.turns.sendUserMessage(text: "Hello", attachments: [], in: conv, providers: [primaryProvider, backupProvider], context: context), .sent)
        await fulfillment(of: [hungClosed], timeout: 2.0)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while engine.sessions.isGenerating(in: conv.id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(engine.sessions.isGenerating(in: conv.id))
        let reply = try XCTUnwrap(conv.sortedMessages.last)
        XCTAssertEqual(reply.content, "Backup rescued!")
        XCTAssertEqual(reply.providerID, backupProvider.id)
        XCTAssertEqual(reply.assistanceMetadata.fallbackNotices.count, 1)

        // 1b. SSE comment heartbeats (`: keep-alive\n`) keep watchdog alive past single idle window
        let heartbeatHost = "heartbeat-\(UUID().uuidString.lowercased()).invalid"
        ResilienceMockURLProtocol.register(host: heartbeatHost) { req, _, proto, client in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(proto, didReceive: resp, cacheStoragePolicy: .notAllowed)
            for _ in 0..<3 {
                Thread.sleep(forTimeInterval: 0.055)
                client.urlProtocol(proto, didLoad: Data(": keep-alive\n\n".utf8))
            }
            let donePayload = "data: {\"choices\":[{\"delta\":{\"content\":\"Alive\"}}]}\n\ndata: [DONE]\n\n"
            client.urlProtocol(proto, didLoad: Data(donePayload.utf8))
            client.urlProtocolDidFinishLoading(proto)
        }
        let heartbeatReq = LLMChatRequest(
            providerName: "HB",
            protocolType: .openAICompatible,
            baseURL: "https://\(heartbeatHost)/v1",
            apiKey: "sk-hb",
            customHeaders: [],
            modelID: "gpt-4.1",
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "ping")],
            temperature: nil,
            topP: 1,
            maxOutputTokens: nil,
            enableThinking: false,
            thinkingBudgetTokens: 1024,
            idleTimeoutSeconds: 0.14
        )
        var collected = ""
        for try await ev in OpenAICompatibleAdapter.streamChat(heartbeatReq, session: session) {
            if case .contentDelta(let d) = ev { collected += d }
        }
        XCTAssertEqual(collected, "Alive")
    }

    // MARK: - 2. Retry-After, Request-ID Enrichment, and Single-Key Transient Retry

    func testTransientBackoffRetryRetryAfterParsingAndRequestIDEnrichment() async throws {
        let url = URL(string: "https://api.example.com/v1/chat/completions")!
        let secsResp = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "1.25"])!
        XCTAssertEqual(try XCTUnwrap(LLMHTTPPolicy.parseRetryAfter(from: secsResp)), 1.25, accuracy: 0.001)

        let msResp = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["retry-after-ms": "250"])!
        XCTAssertEqual(try XCTUnwrap(LLMHTTPPolicy.parseRetryAfter(from: msResp)), 0.25, accuracy: 0.001)

        let refDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-19T02:00:00Z"))
        let dateResp = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "Thu, 19 Nov 2026 02:00:03 GMT"])!
        XCTAssertEqual(try XCTUnwrap(LLMHTTPPolicy.parseRetryAfter(from: dateResp, now: refDate)), 3.0, accuracy: 0.001)

        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let router = APIKeyPoolRouter()

        // 2a. Transient 503 with short retry-after-ms retries once and succeeds
        let transientHost = "transient503-\(UUID().uuidString.lowercased()).invalid"
        ResilienceMockURLProtocol.register(host: transientHost) { req, attempt, proto, client in
            if attempt == 1 {
                let r = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json", "retry-after-ms": "60"])!
                client.urlProtocol(proto, didReceive: r, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: Data(#"{"error":{"message":"upstream overloaded"}}"#.utf8))
                client.urlProtocolDidFinishLoading(proto)
            } else {
                let r = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
                client.urlProtocol(proto, didReceive: r, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: Data("data: {\"choices\":[{\"delta\":{\"content\":\"Recovered\"}}]}\n\ndata: [DONE]\n\n".utf8))
                client.urlProtocolDidFinishLoading(proto)
            }
        }

        let req503 = LLMChatRequest(
            providerName: "Gateway",
            protocolType: .openAICompatible,
            baseURL: "https://\(transientHost)/v1",
            apiKey: "sk-single",
            customHeaders: [],
            modelID: "gpt-4.1",
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "hi")],
            temperature: nil,
            topP: 1,
            maxOutputTokens: nil,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )
        var retryStatuses: [Int] = []
        var text503 = ""
        for try await ev in OpenAICompatibleAdapter.streamChat(req503, keyRouter: router, session: session) {
            if case .retrying(let status) = ev { retryStatuses.append(status) }
            if case .contentDelta(let d) = ev { text503 += d }
        }
        XCTAssertEqual(retryStatuses, [503])
        XCTAssertEqual(text503, "Recovered")
        XCTAssertEqual(ResilienceMockURLProtocol.count(for: transientHost), 2)

        // 2b. 429 with long Retry-After (60s) fails immediately without stalling and surfaces x-request-id
        let longRateHost = "rate60-\(UUID().uuidString.lowercased()).invalid"
        ResilienceMockURLProtocol.register(host: longRateHost) { req, _, proto, client in
            let r = HTTPURLResponse(
                url: req.url!,
                statusCode: 429,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/json",
                    "Retry-After": "60",
                    "x-request-id": "req_998877"
                ]
            )!
            client.urlProtocol(proto, didReceive: r, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: Data(#"{"error":{"message":"Rate limit exceeded"}}"#.utf8))
            client.urlProtocolDidFinishLoading(proto)
        }
        let req429 = LLMChatRequest(
            providerName: "Gateway",
            protocolType: .openAICompatible,
            baseURL: "https://\(longRateHost)/v1",
            apiKey: "sk-single",
            customHeaders: [],
            modelID: "gpt-4.1",
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "hi")],
            temperature: nil,
            topP: 1,
            maxOutputTokens: nil,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )
        do {
            for try await _ in OpenAICompatibleAdapter.streamChat(req429, keyRouter: router, session: session) {}
            XCTFail("Expected HTTP 429")
        } catch LLMError.httpError(let status, let detail) {
            XCTAssertEqual(status, 429)
            XCTAssertTrue(detail.contains("Rate limit exceeded"))
            XCTAssertTrue(detail.contains("req_998877"))
        }
        XCTAssertEqual(ResilienceMockURLProtocol.count(for: longRateHost), 1, "Long Retry-After must fail fast")
    }

    // MARK: - 3. Multi-Key Pool Round-Robin, Cooldown Failover, and Encrypted Backup

    func testOpenRouterReportsEveryInvalidSlotBeforePingOrCatalogRequest() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let host = "openrouter.ai"
        let url = "https://OPENROUTER.ai/api/v1/#"
        let valid = "sk-or-v1-" + String(repeating: "a", count: 64)
        let invalid = "sk-ant-wrong-provider"
        ResilienceMockURLProtocol.register(host: host) { _, _, proto, client in
            XCTFail("Invalid keys must be rejected before networking")
            client.urlProtocol(proto, didFailWithError: URLError(.badServerResponse))
        }

        do {
            _ = try await LLMTransportRuntime.shared.pingModel(providerName: "Custom", protocolType: .openAICompatible,
                                              baseURL: url, apiKey: valid, apiKeys: [valid, invalid],
                                              customHeaders: [], modelID: "openrouter/auto", session: session)
            XCTFail("Expected the second backup to be rejected")
        } catch {
            let message = ModelSetup.verificationAdvice(for: error, checkingModel: true)
            XCTAssertTrue(message.contains(String(localized: "备用 Key #\(2)")))
            XCTAssertFalse(message.contains(String(localized: "主 Key")))
            XCTAssertFalse(message.contains(invalid))
        }

        do {
            _ = try await LLMTransportRuntime.shared.fetchModels(providerName: "Custom", protocolType: .openAICompatible,
                                                baseURL: url, apiKey: invalid, apiKeys: [valid, valid, valid, invalid],
                                                customHeaders: [], session: session)
            XCTFail("Expected both invalid slots, including the one beyond the retry limit")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(String(localized: "主 Key")))
            XCTAssertTrue(error.localizedDescription.contains(String(localized: "备用 Key #\(4)")))
            XCTAssertFalse(error.localizedDescription.contains(invalid))
            XCTAssertFalse(error.localizedDescription.contains(valid))
        }
        XCTAssertEqual(ResilienceMockURLProtocol.count(for: host), 0)

        ResilienceMockURLProtocol.register(host: host) { request, _, proto, client in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            let body = "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}]}\n\ndata: [DONE]\n\n"
            client.urlProtocol(proto, didLoad: Data(body.utf8))
            client.urlProtocolDidFinishLoading(proto)
        }
        _ = try await LLMTransportRuntime.shared.pingModel(providerName: "Custom", protocolType: .openAICompatible,
                                          baseURL: url, apiKey: "", apiKeys: [valid],
                                          customHeaders: [], modelID: "openrouter/auto", session: session)
        XCTAssertEqual(ResilienceMockURLProtocol.recordedAuthHeaders(for: host), ["Bearer " + valid])
    }

    func testOpenRouterValidationPreservesBackupOnlyPublicCatalogAndRelayConfigurations() throws {
        let router = APIKeyPoolRouter()
        let valid = "sk-or-v1-" + String(repeating: "b", count: 64)
        let direct = "https://openrouter.ai./api/v1"
        XCTAssertEqual(try router.orderedKeys(from: ["", " Bearer " + valid + "\n", valid],
                                              protocolType: .openAICompatible, baseURL: direct), [valid])
        XCTAssertEqual(try router.orderedKeys(from: [""], protocolType: .openAICompatible, baseURL: direct), [""])
        XCTAssertThrowsError(try router.orderedKeys(from: ["sk-or-v1-short"], protocolType: .openAICompatible, baseURL: direct))
        let relay = "https://openrouter.ai.example.com/openrouter.ai"
        XCTAssertEqual(try router.orderedKeys(from: ["relay-key"], protocolType: .openAICompatible, baseURL: relay), ["relay-key"])
        XCTAssertThrowsError(try router.orderedKeys(from: ["wrong.dotted.secret"], protocolType: .openAICompatible, baseURL: direct))
        let token = "eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJodHRwczovL29wZW5yb3V0ZXIuYWkiLCJzY29wZSI6ImluZmVyZW5jZSJ9.c2ln"
        XCTAssertEqual(try router.orderedKeys(from: [token], protocolType: .openAICompatible, baseURL: direct), [token])
    }

    func testMultiKeyPoolRoundRobinFailoverAndEncryptedBackupPersistence() async throws {
        let router = APIKeyPoolRouter()
        let baseURL = "https://pool-test.invalid/v1"

        // Round-robin distributes starting key across turns
        let r1 = try router.orderedKeys(from: ["sk-a", "sk-b", "sk-c"], protocolType: .openAICompatible, baseURL: baseURL)
        let r2 = try router.orderedKeys(from: ["sk-a", "sk-b", "sk-c"], protocolType: .openAICompatible, baseURL: baseURL)
        let r3 = try router.orderedKeys(from: ["sk-a", "sk-b", "sk-c"], protocolType: .openAICompatible, baseURL: baseURL)
        XCTAssertEqual(r1.first, "sk-a")
        XCTAssertEqual(r2.first, "sk-b")
        XCTAssertEqual(r3.first, "sk-c")

        // Live HTTP failover: sk-dead returns 429 (even with Retry-After: 120), immediately switches to sk-good in 0ms
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let poolHost = "multipool-\(UUID().uuidString.lowercased()).invalid"
        ResilienceMockURLProtocol.register(host: poolHost) { req, _, proto, client in
            let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
            if auth == "Bearer sk-dead" {
                let r = HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json", "Retry-After": "120"])!
                client.urlProtocol(proto, didReceive: r, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: Data(#"{"error":{"message":"key quota exhausted"}}"#.utf8))
                client.urlProtocolDidFinishLoading(proto)
            } else {
                let r = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
                client.urlProtocol(proto, didReceive: r, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: Data("data: {\"choices\":[{\"delta\":{\"content\":\"From \(auth)\"}}]}\n\ndata: [DONE]\n\n".utf8))
                client.urlProtocolDidFinishLoading(proto)
            }
        }

        let liveRouter = APIKeyPoolRouter()
        let poolReq = LLMChatRequest(
            providerName: "Pool",
            protocolType: .openAICompatible,
            baseURL: "https://\(poolHost)/v1",
            apiKey: "sk-dead",
            apiKeys: ["sk-good"],
            customHeaders: [],
            modelID: "gpt-4.1",
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "hi")],
            temperature: nil,
            topP: 1,
            maxOutputTokens: nil,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )

        var firstOut = ""
        for try await ev in OpenAICompatibleAdapter.streamChat(poolReq, keyRouter: liveRouter, session: session) {
            if case .contentDelta(let d) = ev { firstOut += d }
        }
        XCTAssertEqual(firstOut, "From Bearer sk-good")
        XCTAssertEqual(ResilienceMockURLProtocol.recordedAuthHeaders(for: poolHost), ["Bearer sk-dead", "Bearer sk-good"])

        // Next turn skips cooled-down sk-dead immediately on the very first HTTP call!
        var secondOut = ""
        for try await ev in OpenAICompatibleAdapter.streamChat(poolReq, keyRouter: liveRouter, session: session) {
            if case .contentDelta(let d) = ev { secondOut += d }
        }
        XCTAssertEqual(secondOut, "From Bearer sk-good")
        XCTAssertEqual(ResilienceMockURLProtocol.count(for: poolHost), 3, "Cooled-down key is skipped on subsequent turn")

        // Encrypted backup round-trips extraAPIKeys + custom idleTimeoutSeconds without leaking plaintext
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let srcContainer = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let srcCtx = srcContainer.mainContext
        let p = ProviderConfig(name: "MultiKeyProvider", protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", models: [ModelSpec(id: "m1")])
        srcCtx.insert(p)
        p.idleTimeoutSeconds = 120
        try srcCtx.save()

        let pid = p.id
        defer {
            KeychainService.shared.deleteAPIKey(for: pid)
            ProviderConnectionSettingsStore.shared.remove(for: pid)
        }
        XCTAssertTrue(KeychainService.shared.saveAPIKey("sk-primary-1111", for: pid))
        XCTAssertTrue(KeychainService.shared.saveExtraAPIKeys(["sk-backup-2222", "sk-backup-3333"], for: pid))
        XCTAssertEqual(p.allAPIKeys, ["sk-primary-1111", "sk-backup-2222", "sk-backup-3333"])

        let encrypted = try EncryptedBackupService.exportEncryptedData(context: srcCtx, password: "Strong-Password-123!")
        let wire = String(decoding: encrypted, as: UTF8.self)
        XCTAssertFalse(wire.contains("sk-backup-2222"))

        KeychainService.shared.deleteAPIKey(for: pid)
        ProviderConnectionSettingsStore.shared.remove(for: pid)
        XCTAssertTrue(KeychainService.shared.loadAllAPIKeys(for: pid).isEmpty)
        XCTAssertEqual(ProviderConnectionSettingsStore.shared.idleTimeoutSeconds(for: pid), 0)

        let dstContainer = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        _ = try EncryptedBackupService.decryptAndApply(data: encrypted, password: "Strong-Password-123!", to: dstContainer.mainContext)
        let restored = try XCTUnwrap(dstContainer.mainContext.fetch(FetchDescriptor<ProviderConfig>()).first)
        defer { restored.deleteAllSecrets() }
        XCTAssertEqual(restored.id, pid)
        XCTAssertFalse(restored.isEnabled)
        XCTAssertEqual(restored.allAPIKeys, ["sk-primary-1111", "sk-backup-2222", "sk-backup-3333"])
        XCTAssertTrue(KeychainService.shared.loadAllAPIKeys(for: pid).isEmpty)
        XCTAssertEqual(ProviderConnectionSettingsStore.shared.idleTimeoutSeconds(for: pid), 120)
    }
}

extension ConnectionResilienceTests {
    private func listedModels(_ kind: APIProtocolType, response: @escaping @Sendable (URLRequest, Int) -> String) async throws -> [ModelSpec] {
        let host = "catalog-\(UUID().uuidString).example"
        ResilienceMockURLProtocol.register(host: host) { request, page, proto, client in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Channel"), "test")
            let field: String = switch kind {
            case .openAICompatible, .openAIResponses: "Authorization"
            case .anthropic: "x-api-key"
            case .gemini: "x-goog-api-key"
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: field), kind == .openAICompatible ? "Bearer fixture" : "fixture")
            let data = Data(response(request, page).utf8)
            client.urlProtocol(proto, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                                  headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: data)
            client.urlProtocolDidFinishLoading(proto)
        }
        return try await LLMTransportRuntime.shared.fetchModels(providerName: "fixture", protocolType: kind, baseURL: "https://\(host)/v1?channel=a%2Fb",
                                               apiKey: "fixture", customHeaders: [CustomHeader(key: "X-Channel", value: "test")], session: makeSession())
    }

    func testModelListShowsNewModelsFirstAndPreservesProviderOrderAndMetadata() async throws {
        let models = try await listedModels(.openAICompatible) { _, _ in
            """
            {"data":[{"id":"legacy","created":1},{"id":"z-new","created":5,"name":"New model","input_modalities":["image","text"],"effort":{"supported_levels":["high"]}},
            {"id":"a-peer","created":5},{"id":"z-new","created":5},{"id":"private-z"},{"id":"private-a"},
            {"id":"image-only","created":99,"architecture":{"output_modalities":["image"]}}]}
            """
        }
        XCTAssertEqual(models.map(\.id), ["z-new", "a-peer", "legacy", "private-z", "private-a"])
        XCTAssertEqual(models.first?.displayName, "New model")
        XCTAssertEqual(models.first?.supportsVision, true)
        XCTAssertEqual(models.first?.supportsReasoning, true)
    }

    func testDirectionalMediaFromCatalogsAndOfficialDocumentation() async throws {
        let router = try await listedModels(.openAICompatible) { _, _ in
            #"{"data":[{"id":"demo","architecture":{"input_modalities":["TEXT","image","audio"],"output_modalities":["Text","audio"]}}]}"#
        }
        let live = try XCTUnwrap(router.first)
        let report = try XCTUnwrap(live.reportedMedia)
        XCTAssertEqual(report[.audioInput], true)
        XCTAssertEqual(report[.audioOutput], true)
        XCTAssertEqual(report[.imageInput], true)
        XCTAssertEqual(report[.imageOutput], false)

        var saved = ModelSpec(id: "demo", supportsVision: false)
        saved.isStarred = true
        let merged = ProviderModelCatalog.merging(router, with: [saved])[0]
        XCTAssertFalse(merged.supportsVision)
        XCTAssertTrue(merged.isStarred)
        XCTAssertEqual(merged.reportedMedia, report)
        XCTAssertEqual(try JSONDecoder().decode(ModelSpec.self, from: JSONEncoder().encode(merged)), merged)
        let old = try JSONDecoder().decode(ModelSpec.self, from: Data(#"{"id":"unknown","displayName":"Unknown","isEnabled":true,"supportsVision":true,"supportsReasoning":false}"#.utf8))
        XCTAssertNil(old.reportedMedia)

        let gemini = try await listedModels(.gemini) { _, _ in
            #"{"models":[{"name":"models/demo","supportedInputModalities":["VIDEO"],"supportedOutputModalities":["TEXT","IMAGE"]}]}"#
        }
        XCTAssertEqual(gemini.first?.reportedMedia?[.videoInput], true)
        XCTAssertEqual(gemini.first?.reportedMedia?[.imageOutput], true)
        let claude = try await listedModels(.anthropic) { _, _ in
            #"{"data":[{"id":"demo","capabilities":{"image_input":{"supported":true}}}]}"#
        }
        XCTAssertEqual(claude.first?.reportedMedia?[.imageInput], true)
        XCTAssertNil(claude.first?.reportedMedia?[.audioOutput])

        let official = "https://api.openai.com/v1"
        var audio = ModelSpec(id: "gpt-audio")
        XCTAssertEqual(audio.mediaCapabilities(baseURL: official)[.audioOutput], true)
        XCTAssertNil(audio.mediaCapabilities(baseURL: "https://relay.invalid/v1")[.audioOutput])
        audio.reportedMedia = ModelMediaCapabilities(outputs: ["text"])
        XCTAssertEqual(audio.mediaCapabilities(baseURL: official)[.audioOutput], false)
        XCTAssertEqual(audio.mediaCapabilities(baseURL: official)[.audioInput], true)
        XCTAssertEqual(ModelSpec(id: "tts-1").mediaCapabilities(baseURL: official)[.audioInput], false)
        XCTAssertNil(ModelSpec(id: "gpt-audio-custom").mediaCapabilities(baseURL: official)[.audioOutput])
    }

    func testModelListRejectsBodyExceedingTheCatalogBudget() async {
        do {
            _ = try await listedModels(.openAICompatible) { _, _ in
                #"{"data":[]}"# + String(repeating: " ", count: 4 * 1024 * 1024)
            }
            XCTFail("The catalog should fit within one page's size limit.")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum)
        }
    }

    func testModelListChargesRowsAcrossPagesBeforeDeduplication() async {
        do {
            _ = try await listedModels(.anthropic) { _, page in
                let rows = Array(repeating: #"{"id":"fixture"}"#, count: 6_000).joined(separator: ",")
                return "{\"data\":[\(rows)],\"has_more\":\(page == 1),\"last_id\":\"page-1\"}"
            }
            XCTFail("The second page should exceed the shared catalog entry budget.")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum)
        }
    }

    func testAnthropicListsAllPagesWithGatewayQueryAndOriginalCredentials() async throws {
        let models = try await listedModels(.anthropic) { req, page in
            XCTAssertTrue(req.url!.absoluteString.contains("channel=a%2Fb"))
            XCTAssertNotNil(req.value(forHTTPHeaderField: "anthropic-version"))
            if page == 1 { return #"{"data":[{"id":"new","display_name":"New"}],"last_id":"new","has_more":true}"# }
            XCTAssertEqual(page, 2)
            XCTAssertTrue(req.url!.absoluteString.contains("after_id=new"))
            return #"{"data":[{"id":"new"},{"id":"another"}],"has_more":false}"#
        }
        XCTAssertEqual(models.map(\.id), ["new", "another"])
        XCTAssertEqual(models.first?.displayName, "New")
    }

    func testGeminiFindsTextChatModelsOnLaterPagesAndEncodesOpaqueToken() async throws {
        let models = try await listedModels(.gemini) { req, page in
            if page == 1 {
                return #"{"models":[{"name":"models/embed","supportedGenerationMethods":["embedContent"]}],"nextPageToken":"a+/=&"}"#
            }
            XCTAssertEqual(page, 2)
            XCTAssertTrue(req.url!.absoluteString.contains("channel=a%2Fb"))
            XCTAssertTrue(req.url!.absoluteString.contains("pageToken=a%2B%2F%3D%26"))
            return #"{"models":[{"name":"models/new","displayName":"New","supportedGenerationMethods":["generateContent"]},{"name":"models/voice","supportedOutputModalities":["AUDIO"]}]}"#
        }
        XCTAssertEqual(models.map(\.id), ["new"])
    }

    func testBrokenPaginationFailsInsteadOfReturningAnIncompleteCatalog() async {
        for kind in [APIProtocolType.anthropic, .gemini] {
            do {
                _ = try await listedModels(kind) { _, page in
                    XCTAssertLessThanOrEqual(page, 2)
                    return kind == .gemini ? #"{"models":[{"name":"first"}],"nextPageToken":"same"}"#
                        : #"{"data":[{"id":"first"}],"has_more":true}"#
                }
                XCTFail("Expected malformed pagination to fail")
            } catch { XCTAssertEqual((error as? URLError)?.code, .cannotParseResponse) }
        }
    }

    func testModelDirectoryDistinguishesValidEmptyResponsesFromMalformedRecords() async throws {
        for kind in [APIProtocolType.openAICompatible, .anthropic, .gemini] {
            let field = kind == .gemini ? "models" : "data"
            let empty = try await listedModels(kind) { _, _ in "{\"\(field)\":[]}" }
            XCTAssertTrue(empty.isEmpty)
            for invalid in ["{}", "{\"\(field)\":[{}]}"] {
                do {
                    _ = try await listedModels(kind) { _, _ in invalid }
                    XCTFail("Invalid model directory was accepted by \(kind)")
                } catch { XCTAssertEqual((error as? URLError)?.code, .cannotParseResponse) }
            }
        }
    }
}

extension ConnectionResilienceTests {
    private func registerPricingResponse(_ host: String, body: String, status: Int = 200) {
        ResilienceMockURLProtocol.register(host: host) { request, _, proto, client in
            if host == "developers.openai.com" {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertNil(request.value(forHTTPHeaderField: "X-Pricing-Test"))
                XCTAssertEqual(request.url?.path, "/api/docs/pricing.md")
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: Data(body.utf8))
            client.urlProtocolDidFinishLoading(proto)
        }
    }

    func testOfficialPricingJoinsStandardTextPricesAndPreservesOverrides() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        registerPricingResponse("api.openai.com", body: #"{"data":[{"id":"fixture-pro"},{"id":"unknown"}]}"#)
        registerPricingResponse("developers.openai.com", body: """
        ### Standard pricing data
        | Model | Short context input | Short context output | Short context cached input | Long context input |
        | --- | --- | --- | --- | --- |
        | fixture-pro (<272K context length) | $2.00 | $7.00 | $0.12 | $9.00 |
        ### Batch pricing data
        | Model | Input | Output |
        | fixture-pro | $1.00 | $3.50 |
        """)
        func fetch() async throws -> [ModelSpec] {
            try await LLMTransportRuntime.shared.fetchModels(providerName: "OpenAI", protocolType: .openAIResponses,
                                            baseURL: "https://api.openai.com/v1", apiKey: "fixture",
                                            customHeaders: [CustomHeader(key: "X-Pricing-Test", value: "private")], session: session)
        }
        let live = try await fetch()
        let model = try XCTUnwrap(live.first)
        XCTAssertEqual(model.priceSource, .openAIShortContext)
        XCTAssertEqual(model.inputPricePerMillion, 2)
        XCTAssertEqual(model.outputPricePerMillion, 7)
        XCTAssertEqual(model.cacheReadPricePerMillion, 0.12)
        XCTAssertNil(live.last?.inputPricePerMillion)
        var saved = ModelSpec(id: model.id)
        saved.isStarred = true
        XCTAssertEqual(ProviderModelCatalog.merging(live, with: [saved])[0].inputPricePerMillion, 2)
        saved.inputPricePerMillion = 10
        XCTAssertEqual(ProviderModelCatalog.merging(live, with: [saved])[0].inputPricePerMillion, 10)
        saved.priceSource = .manual
        XCTAssertEqual(ProviderModelCatalog.merging(live, with: [saved])[0].inputPricePerMillion, 10)
        saved.priceSource = .openAIShortContext
        let refreshed = ProviderModelCatalog.merging(live, with: [saved])[0]
        XCTAssertTrue(refreshed.isStarred)
        XCTAssertEqual(refreshed.inputPricePerMillion, 2)
        registerPricingResponse("developers.openai.com", body: "", status: 503)
        let offlinePrices = try await fetch()
        XCTAssertEqual(offlinePrices.map(\.id), live.map(\.id))
        XCTAssertEqual(ProviderModelCatalog.merging(offlinePrices, with: [refreshed])[0], refreshed)
    }

    func testManualLookupReadsPublicRatesWithoutAnAccountKey() async throws {
        registerPricingResponse("developers.openai.com", body: """
        ### Standard pricing data
        | Model | Input | Output | Cached input |
        | paid | $2 | $8 | $0.5 |
        """)
        registerPricingResponse("openrouter.ai", body: #"{"data":[{"id":"free","pricing":{"prompt":"0","completion":"0"}}]}"#)
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let official = try await ProviderPricing.publishedModel(id: "paid", baseURL: "https://api.openai.com/v1", session: session)
        let free = try await ProviderPricing.publishedModel(id: "free", baseURL: "https://openrouter.ai/api/v1", session: session)
        let relay = try await ProviderPricing.publishedModel(id: "paid", baseURL: "https://relay.invalid/v1", session: session)
        XCTAssertEqual(official?.outputPricePerMillion, 8)
        XCTAssertEqual(free?.inputPricePerMillion, 0)
        XCTAssertNil(relay)
        XCTAssertEqual(ResilienceMockURLProtocol.recordedAuthHeaders(for: "openrouter.ai"), [""])
    }

    func testOpenRouterPricingDistinguishesFreeVariableAndMissingRates() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        registerPricingResponse("openrouter.ai", body: """
        {"data":[
          {"id":"paid","pricing":{"prompt":"0.000002","completion":"0.00001","input_cache_read":"0.0000005"}},
          {"id":"free","pricing":{"prompt":"0","completion":"0"}},
          {"id":"openrouter/auto","pricing":{"prompt":"-1","completion":"-1"}},
          {"id":"missing","pricing":{"prompt":true,"completion":"0"}}]}
        """)
        let models = try await OpenAICompatibleAdapter.fetchModels(baseURL: "https://openrouter.ai/api/v1", apiKey: "",
                                                                   customHeaders: [], session: session)
        XCTAssertEqual(models[0].inputPricePerMillion, 2)
        XCTAssertEqual(models[0].outputPricePerMillion, 10)
        XCTAssertEqual(models[0].cacheReadPricePerMillion, 0.5)
        XCTAssertEqual(models[1].inputPricePerMillion, 0)
        XCTAssertEqual(models[2].priceSource, .variableRoute)
        XCTAssertNil(models[2].inputPricePerMillion)
        XCTAssertNil(models[3].priceSource)
    }
}
