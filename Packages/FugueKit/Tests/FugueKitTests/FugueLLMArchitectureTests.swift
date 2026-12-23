import Foundation
import Synchronization
import Testing
@testable import FugueCore
@testable import FugueLLM

private final class ManualWatchdogClock: Clock {
    typealias Instant = ContinuousClock.Instant
    private let instant = Mutex(ContinuousClock.now)
    let sleeps = AsyncStream<Instant>.makeStream()
    let cancelledSleeps = AsyncStream<Void>.makeStream()
    private let ticks = AsyncStream<Void>.makeStream()

    var now: Instant { instant.withLock { $0 } }
    var minimumResolution: Duration { .nanoseconds(1) }

    func advance(by duration: Duration) {
        instant.withLock { $0 = $0.advanced(by: duration) }
        ticks.continuation.yield(())
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        sleeps.continuation.yield(deadline)
        var iterator = ticks.stream.makeAsyncIterator()
        while now < deadline, await iterator.next() != nil {}
        if Task.isCancelled {
            cancelledSleeps.continuation.yield(())
            throw CancellationError()
        }
    }
}

@Suite("FugueLLM Transport & Resilience Architecture")
struct FugueLLMArchitectureTests {
    @Test("Anthropic retains complete UTF-8 scalars at the 512 KiB thinking limit")
    func boundedThinkingPrefix() {
        for (scalar, remaining) in [("中", 1), ("中", 2), ("🌙", 3), ("🌙", 4)] {
            let base = String(repeating: "a", count: 512 * 1024 - remaining)
            let result = AnthropicAdapter.boundedThinkingPrefix(base + scalar + "suffix")
            #expect(result.utf8.count == base.utf8.count + (remaining == 4 ? 4 : 0))
            #expect(result.last == (remaining == 4 ? "🌙" : "a"))
        }
    }


    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.fuguekit.tests.llm.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    // MARK: - 1. GatewayCapabilityCache

    @Test("Oversized tool arguments cannot become a no-argument invocation")
    func oversizedToolArguments() throws {
        let args = ["query": String(repeating: "a", count: 65_536)]
        let gemini: [String: Any] = ["candidates": [["content": ["parts": [["functionCall": ["name": "lookup", "args": args]]]]]]]
        let anthropic: [String: Any] = ["content": [["type": "tool_use", "id": "1", "name": "lookup", "input": args]]]
        let geminiData = try JSONSerialization.data(withJSONObject: gemini)
        let anthropicData = try JSONSerialization.data(withJSONObject: anthropic)
        #expect(throws: LLMError.self) { _ = try GeminiAdapter.parseNonStreamingResponse(geminiData) }
        #expect(throws: LLMError.self) { _ = try AnthropicAdapter.parseNonStreamingResponse(anthropicData) }
    }

    @Test("GatewayCapabilityCache persists negations, expires by TTL, evicts LRU, and supports targeted clear")
    func gatewayCapabilityCacheLifecycle() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = GatewayCapabilityCache(defaults: defaults, ttlSeconds: 60, maxEntries: 2)

        cache.markUnsupported([.streamOptions, .promptCaching], protocolType: .openAICompatible, baseURL: "https://api.example.com/v1/", modelID: "GPT-4o", now: t0)
        #expect(!cache.isUnsupported(.streamOptions, protocolType: .openAICompatible, baseURL: "https://api.example.com/v1",
                                     modelID: "gpt-4o", chatGPTPlan: true, now: t0))
        #expect(cache.isUnsupported(.streamOptions, protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", modelID: "gpt-4o", now: t0.addingTimeInterval(30)))
        #expect(!cache.isUnsupported(.nativeSearch, protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", modelID: "gpt-4o", now: t0.addingTimeInterval(30)))

        // Relaunch with same defaults preserves entries.
        let reloaded = GatewayCapabilityCache(defaults: defaults, ttlSeconds: 60, maxEntries: 2)
        #expect(reloaded.isUnsupported(.promptCaching, protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", modelID: "gpt-4o", now: t0.addingTimeInterval(30)))

        // Exceeding maxEntries (2) evicts oldest updatedAt entry ("gpt-4o").
        reloaded.markUnsupported([.nativeSearch], protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", modelID: "model-b", now: t0.addingTimeInterval(5))
        reloaded.markUnsupported([.storeFlag], protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", modelID: "model-c", now: t0.addingTimeInterval(10))

        #expect(!reloaded.isUnsupported(.streamOptions, protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", modelID: "gpt-4o", now: t0.addingTimeInterval(15)))
        #expect(reloaded.degradedModelCount(protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", modelIDs: ["gpt-4o", "model-b", "model-c"], now: t0.addingTimeInterval(15)) == 2)

        // TTL expiration clears stale entry.
        #expect(!reloaded.isUnsupported(.nativeSearch, protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", modelID: "model-b", now: t0.addingTimeInterval(70)))

        // Targeted clear removes specified model only.
        let cleared = reloaded.clear(protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", modelIDs: ["model-c"])
        #expect(cleared == 1)
        #expect(!reloaded.isUnsupported(.storeFlag, protocolType: .openAICompatible, baseURL: "https://api.example.com/v1", modelID: "model-c", now: t0.addingTimeInterval(15)))
    }

    // MARK: - 2. APIKeyPoolRouter

    @Test("APIKeyPoolRouter rotates keys round-robin, demotes cooled keys, recovers healthy ones, and validates OpenRouter keys")
    func apiKeyPoolRouterRotationCooldownAndOpenRouterValidation() throws {
        let router = APIKeyPoolRouter()
        let baseURL = "https://api.example.com/v1"
        let t0 = ContinuousClock.now

        let first = try router.orderedKeys(from: ["k1", "k2", "k3"], protocolType: .openAICompatible, baseURL: baseURL, now: t0)
        let second = try router.orderedKeys(from: ["k1", "k2", "k3"], protocolType: .openAICompatible, baseURL: baseURL, now: t0)
        #expect(first == ["k1", "k2", "k3"])
        #expect(second == ["k2", "k3", "k1"])

        router.markUnhealthy(key: "k1", protocolType: .openAICompatible, baseURL: baseURL, statusCode: 429, retryAfter: 12, now: t0)
        router.markUnhealthy(key: "k2", protocolType: .openAICompatible, baseURL: baseURL, statusCode: 401, now: t0)
        #expect(router.isCooling(key: "k1", protocolType: .openAICompatible, baseURL: baseURL, now: t0.advanced(by: .seconds(5))))
        #expect(router.coolingKeyCount(keys: ["k1", "k2", "k3"], protocolType: .openAICompatible, baseURL: baseURL, now: t0.advanced(by: .seconds(5))) == 2)

        // Healthy k3 comes first, then shorter cooldown k1, then longer cooldown k2.
        let demoted = try router.orderedKeys(from: ["k1", "k2", "k3"], protocolType: .openAICompatible, baseURL: baseURL, now: t0.advanced(by: .seconds(5)))
        #expect(demoted == ["k3", "k1", "k2"])

        // markHealthy restores immediate eligibility.
        router.markHealthy(key: "k2", protocolType: .openAICompatible, baseURL: baseURL)
        #expect(!router.isCooling(key: "k2", protocolType: .openAICompatible, baseURL: baseURL, now: t0.advanced(by: .seconds(5))))

        // OpenRouter validates sk-or-v1-...64 hex format.
        let validOR = "sk-or-v1-" + String(repeating: "a", count: 64)
        let accepted = try APIKeyPoolRouter.validatedKeys([validOR], baseURL: "https://openrouter.ai/api/v1")
        #expect(accepted == [validOR])

        var rejectedMalformed = false
        do {
            _ = try APIKeyPoolRouter.validatedKeys(["sk-invalid"], baseURL: "https://openrouter.ai/api/v1")
        } catch {
            rejectedMalformed = true
        }
        #expect(rejectedMalformed)
    }

    // MARK: - 3. StreamIdleWatchdog

    @Test("StreamIdleWatchdog fires on inactivity, resets deadline on touch, and cancels cleanly on stop")
    func streamIdleWatchdogBehavior() async throws {
        let clock = ManualWatchdogClock()
        let start = clock.now
        let fired = AsyncStream<Void>.makeStream()
        let active = StreamIdleWatchdog(timeoutSeconds: 10, clock: clock) {
            fired.continuation.yield(())
        }
        defer { active.stop() }
        var sleeps = clock.sleeps.stream.makeAsyncIterator()
        #expect(await sleeps.next() == start.advanced(by: .seconds(10)))
        clock.advance(by: .seconds(4))
        active.touch()
        clock.advance(by: .seconds(6))
        #expect(await sleeps.next() == start.advanced(by: .seconds(14)))
        #expect(!active.didExpire)
        clock.advance(by: .seconds(4))
        var callbacks = fired.stream.makeAsyncIterator()
        #expect(await callbacks.next() != nil)
        #expect(active.didExpire)

        let stopClock = ManualWatchdogClock()
        let stoppedCallback = Mutex(false)
        let stopped = StreamIdleWatchdog(timeoutSeconds: 10, clock: stopClock) {
            stoppedCallback.withLock { $0 = true }
        }
        var stoppedSleeps = stopClock.sleeps.stream.makeAsyncIterator()
        #expect(await stoppedSleeps.next() == stopClock.now.advanced(by: .seconds(10)))
        stopped.stop()
        stopClock.advance(by: .seconds(30))
        var cancelled = stopClock.cancelledSleeps.stream.makeAsyncIterator()
        #expect(await cancelled.next() != nil)
        #expect(!stopped.didExpire)
        #expect(!stoppedCallback.withLock { $0 })
    }

    // MARK: - 4. LLMHTTPPolicy

    @Test("LLMHTTPPolicy enforces redirect origin, Retry-After parsing, header filtering, error redaction, and 400 classification")
    func httpPolicyValidationAndParsing() throws {
        // Redirect checks
        #expect(SameOriginRedirectDelegate.shouldAllowRedirect(
            from: URL(string: "https://api.example.com/v1/chat"),
            to: URL(string: "https://api.example.com:443/v2/chat")
        ))
        #expect(!SameOriginRedirectDelegate.shouldAllowRedirect(
            from: URL(string: "https://api.example.com/v1"),
            to: URL(string: "http://api.example.com/v1")
        ))
        #expect(!SameOriginRedirectDelegate.shouldAllowRedirect(
            from: URL(string: "https://api.example.com/v1"),
            to: URL(string: "https://other.example.com/v1")
        ))
        #expect(!SameOriginRedirectDelegate.shouldAllowRedirect(
            from: URL(string: "https://api.example.com:8443/v1"),
            to: URL(string: "https://api.example.com:9443/v1")
        ))

        #expect(LLMResilienceExecutor.transientRetryDelay(statusCode: 500, retryAfter: nil, message: "temporary") != nil)
        #expect(LLMResilienceExecutor.transientRetryDelay(statusCode: 408, retryAfter: nil, message: "timeout") == nil)
        #expect(LLMResilienceExecutor.transientRetryDelay(statusCode: 504, retryAfter: nil, message: "gateway timeout") == nil)
        #expect(LLMResilienceExecutor.transientRetryDelay(statusCode: 429, retryAfter: 0.2, message: "insufficient_quota") == nil)

        // Retry-After + Request-ID
        let url = try #require(URL(string: "https://api.example.com/v1"))
        let msResp = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["retry-after-ms": "250", "x-request-id": "req-123"]))
        #expect(abs((LLMHTTPPolicy.parseRetryAfter(from: msResp) ?? 0) - 0.25) < 0.001)
        #expect(LLMHTTPPolicy.extractRequestID(from: msResp) == "req-123")

        // Custom headers skip disabled & empty secret headers
        var req = URLRequest(url: url)
        LLMHTTPPolicy.applyCustomHeaders([
            CustomHeader(key: "X-Active", value: "ok", isEnabled: true, isSecret: false),
            CustomHeader(key: "X-Disabled", value: "no", isEnabled: false, isSecret: false),
            CustomHeader(key: "X-Empty-Secret", value: "   ", isEnabled: true, isSecret: true)
        ], to: &req)
        #expect(req.value(forHTTPHeaderField: "X-Active") == "ok")
        #expect(req.value(forHTTPHeaderField: "X-Disabled") == nil)
        #expect(req.value(forHTTPHeaderField: "X-Empty-Secret") == nil)
        req.setValue("Bearer bound", forHTTPHeaderField: "Authorization")
        LLMHTTPPolicy.applyCustomHeaders([
            CustomHeader(key: "authorization", value: "alternate"),
            CustomHeader(key: "Content-Length", value: "4"),
            CustomHeader(key: "invalid name", value: "value"),
            CustomHeader(key: "X-Invalid-Value", value: "first\nsecond")
        ], to: &req)
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer bound")
        #expect(req.value(forHTTPHeaderField: "Content-Length") == nil)
        #expect(req.value(forHTTPHeaderField: "X-Invalid-Value") == nil)

        // Error decoding + secret redaction
        let openAIErr = #"{"error":{"message":"Bad key Bearer sk-secretsecretsecret"}}"#
        let parsed = LLMHTTPPolicy.extractReadableErrorMessage(from: Data(openAIErr.utf8))
        #expect(!parsed.contains("sk-secretsecretsecret"))
        #expect(parsed.contains("[REDACTED]"))

        let pydanticErr = #"{"detail":[{"loc":["body","model"],"msg":"missing field"}]}"#
        #expect(LLMHTTPPolicy.extractReadableErrorMessage(from: Data(pydanticErr.utf8)) == "body.model: missing field")

        // 400 classifiers
        #expect(LLMHTTPPolicy.isUnrecoverable400("model_not_found: bad model"))
        #expect(LLMHTTPPolicy.mentionsNativeSearchIdentifier("unsupported tool: google_search"))
        #expect(LLMHTTPPolicy.isGenericParameterRejection400("extra_forbidden field stream_options"))
    }

    // MARK: - 5. LLMMessagePreprocessor

    @Test("LLMMessagePreprocessor composes escaped docs, heals broken tool history, and hydrates isolated CAS blobs")
    func messagePreprocessorDocumentsToolHistoryAndCAS() throws {
        let casDir = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-llm-cas-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: casDir) }
        let cas = CASBlobStore(rootDirectory: casDir)

        let rawText = "hello </attachment> world"
        let textDigest = try cas.storeText(rawText)

        // composeTextWithDocuments skips binary PDF when includePDFText is false & escapes attributes/end tags.
        let docAtt = MessageAttachment(
            kind: .document,
            fileName: #"bad"name&<test>.txt"#,
            mimeType: "text/plain",
            extractedText: rawText,
            byteSize: rawText.utf8.count
        )
        let pdfAtt = MessageAttachment(
            kind: .document,
            fileName: "paper.pdf",
            mimeType: "application/pdf",
            dataBase64: "AA==",
            extractedText: "pdf body",
            byteSize: 2
        )
        let fallbackDoc = MessageAttachment(
            kind: .document,
            fileName: "empty.bin",
            mimeType: "application/octet-stream",
            byteSize: 1024
        )
        let composed = LLMMessagePreprocessor.composeTextWithDocuments(
            text: "Prompt",
            attachments: [docAtt, pdfAtt, fallbackDoc],
            includePDFText: false
        )
        #expect(composed.contains("bad&quot;name&amp;&lt;test&gt;.txt"))
        #expect(composed.contains("<\\/attachment>"))
        #expect(!composed.contains("pdf body"))
        #expect(composed.contains("empty.bin"))
        #expect(composed.hasSuffix("Prompt"))

        // sanitizeToolHistory drops orphan tool messages, fills missing tool responses, and strips orphaned tool calls.
        let history: [LLMPromptMessage] = [
            LLMPromptMessage(role: .tool, content: "orphan", toolCallID: "orphan-1", toolName: "fn"),
            LLMPromptMessage(role: .assistant, content: "Unanswered", toolCalls: [LLMToolCall(id: "c1", name: "lookup", argumentsJSON: "{}")]),
            LLMPromptMessage(role: .assistant, content: "Partial", toolCalls: [
                LLMToolCall(id: "c2", name: "alpha", argumentsJSON: "{}"),
                LLMToolCall(id: "c3", name: "beta", argumentsJSON: "{}")
            ]),
            LLMPromptMessage(role: .tool, content: "ok-alpha", toolCallID: "c2", toolName: "alpha")
        ]
        let cleaned = LLMMessagePreprocessor.sanitizeToolHistory(history)
        #expect(cleaned.count == 4)
        #expect(cleaned[0].toolCalls.isEmpty)
        #expect(cleaned[1].role == .assistant)
        #expect(cleaned[2].toolCallID == "c2")
        #expect(cleaned[3].toolCallID == "c3")
        #expect(cleaned[3].content.contains("interrupted"))

        // CAS hydration restores extractedText from isolated CASBlobStore.
        let offloaded = MessageAttachment(
            kind: .document,
            fileName: "cas.txt",
            mimeType: "text/plain",
            byteSize: rawText.utf8.count,
            extractedTextDigest: textDigest
        )
        let req = LLMChatRequest(
            providerName: "Mock",
            protocolType: .openAICompatible,
            baseURL: "https://api.example.com/v1",
            apiKey: "k",
            customHeaders: [],
            modelID: "m",
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "hi", attachments: [offloaded])],
            temperature: nil,
            topP: 1.0,
            maxOutputTokens: 64,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )
        let hydrated = LLMMessagePreprocessor.hydrateCASAttachmentsIfNeeded(req, from: cas)
        #expect(hydrated.messages.first?.attachments.first?.extractedText == rawText)
    }

    // MARK: - 6. LLMTransportRuntime Dispatch, Consent Guard, Key Rotation & Registry

    @Test("LLMTransportRuntime enforces consent, injects hydrated requests to adapters, pings, rotates keys on fetchModels, and registers all protocols")
    func transportRuntimeDispatchConsentPingAndKeyRotation() async throws {
        // Default registry covers all 4 protocol types.
        let registry = LLMProtocolAdapterRegistry.defaultAdapters
        #expect(Set(registry.keys) == Set(APIProtocolType.allCases))

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let casDir = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-llm-runtime-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: casDir) }
        let cas = CASBlobStore(rootDirectory: casDir)
        let textDigest = try cas.storeText("Hydrated note")

        let capturedTexts = Mutex<[String?]>([])
        let fetchAttempts = Mutex<[String]>([])
        let adapterInvokedOnDeniedConsent = Mutex(false)

        let mockAdapter = ClosureLLMProtocolAdapter(
            protocolType: .openAICompatible,
            streamChat: { req, _, _, _ in
                if req.modelID == "consent-check" {
                    adapterInvokedOnDeniedConsent.withLock { $0 = true }
                }
                capturedTexts.withLock { $0.append(req.messages.first?.attachments.first?.extractedText) }
                return AsyncThrowingStream<LLMStreamEvent, Error> { (continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation) in
                    continuation.yield(.contentDelta(String(repeating: "A", count: 40)))
                    continuation.yield(.usage(promptTokens: 10, completionTokens: 20))
                    continuation.yield(.providerCost(0.015))
                    continuation.yield(.done)
                    continuation.finish()
                }
            },
            fetchModels: { _, apiKey, _, _ in
                fetchAttempts.withLock { $0.append(apiKey) }
                if apiKey == "k1" {
                    throw LLMError.httpError(429, "rate limited")
                }
                return [ModelSpec(id: "mock-model")]
            }
        )

        let keyRouter = APIKeyPoolRouter()
        let runtime = LLMTransportRuntime(
            casStore: cas,
            capabilityCache: GatewayCapabilityCache(defaults: defaults),
            keyRouter: keyRouter,
            adapters: [.openAICompatible: mockAdapter]
        )

        // 1. Consent denied stops streamChat before adapter dispatch.
        AppCompliance.setAcceptedAIDisclosure(false, defaults: defaults)
        let deniedReq = LLMChatRequest(
            providerName: "Mock",
            protocolType: .openAICompatible,
            baseURL: "https://api.example.com/v1",
            apiKey: "k1",
            customHeaders: [],
            modelID: "consent-check",
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "ping")],
            temperature: nil,
            topP: 1.0,
            maxOutputTokens: 64,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )
        var consentThrew = false
        do {
            for try await _ in runtime.streamChat(deniedReq, consentDefaults: defaults) {}
        } catch {
            consentThrew = true
        }
        #expect(consentThrew)
        #expect(!adapterInvokedOnDeniedConsent.withLock { $0 })

        // 2. Accepted consent + CAS attachment hydrates from injected CASBlobStore before adapter sees request.
        AppCompliance.setAcceptedAIDisclosure(true, defaults: defaults)
        let casAtt = MessageAttachment(kind: .document, fileName: "note.txt", mimeType: "text/plain", byteSize: 13, extractedTextDigest: textDigest)
        let streamReq = LLMChatRequest(
            providerName: "Mock",
            protocolType: .openAICompatible,
            baseURL: "https://api.example.com/v1",
            apiKey: "k1",
            customHeaders: [],
            modelID: "m1",
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "read", attachments: [casAtt])],
            temperature: nil,
            topP: 1.0,
            maxOutputTokens: 64,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )
        var deltas = ""
        for try await event in runtime.streamChat(streamReq, consentDefaults: defaults) {
            if case .contentDelta(let d) = event { deltas += d }
        }
        #expect(deltas.count == 40)
        #expect(capturedTexts.withLock { $0 } == ["Hydrated note"])

        // 3. pingModel stops after >= 32 visible characters and captures TTFT.
        let ping = try await runtime.pingModel(
            providerName: "Mock",
            protocolType: .openAICompatible,
            baseURL: "https://api.example.com/v1",
            apiKey: "k1",
            customHeaders: [],
            modelID: "m1"
        )
        #expect(ping.modelID == "m1")
        #expect(ping.ttftMs >= 0)

        // 4. fetchModels marks k1 unhealthy on 429 and falls back to k2.
        let models = try await runtime.fetchModels(
            providerName: "Mock",
            protocolType: .openAICompatible,
            baseURL: "https://api.example.com/v1",
            apiKey: "k1",
            apiKeys: ["k2"],
            customHeaders: []
        )
        #expect(models.map(\ModelSpec.id) == ["mock-model"])
        #expect(fetchAttempts.withLock { $0 } == ["k1", "k2"])
        #expect(keyRouter.isCooling(key: "k1", protocolType: .openAICompatible, baseURL: "https://api.example.com/v1"))
        #expect(!keyRouter.isCooling(key: "k2", protocolType: .openAICompatible, baseURL: "https://api.example.com/v1"))

        // A key removed while the first catalog request is pending must not be used on retry.
        let stillApproved = Mutex(true)
        let attempts = Mutex<[String]>([])
        let rotatingAdapter = ClosureLLMProtocolAdapter(
            protocolType: .openAICompatible,
            streamChat: { _, _, _, _ in AsyncThrowingStream { $0.finish() } },
            fetchModels: { _, key, _, _ in
                attempts.withLock { $0.append(key) }
                stillApproved.withLock { $0 = false }
                throw LLMError.httpError(429, "fixture")
            }
        )
        let guardedRuntime = LLMTransportRuntime(keyRouter: APIKeyPoolRouter(), adapters: [.openAICompatible: rotatingAdapter])
        do {
            _ = try await guardedRuntime.fetchModels(providerName: "Mock", protocolType: .openAICompatible,
                baseURL: "https://api.example.com/v1", apiKey: "first", apiKeys: ["second"], customHeaders: [],
                validateBeforeSending: { if !stillApproved.withLock({ $0 }) { throw AppCompliance.RequestChanged() } })
            Issue.record("Revoked catalog retry was accepted")
        } catch is AppCompliance.RequestChanged { }
        #expect(attempts.withLock { $0 } == ["first"])
    }

    @Test("Protocol and realtime adapters redact echoed secrets and bound tool calls")
    func adaptersRedactSecretsAndBoundToolCalls() throws {
        let secret = "sk-1234567890abcdefghijklmnop"
        let errorPayload = Data(#"{"error":{"message":"Rejected token sk-1234567890abcdefghijklmnop"}}"#.utf8)

        do {
            _ = try AnthropicAdapter.parseNonStreamingResponse(errorPayload)
            Issue.record("Expected Anthropic error")
        } catch let LLMError.apiError(message) {
            #expect(!message.contains(secret))
        }

        do {
            _ = try OpenAIResponsesAdapter.parseNonStreamingResponse(errorPayload)
            Issue.record("Expected Responses error")
        } catch let LLMError.apiError(message) {
            #expect(!message.contains(secret))
        }

        var state = OpenAIResponsesAdapter.StreamParserState()
        do {
            _ = try OpenAIResponsesAdapter.parseSSEEventObject(["type": "error", "message": "Bearer \(secret)"], state: &state)
            Issue.record("Expected SSE error")
        } catch let LLMError.apiError(message) {
            #expect(!message.contains(secret))
        }

        var oaiRT = OpenAIRealtimeVoiceAdapter()
        let oaiEvents = oaiRT.decodeServerFrame(["error": ["message": "Bad key \(secret)"]], rates: nil)
        if case .serverError(_, _, let msg)? = oaiEvents.first {
            #expect(!msg.contains(secret))
        } else {
            Issue.record("Expected OpenAI realtime serverError")
        }

        var gemRT = GeminiLiveVoiceAdapter()
        let gemEvents = gemRT.decodeServerFrame(["error": ["message": "Bad key \(secret)"]], rates: nil)
        if case .serverError(_, _, let msg)? = gemEvents.first {
            #expect(!msg.contains(secret))
        } else {
            Issue.record("Expected Gemini realtime serverError")
        }

        // Responses streaming rejects > 64 active function calls and cleans up emitted calls.
        var toolState = OpenAIResponsesAdapter.StreamParserState()
        for idx in 0..<64 {
            _ = try OpenAIResponsesAdapter.parseSSEEventObject([
                "type": "response.output_item.added",
                "item": ["type": "function_call", "id": "item_\(idx)", "call_id": "call_\(idx)", "name": "fn", "arguments": "{}"]
            ], state: &toolState)
        }
        #expect(throws: LLMError.self) {
            _ = try OpenAIResponsesAdapter.parseSSEEventObject([
                "type": "response.output_item.added",
                "item": ["type": "function_call", "id": "item_overflow", "call_id": "call_overflow", "name": "fn", "arguments": "{}"]
            ], state: &toolState)
        }
        _ = try OpenAIResponsesAdapter.parseSSEEventObject([
            "type": "response.function_call_arguments.done",
            "item_id": "item_0",
            "arguments": "{}"
        ], state: &toolState)
        #expect(toolState.activeFunctionCalls["item_0"] == nil)

        var idOverflowState = OpenAIResponsesAdapter.StreamParserState()
        #expect(throws: LLMError.self) {
            _ = try OpenAIResponsesAdapter.parseSSEEventObject([
                "type": "response.output_item.added",
                "item": ["type": "function_call", "id": String(repeating: "x", count: 300), "call_id": "c1", "name": "fn", "arguments": "{}"]
            ], state: &idOverflowState)
        }
    }
}
