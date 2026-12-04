import SwiftUI
import SwiftData
import UIKit

struct ProviderDetailView: View {
    enum ModelListFilter: String, CaseIterable, Identifiable {
        case all
        case enabled
        case vision
        case reasoning
        case free
        case unlisted

        var id: String { rawValue }
    }

    struct InspectedModelID: Identifiable {
        let id: String
    }

    static let iconOptions: [String] = [
        "server.rack", "bolt.horizontal.circle", "arrow.triangle.branch", "brain.head.profile",
        "cpu.fill", "sparkles", "wand.and.stars", "cloud.fill",
        "bolt.fill", "moon.stars.fill", "cube.transparent.fill", "desktopcomputer"
    ]

    static let accentHexOptions: [String] = [
        "#3F6EF6", "#0D9488", "#10A37F", "#6366F1",
        "#7C3AED", "#D97757", "#F55036", "#059669",
        "#0284C7", "#E11D48"
    ]

    @Bindable var provider: ProviderConfig
    var onVerifiedModel: ((ResolvedModelTarget) -> Void)? = nil
    let correctKey: (ProviderSetupDraft) -> Void
    @State var setupModelID: String?
    @State var setupTask: Task<Void, Never>?
    @Environment(\.modelContext) var modelContext
    @Environment(\.dynamicTypeSize) var dynamicTypeSize

    @State var saveError: String?
    @State var keySaved = false
    @State var keyWriteFailed = false
    @State var editingCredentialID: UUID?
    var editsCurrentAccount: Bool { editingCredentialID == provider.credentialID }
    @State var editedAddress: String?
    @State var pendingOriginChange: (address: String, newProtocol: APIProtocolType?)?
    @State var apiKeyInput: String = ""
    @State var revealAPIKey: Bool = false
    @State var keyCoordinator: APIKeySaveCoordinator?
    @FocusState var isAPIKeyFocused: Bool
    @State var catalog = ProviderModelCatalog()
    @State var isPinging: Bool = false
    @State var selectedProbeModelID: String?
    @State var fetchBannerMessage: String?
    @State var fetchBannerIsError: Bool = false
    @State var modelSearchText: String = ""
    @State var modelFilter: ModelListFilter = .all
    @State var isReorderingModels: Bool = false
    @State var pricingModel: ModelSpec?
    @State var inspectedModel: InspectedModelID?

    @State var showMoreConnectionSettings: Bool = false
    @State var showAppearanceSheet: Bool = false
    @State var shareAccessEnabled: Bool = false
    @State var shareAccessError: String?

    @State var showAddModelSheet: Bool = false
    @State var newModelID: String = ""
    @State var newModelDisplayName: String = ""
    @State var newModelVision: Bool = true
    @State var newModelReasoning: Bool = false

    @State var showHeaderEditorSheet: Bool = false
    @State var editingHeaderID: UUID?
    @State var newHeaderKey: String = ""
    @State var newHeaderValue: String = ""
    @State var newHeaderIsSecret: Bool = false

    @State var extraAPIKeys: [String] = []
    @State var showAddExtraKeySheet: Bool = false
    @State var newExtraKeyInput: String = ""
    @State var idleTimeoutSelection: Int = 0
    @State var balanceStore = ProviderBalanceStore.shared
    @State var cooldownTick: Int = 0
    @State var keyProbeStatus: [String: (ok: Bool, text: String)] = [:]
    @State var probingKeyDigest: String?
    @State var editingLabelKeyRaw: String?
    @State var keyLabelDraft: String = ""

    var activePoolKeyCount: Int {
        var seen = Set<String>()
        let all = [apiKeyInput] + extraAPIKeys
        for raw in all {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { seen.insert(t) }
        }
        return seen.count
    }

    var mismatchedIssuer: ProviderTemplate? {
        ProviderTemplate.mismatchedIssuer(apiKey: apiKeyInput, baseURL: provider.baseURL)
    }

    var catalogRequest: ModelCatalogRequest {
        guard editsCurrentAccount else { return ModelCatalogRequest(protocolType: provider.protocolType, baseURL: "", apiKey: "") }
        return ModelCatalogRequest(protocolType: provider.protocolType, baseURL: provider.baseURL,
                            apiKey: LLMHTTPPolicy.sanitizedAPIKey(apiKeyInput),
                            extraKeys: extraAPIKeys, headers: provider.resolvedCustomHeaders)
    }

    var setupSelection: String {
        let enabled = provider.enabledModels
        if let setupModelID, enabled.contains(where: { $0.id == setupModelID }) { return setupModelID }
        return enabled.first?.id ?? ""
    }

    var activeProbeSpec: ModelSpec? {
        let enabled = provider.enabledModels
        if let selectedProbeModelID, let hit = enabled.first(where: { $0.id == selectedProbeModelID }) {
            return hit
        }
        return enabled.first
    }

    var isReadyWithDraftKey: Bool {
        if provider.isReadyForChat { return true }
        guard provider.isEnabled, !provider.enabledModels.isEmpty,
              let url = try? EndpointResolver.chatEndpoint(baseURL: provider.baseURL, protocolType: provider.protocolType),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              !NetworkLocation.isInsecureServiceURL(provider.baseURL) else { return false }
        return activePoolKeyCount > 0
    }

    var unlistedCount: Int {
        provider.models.filter { $0.catalogStatus == .unlisted }.count
    }

    var freeModelCount: Int {
        provider.models.filter { Self.isFreeModel($0) }.count
    }

    static func isFreeModel(_ spec: ModelSpec) -> Bool {
        if spec.id.lowercased().hasSuffix(":free") { return true }
        guard let input = spec.inputPricePerMillion, let output = spec.outputPricePerMillion else { return false }
        return input == 0 && output == 0
    }

    var canReorderModels: Bool {
        modelFilter == .all && modelSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && provider.models.count > 1
    }

    var filteredModels: [ModelSpec] {
        let q = modelSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return provider.models.filter { spec in
            let matchesFilter: Bool = {
                switch modelFilter {
                case .all: return true
                case .enabled: return spec.isSelectable
                case .vision: return spec.supportsVision && spec.catalogStatus != .unlisted
                case .reasoning: return spec.supportsReasoning && spec.catalogStatus != .unlisted
                case .free: return Self.isFreeModel(spec)
                case .unlisted: return spec.catalogStatus == .unlisted
                }
            }()
            guard matchesFilter else { return false }
            guard !q.isEmpty else { return true }
            return spec.id.lowercased().contains(q) || spec.displayName.lowercased().contains(q)
        }
    }

    var body: some View {
        Form {
            if onVerifiedModel != nil {
                firstSetupSections
            } else {
                fullSettingsSections
            }
        }
        .accessibilityIdentifier("provider.detail.form")
        .environment(\.editMode, .constant(isReorderingModels && canReorderModels ? .active : .inactive))
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .disabled(onVerifiedModel != nil && isPinging)
        .onChange(of: catalogRequest) { _, _ in
            catalog.reset()
            fetchBannerMessage = nil
        }
        .onChange(of: canReorderModels) { _, allowed in
            if !allowed && isReorderingModels {
                isReorderingModels = false
            }
        }
        .onDisappear {
            catalog.reset()
            flushPendingAPIKey()
            setupTask?.cancel()
        }
        .navigationTitle(provider.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            editingCredentialID = provider.credentialID
            let loaded = provider.apiKey
            let loadedExtras = provider.extraAPIKeys
            ensureKeyCoordinator().resetInitial(loaded)
            apiKeyInput = loaded
            extraAPIKeys = loadedExtras
            idleTimeoutSelection = provider.idleTimeoutSeconds
            keySaved = !loaded.isEmpty || !loadedExtras.isEmpty
            shareAccessEnabled = SystemIntegration.shared.isEnabled(provider)
        }
        .onChange(of: SystemIntegration.destinationDigest(for: provider)) {
            shareAccessEnabled = SystemIntegration.shared.isEnabled(provider)
        }
        .sheet(isPresented: $showAddModelSheet) {
            addModelSheet
        }
        .sheet(isPresented: $showHeaderEditorSheet) {
            headerEditorSheet
        }
        .sheet(isPresented: $showAddExtraKeySheet) {
            addExtraKeySheet
        }
        .sheet(isPresented: $showAppearanceSheet) {
            appearanceEditorSheet
        }
        .sheet(item: $pricingModel) { spec in
            ModelPricingSheet(provider: provider, modelID: spec.id)
        }
        .sheet(item: $inspectedModel) { item in
            ModelInspectorSheet(provider: provider, modelID: item.id)
        }
        .alert(
            "设置 Key 备注标签",
            isPresented: Binding(
                get: { editingLabelKeyRaw != nil },
                set: { if !$0 { editingLabelKeyRaw = nil; keyLabelDraft = "" } }
            )
        ) {
            TextField("例如：主力按量号、免费号 B", text: $keyLabelDraft)
            Button("取消", role: .cancel) {
                editingLabelKeyRaw = nil
                keyLabelDraft = ""
            }
            Button("保存") {
                if let rawKey = editingLabelKeyRaw {
                    ProviderConnectionSettingsStore.shared.setKeyLabel(keyLabelDraft, for: rawKey, providerID: provider.id)
                    cooldownTick &+= 1
                }
                editingLabelKeyRaw = nil
                keyLabelDraft = ""
            }
        } message: {
            Text("备注仅与密钥摘要关联保存在本机，方便在多 Key 轮询池中区分账号用途。")
        }
        .task(id: "\(provider.id.uuidString)-\(activePoolKeyCount)") {
            while !Task.isCancelled {
                let cooling = APIKeyPoolRouter.shared.coolingKeyCount(
                    keys: [apiKeyInput] + extraAPIKeys,
                    protocolType: provider.protocolType,
                    baseURL: provider.baseURL
                )
                if cooling > 0 {
                    cooldownTick &+= 1
                    try? await Task.sleep(for: .seconds(1))
                } else {
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }
}
