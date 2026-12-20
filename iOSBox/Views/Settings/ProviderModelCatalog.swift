import CryptoKit
import SwiftUI
import SwiftData
import FugueCore
import FugueLLM

struct ModelCatalogRequest: Equatable {
    let protocolType: APIProtocolType
    let baseURL: String
    var apiKey: String
    var extraKeys: [String] = []
    var headers: [CustomHeader] = []

    var planCredentialID: UUID?

    static func saved(for provider: ProviderConfig) -> Self {
        Self(protocolType: provider.protocolType, baseURL: provider.baseURL,
             apiKey: provider.apiKey,
             extraKeys: provider.extraAPIKeys, headers: provider.resolvedCustomHeaders,
             planCredentialID: provider.usesChatGPTPlan ? provider.credentialID : nil)
    }

    var canFetch: Bool {
        if planCredentialID != nil && !ChatGPTPlan.isEnabled { return false }
        guard let url = try? EndpointResolver.modelsEndpoint(baseURL: baseURL, protocolType: protocolType),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != "api.example.com" else { return false }
        return !NetworkLocation.isInsecureModelServiceURL(baseURL)
            && ProviderTemplate.mismatchedIssuer(apiKey: apiKey, baseURL: baseURL) == nil
    }

    var fetchOnOpen: Bool {
        canFetch && (planCredentialID != nil || !apiKey.isEmpty || !extraKeys.isEmpty || headers.contains { $0.isEnabled && !$0.value.isEmpty }
                     || NetworkLocation.isLocalOrPrivate(baseURL: baseURL) || OpenAICompatibleAdapter.isOpenRouter(baseURL))
    }

    func fetch(validateBeforeSending: (@MainActor @Sendable () throws -> Void)? = nil) async throws -> [ModelSpec] {
        if let planCredentialID {
            guard baseURL == ChatGPTPlan.resource, protocolType == .openAIResponses else { throw ChatGPTPlanError.authorization }
            return try await ChatGPTPlan.catalog(for: planCredentialID, validateBeforeSending: validateBeforeSending)
        }
        return try await ProviderConnectivityService.fetchModels(providerName: "", protocolType: protocolType, baseURL: baseURL, apiKey: apiKey,
                                        apiKeys: extraKeys, customHeaders: headers, validateBeforeSending: validateBeforeSending)
    }
}

@MainActor @Observable
final class ProviderModelCatalog {
    private(set) var lastRequest: ModelCatalogRequest?
    private(set) var lastSucceededAt: Date?
    private(set) var models: [ModelSpec]?
    private(set) var isLoading = false
    private(set) var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    func reset() {
        task?.cancel()
        task = nil
        lastRequest = nil
        lastSucceededAt = nil
        models = nil
        isLoading = false
        error = nil
    }

    func cancelInFlight() {
        task?.cancel()
        task = nil
        isLoading = false
    }

    @discardableResult
    func refresh(request: ModelCatalogRequest, load: @escaping (ModelCatalogRequest) async throws -> [ModelSpec] = { try await $0.fetch() },
                 onSuccess: @escaping ([ModelSpec]) throws -> Void = { _ in }) -> Task<Void, Never>? {
        guard request.canFetch else { return nil }
        task?.cancel()
        lastRequest = request
        isLoading = true
        error = nil
        task = Task {
            do {
                let fetched = ProviderConfig.deduplicated(try await load(request))
                try Task.checkCancellation()
                try onSuccess(fetched)
                models = fetched
                lastSucceededAt = Date()
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            isLoading = false
            task = nil
        }
        return task
    }

    private static func discoveryDigest(_ item: ModelSpec) -> String? {
        var copy = item
        copy.discoveryDigest = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(copy) else { return nil }
        return SHA256.hash(data: data).lowercaseHexString()
    }

    /// Saved order is the account's preference order. Discovery refreshes availability and provider-managed rates.
    static func merging(_ fetched: [ModelSpec], with saved: [ModelSpec], choosing selected: String? = nil,
                        fromAPI: Bool = true) -> [ModelSpec] {
        // Bound service-controlled discovery while preserving the user's saved selections.
        var discoveryBytes = 0
        let catalog = ProviderConfig.deduplicated(fetched.prefix(4_096).compactMap { spec -> ModelSpec? in
            guard !spec.id.isEmpty, spec.id.utf8.count <= 512, spec.displayName.utf8.count <= 1_024,
                  let size = try? JSONEncoder().encode(spec).count, size <= 16_384,
                  discoveryBytes <= 2_000_000 - size else { return nil }
            discoveryBytes += size
            return spec
        })
        let live = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        let retained = saved.filter { spec in
            guard fromAPI, live[spec.id] == nil, !spec.isEnabled,
                  let baseline = spec.discoveryDigest else { return true }
            return discoveryDigest(spec) != baseline
        }
        var result = ProviderConfig.deduplicated(retained).map { saved -> ModelSpec in
            let untouched = saved.discoveryDigest != nil && discoveryDigest(saved) == saved.discoveryDigest
            var item = saved
            if fromAPI && item.catalogStatus != .manual {
                item.catalogStatus = live[item.id] == nil ? .unlisted : .listed
                if let discovered = live[item.id] {
                    item.retiredStarterDefault = nil
                    if item.displayName == item.id { item.displayName = discovered.displayName }
                }
            }
            if fromAPI, let report = live[item.id]?.reportedMedia {
                item.reportedMedia = report
            }
            // Legacy prices have no source. Treat existing amounts as user overrides.
            let hasLegacyPrice = [item.inputPricePerMillion, item.outputPricePerMillion, item.cacheReadPricePerMillion,
                                  item.cacheWritePricePerMillion].contains { $0 != nil }
            if fromAPI, let discovered = live[item.id], let source = discovered.priceSource,
               item.priceSource != .manual, item.priceSource != nil || !hasLegacyPrice {
                item.priceSource = source
                item.priceCurrency = discovered.priceCurrency
                item.inputPricePerMillion = discovered.inputPricePerMillion
                item.outputPricePerMillion = discovered.outputPricePerMillion
                item.cacheReadPricePerMillion = discovered.cacheReadPricePerMillion
                item.cacheWritePricePerMillion = discovered.cacheWritePricePerMillion
                item.longContextInputPricePerMillion = discovered.longContextInputPricePerMillion
                item.longContextOutputPricePerMillion = discovered.longContextOutputPricePerMillion
                item.longContextCachedInputPricePerMillion = discovered.longContextCachedInputPricePerMillion
            }
            if untouched { item.discoveryDigest = discoveryDigest(item) }
            return item
        }
        let savedIDs = Set(result.map(\.id))
        for var item in catalog where !savedIDs.contains(item.id) {
            item.isEnabled = false
            if fromAPI {
                item.catalogStatus = .listed
                item.discoveryDigest = discoveryDigest(item)
            }
            result.append(item)
        }
        if let selected, !selected.isEmpty {
            var spec = ModelSpec(id: selected)
            if let index = result.firstIndex(where: { $0.id == selected }) { spec = result.remove(at: index) }
            if fromAPI && live[selected] == nil { spec.catalogStatus = .manual }
            spec.isEnabled = true
            result.insert(spec, at: 0)
        }
        return result
    }

    /// Enable exactly the selected catalog entry, retaining the user's prices, overrides and ordering.
    static func enable(modelID: String, on provider: ProviderConfig, in context: ModelContext) throws -> ResolvedModelTarget {
        let original = provider.models
        var models = original
        guard provider.modelContext != nil, provider.hasConfiguredChatAPI,
              let index = models.firstIndex(where: { $0.id == modelID && $0.catalogStatus != .unlisted }) else {
            throw LLMError.unavailableModel
        }
        if !models[index].isEnabled {
            models[index].isEnabled = true
            provider.models = models
            do { try context.save() } catch { provider.models = original; throw error }
        }
        return provider.makeTarget(for: models[index])
    }

    @discardableResult
    static func save(_ fetched: [ModelSpec], to provider: ProviderConfig, in context: ModelContext) throws -> Int {
        let previous = provider.models
        let merged = merging(fetched, with: previous)
        guard merged != previous else { return 0 }
        provider.models = merged
        do { try context.save() } catch {
            provider.models = previous
            throw error
        }
        return merged.count - previous.count
    }
}

/// Share a conversation's directory requests between its initial selection and its model picker.
@MainActor @Observable
final class ChatModelDirectory {
    private(set) var catalogs: [UUID: ProviderModelCatalog] = [:]

    private static let autoRefreshTTL: TimeInterval = 10 * 60

    func update(configured providers: [ProviderConfig], automaticIDs: Set<UUID>? = nil, in context: ModelContext) {
        let available = providers.filter(\.hasConfiguredChatAPI)
        let ids = Set(available.map(\.id))
        for id in Array(catalogs.keys) where !ids.contains(id) { catalogs.removeValue(forKey: id)?.reset() }
        let now = Date()
        for provider in available {
            let request = ModelCatalogRequest.saved(for: provider)
            if let existing = catalogs[provider.id], existing.lastRequest == request {
                if existing.isLoading { continue }
                if let succeededAt = existing.lastSucceededAt, now.timeIntervalSince(succeededAt) < Self.autoRefreshTTL {
                    continue
                }
            }
            if catalogs[provider.id]?.lastRequest != request {
                catalogs.removeValue(forKey: provider.id)?.reset()
            }
            guard automaticIDs?.contains(provider.id) != false else { continue }
            let models = provider.models
            // Explicit deployments also work with gateways without a directory endpoint.
            if models.isEmpty || models.contains(where: { $0.isEnabled && $0.catalogStatus != .manual }) {
                refresh(provider, request: request, in: context)
            }
        }
    }

    func refresh(_ provider: ProviderConfig, in context: ModelContext) {
        guard provider.hasConfiguredChatAPI else { return }
        refresh(provider, request: .saved(for: provider), in: context)
    }

    private func refresh(_ provider: ProviderConfig, request: ModelCatalogRequest, in context: ModelContext) {
        let catalog = catalogs[provider.id] ?? ProviderModelCatalog()
        catalogs[provider.id] = catalog
        let validate = provider.transmissionCheck()
        catalog.refresh(request: request, load: { try await $0.fetch(validateBeforeSending: validate) }, onSuccess: { models in
            guard provider.modelContext != nil, provider.hasConfiguredChatAPI,
                  ModelCatalogRequest.saved(for: provider) == request else { throw CancellationError() }
            try ProviderModelCatalog.save(models, to: provider, in: context)
        })
    }

    func cancelInFlight() {
        for catalog in catalogs.values { catalog.cancelInFlight() }
    }

    func reset() {
        for catalog in catalogs.values { catalog.reset() }
        catalogs.removeAll()
    }
}

struct ModelCatalogRefreshButton: View {
    let catalog: ProviderModelCatalog
    let request: ModelCatalogRequest
    let refresh: @MainActor () -> Void

    var body: some View {
        Button {
            refresh()
        } label: {
            if catalog.isLoading {
                HStack { ProgressView(); Text("正在获取模型…") }
            } else {
                Label("从接口获取模型", systemImage: "arrow.clockwise")
            }
        }
        .disabled(!request.canFetch || catalog.isLoading)
        if let error = catalog.error {
            Text(error).font(.footnote).foregroundStyle(DS.StatusText.error)
        }
    }
}

struct ModelCatalogPicker: View {
    let catalog: ProviderModelCatalog
    let request: ModelCatalogRequest
    let fallback: [ModelSpec]
    let fallbackTitle: LocalizedStringKey
    let selected: String
    let refresh: @MainActor () -> Void
    let choose: @MainActor (ModelSpec) -> Void
    @State private var showing = false
    @State private var search = ""

    var body: some View {
        Button {
            search = ""
            showing = true
            if request.fetchOnOpen && catalog.models == nil && !catalog.isLoading { refresh() }
        } label: {
            HStack(spacing: 8) {
                Text("使用模型")
                Spacer()
                let name = (catalog.models ?? []).first { $0.id == selected }?.displayName
                    ?? fallback.first { $0.id == selected }?.displayName
                Group {
                    if let name { Text(verbatim: name) } else if !selected.isEmpty { Text(verbatim: selected) } else { Text("选择模型") }
                }
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showing) {
            NavigationStack {
                List {
                    Section { ModelCatalogRefreshButton(catalog: catalog, request: request, refresh: refresh) }
                    if let live = catalog.models {
                        Section("接口返回的模型") { rows(live) }
                    } else if !catalog.isLoading {
                        Section(fallbackTitle) { rows(fallback) }
                    }
                }
                .searchable(text: $search, prompt: "搜索模型名称或 ID")
                .navigationTitle("选择模型")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { showing = false } } }
            }
        }
    }

    @ViewBuilder private func rows(_ models: [ModelSpec]) -> some View {
        let filtered = models.filter { search.isEmpty || $0.id.localizedCaseInsensitiveContains(search)
            || $0.displayName.localizedCaseInsensitiveContains(search) }
        if filtered.isEmpty {
            if search.isEmpty {
                Text("可从接口获取模型，或返回手动输入模型 ID。").foregroundStyle(.secondary)
            } else {
                Text("没有匹配的模型").foregroundStyle(.secondary)
            }
        }
        ForEach(filtered) { model in
            Button {
                choose(model)
                showing = false
            } label: {
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: model.displayName).foregroundStyle(.primary)
                        ModelMediaSummary(capabilities: model.mediaCapabilities(baseURL: request.baseURL))
                        if model.displayName != model.id {
                            Text(verbatim: model.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if model.id == selected { Image(systemName: "checkmark") }
                }
            }
        }
    }
}
