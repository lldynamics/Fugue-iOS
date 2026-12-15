import SwiftData
import XCTest
@testable import iOSBox
import FugueCore
import FugueLLM

@MainActor
final class ProviderUXUpgradesTests: XCTestCase {
    func testExpandedIssuerDetectionCoversMajorOfficialProvidersAndSkipsCustomRelays() {
        let openAIURL = ProviderTemplate.openAIResponses.baseURL
        let routerURL = "https://openrouter.ai/api/v1"
        let deepseekURL = "https://api.deepseek.com/v1"

        XCTAssertEqual(ProviderTemplate.mismatchedIssuer(apiKey: "sk-ant-api03-1234567890abcdef", baseURL: openAIURL)?.setupName, "Anthropic Claude")
        XCTAssertEqual(ProviderTemplate.mismatchedIssuer(apiKey: "AIzaSyD1234567890abcdefghijkLMN", baseURL: openAIURL)?.setupName, "Google Gemini")
        XCTAssertEqual(ProviderTemplate.mismatchedIssuer(apiKey: "gsk_0123456789abcdefghijklmnop", baseURL: openAIURL)?.setupName, "Groq")
        XCTAssertEqual(ProviderTemplate.mismatchedIssuer(apiKey: "xai-0123456789abcdefghijklmnop", baseURL: deepseekURL)?.setupName, "xAI Grok")
        XCTAssertEqual(ProviderTemplate.mismatchedIssuer(apiKey: "sk-or-v1-0123456789abcdef0123456789abcdef", baseURL: deepseekURL)?.setupName, "OpenRouter")
        XCTAssertEqual(ProviderTemplate.mismatchedIssuer(apiKey: "sk-proj-offlinefixture", baseURL: routerURL)?.setupName, ProviderTemplate.openAIResponses.setupName)

        // Matching official endpoints return nil.
        XCTAssertNil(ProviderTemplate.mismatchedIssuer(apiKey: "sk-ant-api03-1234567890abcdef", baseURL: "https://api.anthropic.com/v1"))
        XCTAssertNil(ProviderTemplate.mismatchedIssuer(apiKey: "AIzaSyD1234567890abcdefghijkLMN", baseURL: "https://generativelanguage.googleapis.com/v1beta"))
        XCTAssertNil(ProviderTemplate.mismatchedIssuer(apiKey: "gsk_0123456789abcdefghijklmnop", baseURL: "https://api.groq.com/openai/v1"))

        // Custom relays must never trigger false-positive issuer blocks.
        XCTAssertNil(ProviderTemplate.mismatchedIssuer(apiKey: "sk-ant-api03-1234567890abcdef", baseURL: "https://my-relay.example.org/v1"))
        XCTAssertFalse(ModelCatalogRequest(protocolType: .openAICompatible, baseURL: routerURL, apiKey: "sk-proj-offlinefixture").canFetch)
    }

    func testMultiFieldSnippetDetectionAndNewTemplates() {
        XCTAssertFalse(ClipboardProviderParser.looksLikeMultiFieldSnippet("sk-proj-singlelinekey12345678"))
        XCTAssertTrue(ClipboardProviderParser.looksLikeMultiFieldSnippet("https://api.deepseek.com/v1 sk-1234567890abcdef1234"))
        XCTAssertTrue(ClipboardProviderParser.looksLikeMultiFieldSnippet("url: https://open.bigmodel.cn/api/paas/v4\nkey: tok-1234567890abcdef1234"))

        let dashscope = ClipboardProviderParser.parse("https://dashscope.aliyuncs.com/compatible-mode/v1\nAPI_KEY=sk-1234567890abcdef1234")
        XCTAssertEqual(dashscope?.templateID, "custom_openai")
        XCTAssertEqual(dashscope?.apiKey, "sk-1234567890abcdef1234")

        let xai = ClipboardProviderParser.parse("xai-1234567890abcdefghijklmnop")
        XCTAssertEqual(xai?.templateID, "xai")
        XCTAssertEqual(xai?.baseURL, "https://api.x.ai/v1")

        // Every official built-in template provides a console URL.
        for tpl in ProviderTemplate.setupChoices where tpl.category != .localAndCustom {
            XCTAssertNotNil(tpl.keyConsoleURL, "Missing keyConsoleURL for \(tpl.id)")
        }
    }

    func testRemovedProviderPresetsFallBackToCustomAndPreserveSavedModels() throws {
        let endpoints = [
            ("moonshot", "https://api.moonshot.cn/v1", "kimi-k2"),
            ("zhipu", "https://open.bigmodel.cn/api/paas/v4", "glm-4.5")
        ]
        for (id, url, modelID) in endpoints {
            XCTAssertFalse(ProviderTemplate.setupChoices.contains { $0.id == id })
            let candidate = try XCTUnwrap(ClipboardProviderParser.parse(url))
            XCTAssertEqual(candidate.templateID, "custom_openai")
            XCTAssertEqual(candidate.baseURL, url)
            XCTAssertTrue(candidate.suggestedModels.isEmpty)
            XCTAssertFalse(ProviderBalanceService.supportsBalanceQuery(protocolType: .openAICompatible, baseURL: url))

            let model = ModelSpec(id: modelID)
            XCTAssertNil(ModelPricingCatalog.pricingForBackfill(model, baseURL: url))
            let saved = ProviderConfig(name: id, protocolType: .openAICompatible, baseURL: url, models: [model])
            DataSeeder.updateStarterModels(in: saved)
            XCTAssertEqual(saved.models, [model])
        }
    }

    func testFormerAggregatorEndpointsUseCustomSetupAndKeepSavedModels() throws {
        let endpoints = [
            ("https://openrouter.ai/api/v1", "sk-or-v1-0123456789abcdef0123456789abcdef"),
            ("https://api.groq.com/openai/v1", "gsk_0123456789abcdefghijklmnop"),
            ("https://dashscope.aliyuncs.com/compatible-mode/v1", "sk-fixture1234567890abcdef"),
            ("https://api.siliconflow.cn/v1", "sk-fixture1234567890abcdef")
        ]
        XCTAssertEqual(ProviderTemplate.Category.allCases, [.official, .localAndCustom])
        for (url, key) in endpoints {
            XCTAssertFalse(ProviderTemplate.setupChoices.contains { $0.baseURL == url })
            let candidate = try XCTUnwrap(ClipboardProviderParser.parse("\(url)\nAPI_KEY=\(key)"))
            var draft = ProviderSetupDraft()
            draft.apply(candidate)
            XCTAssertEqual(draft.serviceID, "custom_openai")
            XCTAssertEqual(draft.baseURL, url)
            XCTAssertEqual(draft.apiKey, key)
            XCTAssertTrue(draft.suggestedModels.isEmpty)
            let model = ModelSpec(id: "saved-model")
            let saved = ProviderConfig(name: "Saved", protocolType: .openAICompatible, baseURL: url, models: [model])
            DataSeeder.updateStarterModels(in: saved)
            XCTAssertEqual(saved.models, [model])
        }
    }

    func testRecommendedStarterModelsAndMultiModelVerifiedSave() throws {
        let fetched = [
            ModelSpec(id: "whisper-large-v3"),
            ModelSpec(id: "text-embedding-3-large"),
            ModelSpec(id: "deepseek-chat", supportsVision: false, supportsReasoning: false),
            ModelSpec(id: "deepseek-reasoner", supportsVision: false, supportsReasoning: true),
            ModelSpec(id: "qwen-vl-max", supportsVision: true, supportsReasoning: false),
            ModelSpec(id: "extra-model-4")
        ]
        let picks = ClipboardProviderParser.pickRecommendedStarterModels(
            from: fetched,
            primaryID: "deepseek-chat",
            protocolType: .openAICompatible,
            limit: 3
        )
        XCTAssertEqual(picks.first?.id, "deepseek-chat")
        XCTAssertEqual(picks.count, 3)
        XCTAssertFalse(picks.contains { $0.id.contains("whisper") || $0.id.contains("embedding") })

        let container = try ModelContainer(for: ProviderConfig.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        var draft = ProviderSetupDraft()
        draft.baseURL = "http://localhost:11434/v1"
        let verified = VerifiedProviderConnection(
            draft: draft,
            chosenModel: fetched[2],
            fetched: fetched,
            updateAccountID: nil,
            previousConnection: nil,
            additionalEnabledModelIDs: ["deepseek-reasoner", "qwen-vl-max"]
        )
        let (provider, primaryTarget) = try verified.save(in: context)
        defer { provider.deleteAllSecrets() }
        XCTAssertEqual(primaryTarget.modelID, "deepseek-chat")
        XCTAssertEqual(Set(provider.enabledModels.map(\.id)), ["deepseek-chat", "deepseek-reasoner", "qwen-vl-max"])
    }

    func testGatewayCapabilityCacheSelectiveInspectAndClear() {
        let suite = "com.iosbox.tests.gatewayCache.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let cache = GatewayCapabilityCache(defaults: defaults)
        cache.markUnsupported([.thinkingConfig], protocolType: .openAICompatible, baseURL: "https://a.example/v1", modelID: "m1")
        cache.markUnsupported([.streamOptions], protocolType: .openAICompatible, baseURL: "https://b.example/v1", modelID: "m2")

        XCTAssertEqual(cache.degradedModelCount(protocolType: .openAICompatible, baseURL: "https://a.example/v1", modelIDs: ["m1", "m2"]), 1)
        let cleared = cache.clear(protocolType: .openAICompatible, baseURL: "https://a.example/v1", modelIDs: ["m1", "m2"])
        XCTAssertEqual(cleared, 1)
        XCTAssertFalse(cache.isUnsupported(.thinkingConfig, protocolType: .openAICompatible, baseURL: "https://a.example/v1", modelID: "m1"))
        XCTAssertTrue(cache.isUnsupported(.streamOptions, protocolType: .openAICompatible, baseURL: "https://b.example/v1", modelID: "m2"))
    }

    func testAutomaticBackfillPrefersExistingCustomAndPartialPricing() throws {
        let url = "https://example.test"
        var spec = ModelSpec(id: "gpt-4o-mini")
        XCTAssertNotNil(ModelPricingCatalog.pricingForBackfill(spec, baseURL: url)?.inputPricePerMillion)
        spec.inputPricePerMillion = 0
        spec.priceCurrency = "CNY"
        XCTAssertEqual(ModelPricingCatalog.pricingForBackfill(spec, baseURL: url), spec)
        spec.outputPricePerMillion = 17
        spec.cacheReadPricePerMillion = 2
        XCTAssertEqual(ModelPricingCatalog.pricingForBackfill(spec, baseURL: url), spec)
        spec.id = "private-model"
        XCTAssertEqual(ModelPricingCatalog.pricingForBackfill(spec, baseURL: url), spec)
        XCTAssertNil(ModelPricingCatalog.pricingForBackfill(ModelSpec(id: "unknown-model"), baseURL: url))
    }

    func testBackfillUnpricedRecordsUpdatesOnlyMissingPrices() throws {
        let providerID = UUID()
        let target = ResolvedModelTarget(
            providerID: providerID,
            providerName: "Relay",
            protocolType: .openAICompatible,
            modelID: "gpt-4o-mini",
            modelDisplayName: "GPT-4o mini",
            accentHex: "#3F6EF6",
            supportsVision: true,
            supportsReasoning: false
        )
        let unpriced = RequestRecord(target: target, spec: nil, conversationID: UUID(), messageID: UUID(), kind: .answer)
        unpriced.promptTokens = 1_000_000
        unpriced.completionTokens = 500_000
        unpriced.finish(.succeeded, elapsedMs: 200)

        var oldSpec = ModelSpec(id: "gpt-4o-mini")
        oldSpec.inputPricePerMillion = 10
        oldSpec.outputPricePerMillion = 20
        oldSpec.priceCurrency = "USD"
        let alreadyPriced = RequestRecord(target: target, spec: oldSpec, conversationID: UUID(), messageID: UUID(), kind: .answer)
        alreadyPriced.promptTokens = 1_000_000
        alreadyPriced.completionTokens = 500_000
        alreadyPriced.finish(.succeeded, elapsedMs: 200)

        var newSpec = ModelSpec(id: "gpt-4o-mini")
        newSpec.inputPricePerMillion = 0.15
        newSpec.outputPricePerMillion = 0.60
        newSpec.priceCurrency = "USD"

        let count = try RequestLedger.backfillUnpricedRecords(
            in: [unpriced, alreadyPriced],
            providerID: providerID,
            modelID: "gpt-4o-mini",
            spec: newSpec
        )
        XCTAssertEqual(count, 1)
        XCTAssertEqual(try XCTUnwrap(unpriced.estimatedCost), 0.45, accuracy: 0.000_001)
        // Historical priced snapshot must remain untouched.
        XCTAssertEqual(try XCTUnwrap(alreadyPriced.estimatedCost), 20.0, accuracy: 0.000_001)
    }
}
