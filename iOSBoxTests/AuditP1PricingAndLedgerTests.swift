import Foundation
import os
import SwiftData
import Testing
@testable import iOSBox

@Suite("Audit P1 Pricing, Multi-Currency Ledger & Templates")
@MainActor
struct AuditP1PricingAndLedgerTests {

    @Test("Multi-currency ledger summary surfaces dominant USD spend instead of masking it behind tiny CNY")
    func multiCurrencySummaryPrioritizesDominantSpend() {
        var cnySpec = ModelSpec(id: "deepseek-chat", displayName: "DeepSeek V3")
        cnySpec.inputPricePerMillion = 1.0
        cnySpec.outputPricePerMillion = 1.0
        cnySpec.priceCurrency = "CNY"

        var usdSpec = ModelSpec(id: "claude-opus-4-20250514", displayName: "Claude Opus 4")
        usdSpec.inputPricePerMillion = 50.0
        usdSpec.outputPricePerMillion = 50.0
        usdSpec.priceCurrency = "USD"

        let cnyTarget = ResolvedModelTarget(
            providerID: UUID(),
            providerName: "DeepSeek",
            protocolType: .openAICompatible,
            modelID: cnySpec.id,
            modelDisplayName: cnySpec.displayName,
            accentHex: "#4D6BFE",
            supportsVision: false,
            supportsReasoning: false
        )
        let usdTarget = ResolvedModelTarget(
            providerID: UUID(),
            providerName: "Anthropic",
            protocolType: .anthropic,
            modelID: usdSpec.id,
            modelDisplayName: usdSpec.displayName,
            accentHex: "#D97757",
            supportsVision: true,
            supportsReasoning: true
        )

        let cnyRecord = RequestRecord(
            target: cnyTarget,
            spec: cnySpec,
            conversationID: UUID(),
            messageID: UUID(),
            kind: .answer
        )
        cnyRecord.promptTokens = 5_000
        cnyRecord.completionTokens = 5_000
        cnyRecord.finish(.succeeded, elapsedMs: 200)

        let usdRecord = RequestRecord(
            target: usdTarget,
            spec: usdSpec,
            conversationID: UUID(),
            messageID: UUID(),
            kind: .answer
        )
        usdRecord.promptTokens = 500_000
        usdRecord.completionTokens = 500_000
        usdRecord.finish(.succeeded, elapsedMs: 800)

        let records = [cnyRecord, usdRecord]
        let totals = RequestLedger.costs(records)
        #expect(abs((totals["CNY"] ?? 0) - 0.01) < 1e-6)
        #expect(abs((totals["USD"] ?? 0) - 50.0) < 1e-6)

        let ordered = RequestLedger.sortedCurrencies(totals)
        #expect(ordered == ["USD", "CNY"])

        let overview = RequestLedger.costOverviewText(
            totals: totals,
            modelRecords: records,
            requestCount: records.count
        )
        let expectedUSD = RequestLedger.costText(50.0, currency: "USD")
        let expectedCNY = RequestLedger.costText(0.01, currency: "CNY")
        #expect(overview == "\(expectedUSD) + \(expectedCNY)")
        #expect(overview.hasPrefix(expectedUSD))

        // Three currencies: top two by USD-equivalent shown first, remaining summarized with +1
        let threeTotals = ["CNY": 0.01, "EUR": 10.0, "USD": 50.0]
        let threeOverview = RequestLedger.costOverviewText(
            totals: threeTotals,
            modelRecords: records,
            requestCount: 3
        )
        let expectedEUR = RequestLedger.costText(10.0, currency: "EUR")
        #expect(threeOverview == "\(expectedUSD) + \(expectedEUR) +1")

        // Single currency preserves exact legacy formatting
        let singleOverview = RequestLedger.costOverviewText(
            totals: ["USD": 50.0],
            modelRecords: [usdRecord],
            requestCount: 1
        )
        #expect(singleOverview == expectedUSD)
    }

    @Test("RequestRecord cache savings deducts cache-write surcharge and clamps net loss to nil")
    func cacheSavingsDeductsCacheWriteSurcharge() throws {
        var claudeSpec = ModelSpec(id: "claude-sonnet-4-20250514", displayName: "Claude Sonnet 4")
        let preset = try #require(ModelPricingCatalog.match(modelID: claudeSpec.id))
        ModelPricingCatalog.apply(preset, to: &claudeSpec)

        let target = ResolvedModelTarget(
            providerID: UUID(),
            providerName: "Anthropic",
            protocolType: .anthropic,
            modelID: claudeSpec.id,
            modelDisplayName: claudeSpec.displayName,
            accentHex: "#D97757",
            supportsVision: true,
            supportsReasoning: true
        )

        // 100k input: 80k cache read ($0.30/M vs $3.00/M -> +$0.216) + 10k cache write ($3.75/M vs $3.00/M -> -$0.0075)
        // Net savings = $0.216 - $0.0075 = $0.2085 (uncached $0.33 - actual $0.1215 = $0.2085)
        let record = RequestRecord(
            target: target,
            spec: claudeSpec,
            conversationID: UUID(),
            messageID: UUID(),
            kind: .answer
        )
        record.promptTokens = 100_000
        record.cachedTokens = 80_000
        record.cacheWriteTokens = 10_000
        record.completionTokens = 2_000
        record.finish(.succeeded, elapsedMs: 600)

        let cost = try #require(record.estimatedCost)
        let savings = try #require(record.estimatedCacheSavings)
        #expect(abs(cost - 0.1215) < 1e-6)
        #expect(abs(savings - 0.2085) < 1e-6)

        // Ledger aggregation uses net cache savings
        let ledgerSavings = RequestLedger.cacheSavings([record])
        #expect(abs((ledgerSavings["USD"] ?? 0) - 0.2085) < 1e-6)

        // When cache-write surcharge exceeds cache-read discount, net savings is non-positive (nil)
        let writeHeavy = RequestRecord(
            target: target,
            spec: claudeSpec,
            conversationID: UUID(),
            messageID: UUID(),
            kind: .answer
        )
        writeHeavy.promptTokens = 100_000
        writeHeavy.cachedTokens = 5_000       // gross read savings: 5k * $2.70/M = $0.0135
        writeHeavy.cacheWriteTokens = 80_000  // write surcharge: 80k * $0.75/M = $0.0600
        writeHeavy.completionTokens = 1_000
        writeHeavy.finish(.succeeded, elapsedMs: 500)
        #expect(writeHeavy.estimatedCacheSavings == nil)
        #expect(RequestLedger.cacheSavings([writeHeavy]).isEmpty)
    }

    @Test("ModelPricingCatalog matches Flash-Lite, Gemini 2.0 Flash, modern Opus 4.5-4.7, and USD router DeepSeek rates")
    func catalogPrefixOrderingAndAggregatorCurrency() throws {
        // Gemini 2.5 Flash-Lite and Gemini 2.0 Flash must not be billed 6x higher at Gemini 2.5 Flash rates
        let flashLite = try #require(ModelPricingCatalog.match(modelID: "gemini-2.5-flash-lite"))
        #expect(flashLite.currency == "USD")
        #expect(abs(flashLite.inputPerMillion - 0.10) < 1e-6)
        #expect(abs(flashLite.outputPerMillion - 0.40) < 1e-6)

        let gemini20Flash = try #require(ModelPricingCatalog.match(modelID: "gemini-2.0-flash"))
        #expect(gemini20Flash.currency == "USD")
        #expect(abs(gemini20Flash.inputPerMillion - 0.10) < 1e-6)
        #expect(abs(gemini20Flash.outputPerMillion - 0.40) < 1e-6)

        let gemini25Flash = try #require(ModelPricingCatalog.match(modelID: "gemini-2.5-flash"))
        #expect(abs(gemini25Flash.inputPerMillion - 0.30) < 1e-6)
        #expect(abs(gemini25Flash.outputPerMillion - 2.50) < 1e-6)

        // Modern Claude Opus 4.5 / 4.6 / 4.7 ($5 / $25) must match before legacy Opus 4 ($15 / $75)
        for modernOpus in ["claude-opus-4-7", "claude-opus-4-6", "claude-opus-4-5-20251101", "anthropic/claude-opus-4.6"] {
            let matched = try #require(ModelPricingCatalog.match(modelID: modernOpus))
            #expect(matched.currency == "USD")
            #expect(abs(matched.inputPerMillion - 5.0) < 1e-6)
            #expect(abs(matched.outputPerMillion - 25.0) < 1e-6)
        }

        let legacyOpus = try #require(ModelPricingCatalog.match(modelID: "claude-opus-4-20250514"))
        #expect(abs(legacyOpus.inputPerMillion - 15.0) < 1e-6)
        #expect(abs(legacyOpus.outputPerMillion - 75.0) < 1e-6)

        // USD aggregators (OpenRouter, Together, Fireworks, Groq, DeepInfra) bill DeepSeek in USD
        let routerV3 = try #require(ModelPricingCatalog.match(
            modelID: "deepseek/deepseek-chat",
            baseURL: "https://openrouter.ai/api/v1"
        ))
        #expect(routerV3.currency == "USD")
        #expect(abs(routerV3.inputPerMillion - 0.27) < 1e-6)
        #expect(abs(routerV3.outputPerMillion - 1.10) < 1e-6)

        let routerR1 = try #require(ModelPricingCatalog.match(
            modelID: "deepseek/deepseek-r1",
            baseURL: "https://openrouter.ai/api/v1"
        ))
        #expect(routerR1.currency == "USD")
        #expect(abs(routerR1.inputPerMillion - 0.55) < 1e-6)
        #expect(abs(routerR1.outputPerMillion - 2.19) < 1e-6)

        // Official DeepSeek endpoint and nil baseURL preserve CNY rates
        let officialR1 = try #require(ModelPricingCatalog.match(
            modelID: "deepseek-reasoner",
            baseURL: "https://api.deepseek.com/v1"
        ))
        #expect(officialR1.currency == "CNY")
        #expect(abs(officialR1.inputPerMillion - 4.0) < 1e-6)
        #expect(abs(officialR1.outputPerMillion - 16.0) < 1e-6)

        let defaultV3 = try #require(ModelPricingCatalog.match(modelID: "deepseek-chat"))
        #expect(defaultV3.currency == "CNY")
        #expect(abs(defaultV3.inputPerMillion - 2.0) < 1e-6)
        #expect(abs(defaultV3.outputPerMillion - 8.0) < 1e-6)
    }

    @Test("OpenAI Responses template matches current OpenAI flagship models")
    func openAIResponsesTemplateAlignedWithFlagships() throws {
        let openAITemplate = try #require(ProviderTemplate.catalog.first { $0.id == "openai" })
        let responsesTemplate = ProviderTemplate.openAIResponses

        #expect(responsesTemplate.suggestedModels.map(\.id) == openAITemplate.suggestedModels.map(\.id))
        #expect(responsesTemplate.suggestedModels.map(\.id) == ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6-luna"])
    }
}

@Suite("API Consumption Accounting & Optimization Fixes", .serialized)
@MainActor
struct APIConsumptionAuditFixesTests {

    private func makeMemoryContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: config)
    }

    @Test("PracticeMeter falls back to base rate when cacheRead is unset and supports character-based TTS cost")
    func practiceMeterFallbackAndCharacterTTSCost() throws {
        var realtimeSpec = ModelSpec(id: "gpt-realtime", displayName: "Realtime")
        realtimeSpec.inputPricePerMillion = 4.0
        realtimeSpec.outputPricePerMillion = 16.0
        realtimeSpec.audioRates = PracticeAudioRates(input: 32.0, output: 64.0, cachedInput: nil)
        realtimeSpec.priceCurrency = "USD"

        let target = ResolvedModelTarget(
            providerID: UUID(),
            providerName: "OpenAI",
            protocolType: .openAIResponses,
            modelID: realtimeSpec.id,
            modelDisplayName: realtimeSpec.displayName,
            accentHex: "#3F6EF6",
            supportsVision: false,
            supportsReasoning: false
        )
        let record = RequestRecord(target: target, spec: realtimeSpec, conversationID: UUID(), messageID: UUID(), kind: .practiceVoice)
        let meter = PracticeMeter(
            usage: [
                "input_tokens": 1000,
                "output_tokens": 500,
                "input_token_details": [
                    "audio_tokens": 400,
                    "cached_tokens": 300,
                    "cached_tokens_details": ["audio_tokens": 100]
                ],
                "output_token_details": ["audio_tokens": 250]
            ],
            kind: .practiceVoice,
            rates: realtimeSpec.audioRates
        )
        let db = try makeMemoryContainer()
        db.mainContext.insert(record)
        db.mainContext.insert(try PracticeMeterRecord(requestID: record.id, meter: meter))
        record.promptTokens = meter.input
        record.completionTokens = meter.output
        record.cachedTokens = meter.cached
        record.finish(.succeeded, elapsedMs: 500)
        try db.mainContext.save()

        // audioIn: 300*32 + 100*32 = 12800; textIn: 400*4 + 200*4 = 2400; audioOut: 250*64 = 16000; textOut: 250*16 = 4000 -> 35200 / 1e6
        let cost = try #require(record.estimatedCost)
        #expect(abs(cost - 0.0352) < 1e-9)

        // Character-based TTS metering & historical audio backfill
        let ttsContainer = try makeMemoryContainer()
        let ttsProvider = ProviderConfig(name: "OpenAI", protocolType: .openAICompatible, baseURL: "https://api.openai.com/v1")
        ttsContainer.mainContext.insert(ttsProvider)
        try ttsContainer.mainContext.save()

        let ttsRecord = try #require(AudioTranscriptionService.recordAudioLedgerEntry(
            baseURL: "https://api.openai.com/v1",
            modelID: "tts-1",
            isSpeechSynthesis: true,
            status: .succeeded,
            httpStatus: 200,
            elapsedMs: 180,
            characterCount: 2_000,
            context: ttsContainer.mainContext
        ))
        #expect(ttsRecord.kind == .speechSynthesis)
        #expect(ttsRecord.estimatedCost == nil)

        var ttsSpec = ModelSpec(id: "tts-1")
        let ttsPreset = try #require(ModelPricingCatalog.match(modelID: "tts-1", baseURL: ttsProvider.baseURL))
        ModelPricingCatalog.apply(ttsPreset, to: &ttsSpec)
        let backfilled = RequestLedger.backfillUnpricedRecords(
            in: [ttsRecord],
            providerID: ttsProvider.id,
            modelID: "tts-1",
            spec: ttsSpec
        )
        #expect(backfilled == 1)
        #expect(abs((ttsRecord.estimatedCost ?? 0) - 0.03) < 1e-9)
    }

    @Test("OpenAICompatibleAdapter parses cache_write_tokens, usage.cost, and injects OpenRouter Anthropic cache_control")
    func openAICompatibleCacheWriteCostAndRouterCaching() async throws {
        var claudeSpec = ModelSpec(id: "anthropic/claude-sonnet-4-5")
        claudeSpec.inputPricePerMillion = 3.0
        claudeSpec.outputPricePerMillion = 15.0
        claudeSpec.cacheReadPricePerMillion = 0.3
        claudeSpec.cacheWritePricePerMillion = 3.75
        claudeSpec.priceCurrency = "USD"

        var req = LLMChatRequest(
            providerName: "OpenRouter",
            protocolType: .openAICompatible,
            baseURL: "https://openrouter.ai/api/v1",
            apiKey: "sk-or-v1-test",
            customHeaders: [],
            modelID: claudeSpec.id,
            supportsReasoning: true,
            systemPrompt: "Static system prompt",
            messages: [
                LLMPromptMessage(role: .user, content: "First question"),
                LLMPromptMessage(role: .assistant, content: "First answer"),
                LLMPromptMessage(role: .user, content: "Follow up")
            ],
            temperature: 0.7,
            topP: 1.0,
            maxOutputTokens: 1024,
            enableThinking: false,
            thinkingBudgetTokens: 1024,
            enablePromptCaching: true
        )
        let body = OpenAICompatibleAdapter.buildRequestBody(req)
        let wireMsgs = try #require(body["messages"] as? [[String: Any]])
        let systemParts = try #require(wireMsgs.first?["content"] as? [[String: Any]])
        #expect((systemParts.first?["cache_control"] as? [String: String])?["type"] == "ephemeral")
        let lastParts = try #require(wireMsgs.last?["content"] as? [[String: Any]])
        #expect((lastParts.last?["cache_control"] as? [String: String])?["type"] == "ephemeral")

        // Also check non-Anthropic OpenRouter model does NOT get cache_control
        req = LLMChatRequest(
            providerName: "OpenRouter",
            protocolType: .openAICompatible,
            baseURL: "https://openrouter.ai/api/v1",
            apiKey: "sk-or-v1-test",
            customHeaders: [],
            modelID: "openai/gpt-4o",
            supportsReasoning: false,
            systemPrompt: "Sys",
            messages: [LLMPromptMessage(role: .user, content: "Hi")],
            temperature: 0.7,
            topP: 1.0,
            maxOutputTokens: nil,
            enableThinking: false,
            thinkingBudgetTokens: 1024,
            enablePromptCaching: true
        )
        let nonClaudeBody = OpenAICompatibleAdapter.buildRequestBody(req)
        let nonClaudeMsgs = try #require(nonClaudeBody["messages"] as? [[String: Any]])
        #expect(nonClaudeMsgs.first?["content"] as? String == "Sys")
    }

    @Test("AnthropicAdapter yields message_start usage immediately and preserves billed tokens on cancellation")
    func anthropicImmediateUsagePreservedOnCancel() async throws {
        let host = "ant-cancel-\(UUID().uuidString.lowercased()).invalid"
        final class Proto: URLProtocol {
            nonisolated(unsafe) static var targetHost = ""
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let client, let url = request.url else { return }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
                client.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                let sse = """
                data: {"type":"message_start","message":{"usage":{"input_tokens":100,"cache_read_input_tokens":50,"cache_creation_input_tokens":20,"output_tokens":1}}}

                data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Partial"}}

                data: {"type":"message_delta","delta":{"stop_reason":null},"usage":{"output_tokens":42}}


                """
                // Stream ends abruptly without message_stop (simulated drop/interrupt)
                client.urlProtocol(self, didLoad: Data(sse.utf8))
                client.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }
        Proto.targetHost = host
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Proto.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        let target = ResolvedModelTarget(
            providerID: UUID(),
            providerName: "Anthropic",
            protocolType: .anthropic,
            modelID: "claude-sonnet-4-5",
            modelDisplayName: "Claude Sonnet 4.5",
            accentHex: "#D97757",
            supportsVision: true,
            supportsReasoning: true
        )
        var spec = ModelSpec(id: target.modelID)
        let preset = try #require(ModelPricingCatalog.match(modelID: spec.id, baseURL: "https://api.anthropic.com/v1"))
        ModelPricingCatalog.apply(preset, to: &spec)

        let record = RequestRecord(target: target, spec: spec, conversationID: UUID(), messageID: UUID(), kind: .answer)
        let db = try makeMemoryContainer()
        db.mainContext.insert(record)

        let req = LLMChatRequest(
            providerName: "Anthropic",
            protocolType: .anthropic,
            baseURL: "https://\(host)/v1",
            apiKey: "sk-ant",
            customHeaders: [],
            modelID: target.modelID,
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "Hi")],
            temperature: nil,
            topP: 1.0,
            maxOutputTokens: 512,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )
        do {
            for try await ev in AnthropicAdapter.streamChat(req, session: session) {
                record.observe(ev, elapsedMs: 50)
            }
        } catch {
            record.finish(.interrupted, elapsedMs: 50)
        }
        #expect(record.promptTokens == 170)
        #expect(record.cachedTokens == 50)
        #expect(record.cacheWriteTokens == 20)
        #expect(record.completionTokens == 42)
        #expect(record.estimatedCost != nil)
    }

    @Test("Smart title lifts maxOutputTokens for reasoning models and utility model setting routes background tasks")
    func smartTitleReasoningBudgetAndUtilityModelRouting() async throws {
        let db = try makeMemoryContainer()
        let ctx = db.mainContext
        let heavySpec = ModelSpec(id: "deepseek-reasoner", supportsVision: false, supportsReasoning: true)
        let cheapSpec = ModelSpec(id: "gpt-4o-mini", supportsVision: false, supportsReasoning: false)
        let provider = ProviderConfig(
            name: "Router",
            protocolType: .openAICompatible,
            baseURL: "https://openrouter.ai/api/v1",
            models: [heavySpec, cheapSpec],
            customHeaders: [CustomHeader(key: "Authorization", value: "Bearer sk-test")]
        )
        ctx.insert(provider)

        let heavyTarget = provider.makeTarget(for: heavySpec)
        let cheapTarget = provider.makeTarget(for: cheapSpec)
        let chat = Conversation(primaryTarget: heavyTarget)
        ctx.insert(chat)
        let u = ChatMessage(role: .user, content: "Explain quantum tunneling", sortIndex: 0)
        let a = ChatMessage(role: .assistant, content: "Particles cross barriers.", sortIndex: 1)
        ctx.insert(u)
        ctx.insert(a)
        u.conversation = chat
        a.conversation = chat
        try ctx.save()

        let previousUtility = AppPreferences.shared.defaultUtilityTargetID
        defer { AppPreferences.shared.defaultUtilityTargetID = previousUtility }

        // Without utility override: heavy reasoning model gets raised output budget (>= 1024)
        AppPreferences.shared.defaultUtilityTargetID = nil
        let capturedWithoutUtility = OSAllocatedUnfairLock(initialState: [LLMChatRequest]())
        let engineA = ChatEngine { req in
            capturedWithoutUtility.withLock { $0.append(req) }
            return AsyncThrowingStream { cont in
                cont.yield(.contentDelta("Quantum Tunneling"))
                cont.yield(.usage(promptTokens: 20, completionTokens: 10))
                cont.yield(.done)
                cont.finish()
            }
        }
        _ = await engineA.generateSmartTitle(for: chat, providers: [provider], context: ctx)
        let heavyReq = try #require(capturedWithoutUtility.withLock { $0.first })
        #expect(heavyReq.modelID == "deepseek-reasoner")
        #expect(heavyReq.supportsReasoning == true)
        #expect((heavyReq.maxOutputTokens ?? 0) >= 1024)

        // With utility override: title routes to cheap non-reasoning model cleanly
        AppPreferences.shared.defaultUtilityTargetID = cheapTarget.id
        let capturedWithUtility = OSAllocatedUnfairLock(initialState: [LLMChatRequest]())
        let engineB = ChatEngine { req in
            capturedWithUtility.withLock { $0.append(req) }
            return AsyncThrowingStream { cont in
                cont.yield(.contentDelta("Tunneling"))
                cont.yield(.usage(promptTokens: 20, completionTokens: 2))
                cont.yield(.done)
                cont.finish()
            }
        }
        _ = await engineB.generateSmartTitle(for: chat, providers: [provider], context: ctx)
        let cheapReq = try #require(capturedWithUtility.withLock { $0.first })
        #expect(cheapReq.modelID == "gpt-4o-mini")
        #expect(cheapReq.supportsReasoning == false)
        #expect(cheapReq.maxOutputTokens == 48)
    }

    @Test("OpenAI pricing table parses long-context rates and applies threshold above 272k tokens")
    func openAILongContextTieredPricing() throws {
        let md = """
        ### Standard pricing data
        | Model | Short context input | Short context cached input | Short context output | Long context input | Long context cached input | Long context output |
        | --- | --- | --- | --- | --- | --- | --- |
        | gpt-5.4 | $2.50 | $0.25 | $15.00 | $5.00 | $0.50 | $30.00 |
        """
        let table = ProviderPricing.openAIStandardTable(md)
        let pricing = try #require(table["gpt-5.4"])
        #expect(pricing.source == .openAIShortContext)
        #expect(pricing.longContextInput == 5.0)
        #expect(pricing.longContextOutput == 30.0)
        var spec = ModelSpec(id: "gpt-5.4")
        pricing.apply(to: &spec)

        let target = ResolvedModelTarget(providerID: UUID(), providerName: "OpenAI", protocolType: .openAIResponses, modelID: "gpt-5.4", modelDisplayName: "GPT-5.4", accentHex: "#3F6EF6", supportsVision: true, supportsReasoning: true)
        let shortRec = RequestRecord(target: target, spec: spec, conversationID: UUID(), messageID: UUID(), kind: .answer)
        shortRec.promptTokens = 100_000
        shortRec.completionTokens = 10_000
        shortRec.finish(.succeeded, elapsedMs: 100)
        #expect(abs((shortRec.estimatedCost ?? 0) - 0.40) < 1e-6)

        let longRec = RequestRecord(target: target, spec: spec, conversationID: UUID(), messageID: UUID(), kind: .answer)
        longRec.promptTokens = 300_000
        longRec.completionTokens = 10_000
        longRec.finish(.succeeded, elapsedMs: 200)
        // 300k * $5/M + 10k * $30/M = $1.5 + $0.3 = $1.8
        #expect(abs((longRec.estimatedCost ?? 0) - 1.80) < 1e-6)
    }

    @Test("Gemini toolUsePromptTokenCount and OpenRouter cache_write + usage.cost are preserved in RequestRecord")
    func adapterToolPromptCacheWriteAndProviderCost() async throws {
        // 1. Gemini toolUsePromptTokenCount
        final class GeminiProto: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let client, let url = request.url else { return }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
                client.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                let sse = """
                data: {"candidates":[{"content":{"parts":[{"text":"OK"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":120,"toolUsePromptTokenCount":35,"candidatesTokenCount":40,"thoughtsTokenCount":15}}


                """
                client.urlProtocol(self, didLoad: Data(sse.utf8))
                client.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let gemCfg = URLSessionConfiguration.ephemeral
        gemCfg.protocolClasses = [GeminiProto.self]
        let gemSession = URLSession(configuration: gemCfg)
        defer { gemSession.invalidateAndCancel() }

        let gemTarget = ResolvedModelTarget(
            providerID: UUID(),
            providerName: "Gemini",
            protocolType: .gemini,
            modelID: "gemini-2.5-flash",
            modelDisplayName: "Gemini 2.5 Flash",
            accentHex: "#4285F4",
            supportsVision: true,
            supportsReasoning: true
        )
        let gemRecord = RequestRecord(target: gemTarget, spec: ModelSpec(id: gemTarget.modelID), conversationID: UUID(), messageID: UUID(), kind: .answer)
        let gemReq = LLMChatRequest(
            providerName: "Gemini",
            protocolType: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            apiKey: "gem-test",
            customHeaders: [],
            modelID: gemTarget.modelID,
            supportsReasoning: true,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "Check weather")],
            temperature: nil,
            topP: 1.0,
            maxOutputTokens: 256,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )
        for try await ev in GeminiAdapter.streamChat(gemReq, session: gemSession) {
            gemRecord.observe(ev, elapsedMs: 30)
        }
        #expect(gemRecord.promptTokens == 155)
        #expect(gemRecord.completionTokens == 55)

        // 2. OpenRouter cache_write_tokens (when cached_tokens == 0) and usage.cost on variableRoute model
        final class RouterProto: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let client, let url = request.url else { return }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
                client.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                let sse = """
                data: {"choices":[{"delta":{"content":"Done"},"finish_reason":"stop"}],"usage":{"prompt_tokens":200,"completion_tokens":50,"prompt_tokens_details":{"cached_tokens":0,"cache_write_tokens":150},"cost":0.01234}}

                data: [DONE]


                """
                client.urlProtocol(self, didLoad: Data(sse.utf8))
                client.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let routerCfg = URLSessionConfiguration.ephemeral
        routerCfg.protocolClasses = [RouterProto.self]
        let routerSession = URLSession(configuration: routerCfg)
        defer { routerSession.invalidateAndCancel() }

        var routerSpec = ModelSpec(id: "openrouter/auto")
        routerSpec.priceSource = .variableRoute
        let routerTarget = ResolvedModelTarget(
            providerID: UUID(),
            providerName: "OpenRouter",
            protocolType: .openAICompatible,
            modelID: routerSpec.id,
            modelDisplayName: "Auto Router",
            accentHex: "#6467F2",
            supportsVision: false,
            supportsReasoning: false
        )
        let db = try makeMemoryContainer()
        let routerRecord = RequestRecord(target: routerTarget, spec: routerSpec, conversationID: UUID(), messageID: UUID(), kind: .answer)
        db.mainContext.insert(routerRecord)

        let routerReq = LLMChatRequest(
            providerName: "OpenRouter",
            protocolType: .openAICompatible,
            baseURL: "https://openrouter.ai/api/v1",
            apiKey: "sk-or-v1-\(String(repeating: "a", count: 64))",
            customHeaders: [],
            modelID: routerSpec.id,
            supportsReasoning: false,
            systemPrompt: "",
            messages: [LLMPromptMessage(role: .user, content: "Hi")],
            temperature: nil,
            topP: 1.0,
            maxOutputTokens: 256,
            enableThinking: false,
            thinkingBudgetTokens: 1024
        )
        for try await ev in OpenAICompatibleAdapter.streamChat(routerReq, session: routerSession) {
            routerRecord.observe(ev, elapsedMs: 40)
        }
        routerRecord.finish(.succeeded, elapsedMs: 40)
        #expect(routerRecord.cachedTokens == nil)
        #expect(routerRecord.cacheWriteTokens == 150)
        #expect(abs((routerRecord.estimatedCost ?? 0) - 0.01234) < 1e-9)
    }

    @Test("Standalone LiveVoiceSession records unpriced OpenAI/Gemini turns and backfills audio presets cleanly")
    func standaloneLiveVoiceMeteringAndPresetBackfill() throws {
        let db = try makeMemoryContainer()
        let ctx = db.mainContext
        let conversationID = UUID()

        // 1. OpenAI standalone realtime call before pricing preset is applied
        let openAIProvider = ProviderConfig(
            name: "OpenAI",
            protocolType: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            models: [ModelSpec(id: "gpt-realtime")]
        )
        ctx.insert(openAIProvider)
        try ctx.save()

        let session = LiveVoiceSession()
        session.configureStandaloneMetering(provider: openAIProvider, modelID: "gpt-realtime", conversationID: conversationID)
        session.meterStandaloneRealtime("resp_1", kind: .practiceVoice)
        session.meterStandaloneRealtime(
            "resp_1",
            kind: .practiceVoice,
            usage: [
                "input_tokens": 500,
                "output_tokens": 200,
                "input_token_details": ["audio_tokens": 400],
                "output_token_details": ["audio_tokens": 150]
            ],
            status: .succeeded
        )

        let records = try ctx.fetch(FetchDescriptor<RequestRecord>())
        let openAIRecord = try #require(records.first { $0.modelID == "gpt-realtime" })
        #expect(openAIRecord.conversationID == conversationID)
        #expect(openAIRecord.promptTokens == 500)
        #expect(openAIRecord.completionTokens == 200)
        #expect(openAIRecord.practiceMeter != nil)
        #expect(openAIRecord.estimatedCost == nil)

        var pricedRealtimeSpec = ModelSpec(id: "gpt-realtime")
        let realtimePreset = try #require(ModelPricingCatalog.match(modelID: "gpt-realtime", baseURL: openAIProvider.baseURL))
        ModelPricingCatalog.apply(realtimePreset, to: &pricedRealtimeSpec)
        let updatedCount = RequestLedger.backfillUnpricedRecords(
            in: [openAIRecord],
            providerID: openAIProvider.id,
            modelID: "gpt-realtime",
            spec: pricedRealtimeSpec
        )
        #expect(updatedCount == 1)
        #expect((openAIRecord.estimatedCost ?? 0) > 0)

        // 2. Gemini Live standalone metering deduplicates updates within the same turn
        let gemProvider = ProviderConfig(
            name: "Gemini",
            protocolType: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            models: [ModelSpec(id: "gemini-2.5-flash-native-audio-preview")]
        )
        ctx.insert(gemProvider)
        try ctx.save()

        session.configureStandaloneMetering(provider: gemProvider, modelID: "gemini-2.5-flash-native-audio-preview", conversationID: conversationID)
        session.recordGeminiUsage([
            "promptTokenCount": 300,
            "toolUsePromptTokenCount": 50,
            "responseTokenCount": 120,
            "thoughtsTokenCount": 30,
            "promptTokensDetails": [["modality": "AUDIO", "tokenCount": 250]],
            "responseTokensDetails": [["modality": "AUDIO", "tokenCount": 100]]
        ])
        session.receive(["turnComplete": true])

        let gemRecords = try ctx.fetch(FetchDescriptor<RequestRecord>()).filter { $0.modelID == "gemini-2.5-flash-native-audio-preview" }
        #expect(gemRecords.count == 1)
        let gemRecord = try #require(gemRecords.first)
        #expect(gemRecord.status == .succeeded)
        #expect(gemRecord.promptTokens == 350)
        #expect(gemRecord.completionTokens == 150)
        #expect(gemRecord.practiceMeter?.audioInput == 250)
        #expect(gemRecord.practiceMeter?.audioOutput == 100)
    }
}
