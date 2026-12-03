import Foundation
import FugueCore
import FugueLLM
import Observation
import os
import SwiftData

struct ResolvedEmbeddingTarget: Sendable, Equatable {
    let providerID: UUID
    let providerName: String
    let protocolType: APIProtocolType
    let baseURL: String
    let apiKey: String
    let customHeaders: [CustomHeader]
    let modelID: String

    var cacheModelKey: String {
        "byok.\(providerID.uuidString.lowercased()).\(CASBlobStore.sha256Hex(of: Data(baseURL.utf8))).\(modelID)"
    }

    var isLocalOrPrivate: Bool {
        NetworkLocation.isLocalOrPrivate(baseURL: baseURL)
    }
}

@MainActor
@Observable
final class KnowledgeEmbeddingConfig {
    static let shared = KnowledgeEmbeddingConfig()

    private enum Keys {
        static let enabled = "iosbox.pref.byokEmbeddingEnabled"
        static let providerID = "iosbox.pref.byokEmbeddingProviderID"
        static let modelID = "iosbox.pref.byokEmbeddingModelID"
    }

    static let suggestedModels: [String] = [
        "text-embedding-3-small",
        "text-embedding-3-large",
        "gemini-embedding-001",
        "bge-m3",
        "nomic-embed-text"
    ]

    @ObservationIgnored private let defaults: UserDefaults

    var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Keys.enabled) }
    }

    var providerID: UUID? {
        didSet { defaults.set(providerID?.uuidString, forKey: Keys.providerID) }
    }

    var modelID: String {
        didSet {
            let clean = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(clean.isEmpty ? "text-embedding-3-small" : clean, forKey: Keys.modelID)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = defaults.bool(forKey: Keys.enabled)
        self.providerID = defaults.string(forKey: Keys.providerID).flatMap(UUID.init(uuidString:))
        let storedModel = defaults.string(forKey: Keys.modelID)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.modelID = storedModel.isEmpty ? "text-embedding-3-small" : storedModel
    }

    func resolveTarget(in providers: [ProviderConfig]) -> ResolvedEmbeddingTarget? {
        guard isEnabled,
              let id = providerID,
              let provider = providers.first(where: { $0.id == id && $0.isEnabled && !$0.isDeleted }),
              provider.protocolType != .anthropic else {
            return nil
        }
        let isLocal = NetworkLocation.isLocalOrPrivate(baseURL: provider.baseURL)
        guard provider.hasAuthentication || isLocal else { return nil }
        let cleanModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else { return nil }
        return ResolvedEmbeddingTarget(
            providerID: provider.id,
            providerName: provider.name,
            protocolType: provider.protocolType,
            baseURL: provider.baseURL,
            apiKey: provider.apiKey,
            customHeaders: provider.resolvedCustomHeaders,
            modelID: cleanModel
        )
    }

    // MARK: - Testable Embedding Runner Bridge

    typealias Embedder = @Sendable (EmbeddingRequest) async throws -> [[Float]]

    private struct BridgeState: Sendable {
        var customEmbedder: Embedder?
        var testTarget: ResolvedEmbeddingTarget?
    }

    private nonisolated static let bridge = OSAllocatedUnfairLock(initialState: BridgeState())

    nonisolated static func setTestBridge(target: ResolvedEmbeddingTarget?, embedder: Embedder?) {
        bridge.withLock {
            $0.testTarget = target
            $0.customEmbedder = embedder
        }
    }

    nonisolated static func resetTestBridge() {
        setTestBridge(target: nil, embedder: nil)
    }

    nonisolated static func currentTarget() async -> ResolvedEmbeddingTarget? {
        if let testTarget = bridge.withLock({ $0.testTarget }) {
            return testTarget
        }
        return await MainActor.run {
            guard shared.isEnabled else { return nil }
            let ctx = AppRuntime.persistence.container.mainContext
            let providers = (try? ctx.fetch(FetchDescriptor<ProviderConfig>())) ?? []
            return shared.resolveTarget(in: providers)
        }
    }

    nonisolated static func embedTexts(_ inputs: [String], target: ResolvedEmbeddingTarget) async throws -> [[Float]] {
        guard await currentTarget() == target else { throw CancellationError() }
        if !target.isLocalOrPrivate {
            try AppCompliance.requireConsent()
        }
        let request = EmbeddingRequest(
            protocolType: target.protocolType,
            baseURL: target.baseURL,
            apiKey: target.apiKey,
            customHeaders: target.customHeaders,
            modelID: target.modelID,
            inputs: inputs
        )
        if let custom = bridge.withLock({ $0.customEmbedder }) {
            return try await custom(request)
        }
        return try await EmbeddingClient.embed(request)
    }
}
