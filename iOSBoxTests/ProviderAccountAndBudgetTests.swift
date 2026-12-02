import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class ProviderAccountAndBudgetTests: XCTestCase {
    func testProviderDeletionPreservesCredentialsAndSyncStateUntilCommit() throws {
        let directory = try TestStoreDirectory.make()
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("providers.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: configuration)
        let context = container.mainContext
        let provider = ProviderConfig(name: "Delete fixture", protocolType: .openAICompatible,
                                      baseURL: "https://one.example/v1", isRestored: true)
        let other = ProviderConfig(name: "Unrelated", protocolType: .openAICompatible, baseURL: "https://two.example/v1")
        context.insert(provider)
        context.insert(other)
        let providerID = provider.id
        let credentialID = provider.credentialID
        let keychain = KeychainService.shared
        XCTAssertTrue(provider.addCustomHeader(key: "Authorization", value: "test-header", isSecret: true))
        let headerID = try XCTUnwrap(provider.customHeaders.first?.id)
        let headerAccount = KeychainService.headerAccount(providerID: credentialID, headerID: headerID)
        defer {
            keychain.deleteAPIKey(for: credentialID)
            keychain.deleteSecret(account: headerAccount)
        }
        XCTAssertTrue(keychain.saveAPIKey("test-primary", for: credentialID))
        XCTAssertTrue(keychain.saveExtraAPIKeys(["test-extra"], for: credentialID))
        try context.save()
        other.name = "Pending unrelated edit"

        let tombstones = SyncTombstoneStore(fileURL: nil)
        let defaultsName = "fugue-provider-deletion-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        defaults.set([credentialID.uuidString: SystemIntegration.destinationDigest(for: provider)],
                     forKey: "systemShareProviderDestinations")
        let integration = SystemIntegration(defaults: defaults)

        XCTAssertThrowsError(try integration.deleteProvider(provider, in: context, tombstones: tombstones) { _ in
            XCTAssertTrue(provider.isDeleted)
            throw CocoaError(.fileWriteOutOfSpace)
        })
        let preserved = try XCTUnwrap(context.fetch(FetchDescriptor<ProviderConfig>()).first { $0.id == providerID })
        XCTAssertTrue(integration.isEnabled(preserved))
        XCTAssertEqual(keychain.loadAllAPIKeys(for: credentialID), ["test-primary", "test-extra"])
        XCTAssertEqual(keychain.loadSecret(account: headerAccount), "test-header")
        XCTAssertNil(tombstones.latestDeletion(kind: .provider, id: providerID))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendingSyncEntityDeletion>()), 0)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<ProviderConfig>()).map(\.name).sorted(),
                       ["Delete fixture", "Pending unrelated edit"])

        XCTAssertEqual(try integration.deleteProvider(preserved, in: context, tombstones: tombstones), providerID)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<ProviderConfig>()).map(\.name), ["Pending unrelated edit"])
        XCTAssertTrue(keychain.loadAllAPIKeys(for: credentialID).isEmpty)
        XCTAssertTrue(keychain.loadSecret(account: headerAccount).isEmpty)
        XCTAssertNotNil(tombstones.latestDeletion(kind: .provider, id: providerID))
        XCTAssertTrue(defaults.dictionary(forKey: "systemShareProviderDestinations")?.isEmpty == true)
    }

    func testChangingOriginRetiresCredentialsAndInvalidatesInFlightChecks() throws {
        let container = try ModelContainer(for: ProviderConfig.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAICompatible, baseURL: "https://one.example/v1", models: [.init(id: "model")])
        context.insert(provider)
        try context.save()
        let old = provider.credentialID
        defer { KeychainService.shared.deleteAPIKey(for: old); provider.deleteAllSecrets() }
        XCTAssertTrue(KeychainService.shared.saveAPIKey("test-old-primary", for: old))
        XCTAssertTrue(KeychainService.shared.saveExtraAPIKeys(["test-old-backup"], for: old))
        XCTAssertTrue(provider.addCustomHeader(key: "Authorization", value: "test-old-header", isSecret: true))
        try provider.updateConnectionAddress("https://one.example:443/models")
        XCTAssertEqual(provider.credentialID, old)
        XCTAssertEqual(provider.allAPIKeys.count, 2)
        let validate = provider.transmissionCheck(for: "model")
        XCTAssertNoThrow(try validate())
        XCTAssertTrue(KeychainService.shared.saveExtraAPIKeys([], for: old))
        XCTAssertThrowsError(try validate())
        XCTAssertTrue(KeychainService.shared.restoreSecretIfMissing("[\"test-removed\"]", account: KeychainService.extraKeysAccount(providerID: old)))
        XCTAssertTrue(provider.extraAPIKeys.isEmpty)
        try provider.updateConnectionAddress("https://one.example:444/models")
        XCTAssertNotEqual(provider.credentialID, old)
        XCTAssertTrue(provider.allAPIKeys.isEmpty)
        XCTAssertTrue(provider.resolvedCustomHeaders.isEmpty)
    }

    func testTransportAllowsOnlyLocalLoopbackHTTP() {
        for url in ["http://127.0.0.1:3000", "http://[::1]", "http://localhost:9090", "https://192.168.1.1"] {
            XCTAssertFalse(NetworkLocation.isInsecureServiceURL(url))
        }
        for url in ["http://192.168.1.1", "http://nas.local", "http://[fd00::1]", "http://127.0.0.1.example"] {
            XCTAssertTrue(NetworkLocation.isInsecureServiceURL(url))
        }
    }

    func testBudgetAndLedgerUseModelRatesInBaseCurrency() throws {
        var spec = ModelSpec(id: "review-text")
        spec.inputPricePerMillion = 1
        spec.outputPricePerMillion = 2
        spec.priceCurrency = "USD"
        let target = ResolvedModelTarget(
            providerID: UUID(), providerName: "Review Relay", protocolType: .openAICompatible,
            modelID: spec.id, modelDisplayName: spec.displayName, accentHex: "#123456",
            supportsVision: false, supportsReasoning: false
        )
        let record = RequestRecord(
            target: target, spec: spec, conversationID: UUID(), messageID: UUID(),
            kind: .answer
        )
        // 10,000 input tokens at USD 1/million + 5,000 output tokens at USD 2/million
        // gives USD 0.02 at the configured model prices.
        record.promptTokens = 10_000
        record.completionTokens = 5_000
        record.finish(.succeeded, elapsedMs: 120)
        let totals = RequestLedger.costs([record])
        XCTAssertEqual(record.currency, "USD")
        XCTAssertEqual(try XCTUnwrap(record.estimatedCost), 0.02, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(totals["USD"]), 0.02, accuracy: 0.000_001)
        XCTAssertNil(totals["CNY"])
        let cnyBudget = MonthlyBudgetEvaluator.evaluate(spentByCurrency: totals, limit: 0.10, currency: "CNY")
        XCTAssertEqual(cnyBudget.spent, 0, accuracy: 0.000_001)
        XCTAssertEqual(cnyBudget.remaining, 0.10, accuracy: 0.000_001)
        XCTAssertEqual(cnyBudget.level, .normal)
        let usdBudget = MonthlyBudgetEvaluator.evaluate(spentByCurrency: totals, limit: 0.10, currency: "USD")
        XCTAssertEqual(usdBudget.spent, 0.02, accuracy: 0.000_001)
        XCTAssertEqual(usdBudget.level, .normal)
    }

    func testNewAccountAndExplicitUpdateAtTheSameAddress() throws {
        let container = try ModelContainer(for: ProviderConfig.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        var draft = ProviderSetupDraft()
        draft.protocolType = .openAICompatible
        draft.baseURL = "http://localhost:12001/v1"
        draft.name = "Shared Endpoint"
        draft.apiKey = "test-personal-key"
        let originalModel = ModelSpec(id: "old")
        let old = ProviderConfig(name: draft.name, protocolType: draft.protocolType, baseURL: draft.baseURL, models: [originalModel])
        context.insert(old)
        try context.save()
        XCTAssertTrue(KeychainService.shared.saveAPIKey("test-work-key", for: old.credentialID))
        defer { old.deleteAllSecrets() }

        let selected = ModelSpec(id: "new")
        let verified = VerifiedProviderConnection(draft: draft, chosenModel: selected, fetched: [selected], updateAccountID: nil, previousConnection: nil)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ProviderConfig>()), 1)
        XCTAssertEqual(old.enabledModels.map(\.id), ["old"])
        XCTAssertEqual(old.apiKey, "test-work-key")
        let (newAccount, target) = try verified.save(in: context)
        defer { newAccount.deleteAllSecrets() }
        XCTAssertEqual(old.apiKey, "test-work-key")
        XCTAssertEqual(newAccount.apiKey, "test-personal-key")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ProviderConfig>()), 2)
        XCTAssertNotEqual(target.providerID, old.id)
        XCTAssertNotEqual(newAccount.name, old.name)
        XCTAssertEqual(old.enabledModels.map(\.id), ["old"])

        draft.apiKey = "test-work-replacement"
        let update = VerifiedProviderConnection(draft: draft, chosenModel: selected, fetched: [selected],
                                                updateAccountID: old.id, previousConnection: SystemIntegration.connection(old))
        let (updated, _) = try update.save(in: context)
        XCTAssertEqual(updated.id, old.id)
        XCTAssertEqual(updated.apiKey, "test-work-replacement")
        XCTAssertEqual(newAccount.apiKey, "test-personal-key")
        XCTAssertEqual(updated.name, "Shared Endpoint")
        XCTAssertEqual(updated.enabledModels.map(\.id), ["new"])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ProviderConfig>()), 2)

        let staleUpdate = VerifiedProviderConnection(draft: draft, chosenModel: selected, fetched: [selected],
                                                     updateAccountID: old.id, previousConnection: SystemIntegration.connection(old))
        old.baseURL = "http://localhost:12345"
        try context.save()
        XCTAssertThrowsError(try staleUpdate.save(in: context))
    }

    func testDiscoveryCanEnableOneListedModelWithoutRevivingRetiredModels() throws {
        let container = try ModelContainer(for: ProviderConfig.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        var retired = ModelSpec(id: "retired", isEnabled: false)
        retired.catalogStatus = .unlisted
        var discovered = ModelSpec(id: "new", isEnabled: false)
        discovered.catalogStatus = .listed
        discovered.isStarred = true
        discovered.inputPricePerMillion = 3
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAICompatible, baseURL: "http://localhost:1234",
                                      models: [retired, discovered])
        context.insert(provider)
        try context.save()
        XCTAssertTrue(provider.enabledModels.isEmpty)
        let target = try ProviderModelCatalog.enable(modelID: discovered.id, on: provider, in: context)
        XCTAssertEqual(target.providerID, provider.id)
        XCTAssertEqual(provider.enabledModels.map(\.id), ["new"])
        XCTAssertEqual(provider.enabledModels.first?.isStarred, true)
        XCTAssertEqual(provider.enabledModels.first?.inputPricePerMillion, 3)
        XCTAssertThrowsError(try ProviderModelCatalog.enable(modelID: retired.id, on: provider, in: context))
        XCTAssertEqual(provider.models.map(\.id), ["retired", "new"])
    }

    func testSendReviewTurnBoundMatchesGroupModesAndMentions() {
        func turns(_ mode: GroupSpeakingMode, planned: Int, explicit: Bool, active: Int, configured: Int) -> Int {
            GroupDiscussionCoordinator.maximumTurnsForUserMessage(speakingMode: mode, plannedCount: planned,
                explicitMentions: explicit, activeCount: active, configuredLimit: configured)
        }
        XCTAssertEqual(turns(.roundRobin, planned: 4, explicit: false, active: 4, configured: 2), 4)
        XCTAssertEqual(turns(.mentionOnly, planned: 2, explicit: true, active: 5, configured: 6), 2)
        XCTAssertEqual(turns(.smartRelay, planned: 3, explicit: false, active: 3, configured: 8), 4)
        XCTAssertEqual(turns(.smartRelay, planned: 4, explicit: true, active: 4, configured: 2), 4)
        XCTAssertEqual(turns(.mentionOnly, planned: 0, explicit: false, active: 4, configured: 2), 0)
    }
}
