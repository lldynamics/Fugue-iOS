import SwiftUI
import SwiftData
import FugueCore
import FuguePersistence

enum ModelPricingDisplay {
    static func rateText(_ rate: Double) -> String {
        if rate > 0 && rate < 0.000001 {
            return rate.formatted(.number.notation(.scientific).precision(.significantDigits(1...6)))
        }
        return rate.formatted(.number.precision(.significantDigits(1...6)))
    }

    static func configuredRates(for model: ModelSpec) -> (currency: String, input: Double, output: Double)? {
        guard let input = RequestRecord.validPrice(model.inputPricePerMillion),
              let output = RequestRecord.validPrice(model.outputPricePerMillion),
              let currency = model.priceCurrency, RequestRecord.currencies.contains(currency) else { return nil }
        return (currency, input, output)
    }

    /// True when the row has something meaningful to show (a configured or routed price).
    static func hasPriceLabel(_ model: ModelSpec) -> Bool {
        model.priceSource == .variableRoute || configuredRates(for: model) != nil
    }

    static func label(for model: ModelSpec) -> String {
        if model.priceSource == .variableRoute { return String(localized: "按实际路由计费") }
        guard let rates = configuredRates(for: model) else { return String(localized: "单价未完整设置") }
        let input = rateText(rates.input)
        let output = rateText(rates.output)
        if model.priceSource == .openAIShortContext {
            return String(localized: "\(rates.currency) 输入 \(input) / 输出 \(output) · 每百万 Token（短上下文）")
        }
        return String(localized: "\(rates.currency) 输入 \(input) / 输出 \(output) · 每百万 Token")
    }
}

enum ModelPickerCapabilityFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case reasoning
    case vision
    case longContext
    case starred

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return String(localized: "全部能力")
        case .reasoning: return String(localized: "支持思考")
        case .vision: return String(localized: "支持识图")
        case .longContext: return String(localized: "长文本 200K+")
        case .starred: return String(localized: "常用置顶")
        }
    }

    var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .reasoning: return "brain"
        case .vision: return "eye"
        case .longContext: return "doc.text.magnifyingglass"
        case .starred: return "star.fill"
        }
    }

    func matches(spec: ModelSpec, providerBaseURL: String) -> Bool {
        switch self {
        case .all:
            return true
        case .reasoning:
            return spec.supportsReasoning
        case .vision:
            return spec.supportsVision || spec.mediaCapabilities(baseURL: providerBaseURL)[.imageInput] == true
        case .longContext:
            return ContextWindowCatalog.contextLimit(for: spec.id) >= 200_000
        case .starred:
            return spec.isStarred
        }
    }
}

struct ModelPickerSheet: View {
    private typealias ModelEntry = (provider: ProviderConfig, spec: ModelSpec, target: ResolvedModelTarget)

    private struct InspectedEntry: Identifiable {
        let provider: ProviderConfig
        let modelID: String
        var id: String { "\(provider.id.uuidString)::\(modelID)" }
    }

    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    let directory: ChatModelDirectory
    @Bindable var conversation: Conversation
    var draft = ChatDraft()
    var requestOptions = ComposerRequestOptions()
    var applyBudget: ((TurnBudget?) -> Void)?
    let selectSingle: (ResolvedModelTarget) throws -> Void
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.usesPhoneWorkspace) private var usesPhoneWorkspace

    @State private var showingSetup = false
    @State private var showsPricingHelp = false
    @State private var verified: ResolvedModelTarget?
    @State private var selectionError: String?
    @State private var searchText: String = ""
    @State private var capabilityFilter: ModelPickerCapabilityFilter = .all
    @State private var preferences = AppPreferences.shared
    @State private var configuredProviders: [ProviderConfig] = []
    @State private var pricingEntry: InspectedEntry?
    @State private var inspectorEntry: InspectedEntry?

    private func enabledEntries() -> [ModelEntry] {
        configuredProviders.flatMap { provider in provider.enabledModels.map { (provider, $0, provider.makeTarget(for: $0)) } }
    }

    private func recentEntries(from allEntries: [ModelEntry], excluding favoriteIDs: Set<String>) -> [ModelEntry] {
        let map = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.target.id, $0) })
        return preferences.recentModelIDs.compactMap { id in favoriteIDs.contains(id) ? nil : map[id] }.prefix(5).map { $0 }
    }

    private var recommendations: some View {
        ModelRecommendation(providers: configuredProviders, conversation: conversation, draft: draft,
                            requestOptions: requestOptions, applyBudget: applyBudget, choose: choose)
    }

    var body: some View {
        let normalizedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isSearching = !normalizedQuery.isEmpty
        let isFiltering = isSearching || capabilityFilter != .all
        let allEntries = isFiltering ? [] : enabledEntries()
        let favorites = isFiltering ? [] : allEntries.filter { $0.spec.isStarred }
        let recents = isFiltering ? [] : recentEntries(from: allEntries, excluding: Set(favorites.map(\.target.id)))
        // Count each provider/model pair once, even if it also appears in a quick list.
        let unpricedCount = configuredProviders.reduce(0) { count, provider in
            count + filterModels(provider.enabledModels, query: normalizedQuery, providerBaseURL: provider.baseURL)
                .filter { !ModelPricingDisplay.hasPriceLabel($0) }.count
        }

        NavigationStack {
            Group {
                if configuredProviders.isEmpty {
                    ContentUnavailableView {
                        Label("尚未配置可用的 API", systemImage: "server.rack")
                    } description: {
                        Text("选择服务商并验证连接后，即可在当前对话使用模型。")
                    } actions: {
                        configureButton.buttonStyle(.borderedProminent)
                    }
                    .background(usesPhoneWorkspace ? DS.Surface.canvas : DS.Surface.grouped)
                } else {
                    List {
                        if capabilityFilter != .all {
                            Section {
                                HStack(spacing: DS.Spacing.sm) {
                                    Label(capabilityFilter.title, systemImage: capabilityFilter.systemImage)
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(preferences.accentTheme.readableText)
                                    Spacer()
                                    Button("清除筛选") {
                                        capabilityFilter = .all
                                    }
                                    .font(.caption.weight(.medium))
                                    .buttonStyle(.borderless)
                                    .accessibilityIdentifier("modelPicker.clearFilter")
                                }
                            }
                            .listRowBackground(preferences.accentTheme.softFill)
                        }
                        if !isFiltering { recommendations }
                        if isFiltering && configuredProviders.allSatisfy({ filterModels($0.models.filter { $0.catalogStatus != .unlisted }, query: normalizedQuery, providerBaseURL: $0.baseURL).isEmpty }) {
                            Section {
                                ContentUnavailableView {
                                    Label("没有匹配的模型", systemImage: "magnifyingglass")
                                } description: {
                                    Text(capabilityFilter == .all
                                         ? String(localized: "请尝试其他模型名称或 ID。")
                                         : String(localized: "当前筛选条件下没有可用模型，可切换或清除能力筛选。"))
                                } actions: {
                                    Button("清除搜索") {
                                        searchText = ""
                                        capabilityFilter = .all
                                    }
                                    .buttonStyle(.bordered)
                                }
                                .accessibilityIdentifier("modelPicker.noMatches")
                            }
                        }

                        if !isFiltering && !favorites.isEmpty {
                            quickAccessSection("常用置顶", systemImage: "star.fill", entries: favorites)
                        }
                        if !isFiltering && !recents.isEmpty {
                            quickAccessSection("最近使用", systemImage: "clock.arrow.circlepath", entries: recents)
                        }

                        ForEach(configuredProviders) { provider in
                            let filteredModels = filterModels(provider.enabledModels, query: normalizedQuery, providerBaseURL: provider.baseURL)
                            let discoverable = filterModels(provider.models.filter { !$0.isEnabled && $0.catalogStatus != .unlisted }, query: normalizedQuery, providerBaseURL: provider.baseURL)
                            if !filteredModels.isEmpty || !discoverable.isEmpty || !isFiltering {
                                Section {
                                    if filteredModels.isEmpty && discoverable.isEmpty {
                                        Text("暂无可选模型，请刷新列表。").foregroundStyle(DS.Surface.inkSecondary)
                                    }
                                    ForEach(filteredModels) { spec in
                                        let target = provider.makeTarget(for: spec)
                                        modelRow(target: target, spec: spec, provider: provider, showProviderSubtitle: false)
                                    }
                                    if !discoverable.isEmpty {
                                        if isFiltering || filteredModels.isEmpty {
                                            discoveredRows(discoverable, provider: provider)
                                        } else {
                                            DisclosureGroup("更多可启用模型（\(discoverable.count)）") {
                                                discoveredRows(discoverable, provider: provider)
                                            }
                                        }
                                    }
                                } header: {
                                    HStack(spacing: DS.Spacing.xs) {
                                        Circle()
                                            .fill(Color(hex: provider.accentHex))
                                            .frame(width: 8, height: 8)
                                        Text(provider.name).foregroundStyle(DS.Surface.inkSecondary)
                                        Spacer()
                                        if directory.catalogs[provider.id]?.isLoading == true {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Button { directory.refresh(provider, in: modelContext) } label: {
                                                Image(systemName: "arrow.clockwise")
                                                    .foregroundStyle(preferences.accentTheme.readableText)
                                                    .frame(width: DS.TouchTarget.minimum + 2, height: DS.TouchTarget.minimum + 2)
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel(Text("刷新 \(provider.name) 的模型列表"))
                                        }
                                    }
                                } footer: {
                                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                                        if directory.catalogs[provider.id]?.isLoading == true {
                                            Text("正在刷新模型列表…")
                                        } else if directory.catalogs[provider.id]?.error != nil {
                                            Text("刷新失败，显示已保存的模型。")
                                        } else if directory.catalogs[provider.id]?.models != nil {
                                            Text("已刷新，显示已启用的模型。")
                                        }
                                    }
                                    .foregroundStyle(DS.Surface.inkSecondary)
                                }
                                .listRowBackground(DS.Surface.card)
                            }
                        }
                        if unpricedCount > 0 {
                            Text("\(unpricedCount) 个模型单价未完整设置，费用暂不计入统计。")
                                .font(.footnote)
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .listRowBackground(Color.clear)
                                .accessibilityIdentifier("modelPicker.missingPrices")
                        }
                        if !isFiltering {
                            pricingHelp.listRowBackground(DS.Surface.card)
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .background(usesPhoneWorkspace ? DS.Surface.canvas : DS.Surface.grouped)
                    .searchable(text: $searchText, prompt: "搜索模型名称或 ID")
                }
            }
            .navigationTitle("切换对话模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if !configuredProviders.isEmpty {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Menu {
                            ForEach(ModelPickerCapabilityFilter.allCases) { filter in
                                Button {
                                    capabilityFilter = filter
                                    preferences.triggerSelectionHaptic()
                                } label: {
                                    if capabilityFilter == filter {
                                        Label(filter.title, systemImage: "checkmark")
                                    } else {
                                        Label(filter.title, systemImage: filter.systemImage)
                                    }
                                }
                            }
                        } label: {
                            Label(
                                capabilityFilter == .all ? String(localized: "按能力筛选") : capabilityFilter.title,
                                systemImage: capabilityFilter == .all
                                    ? "line.3.horizontal.decrease.circle"
                                    : "line.3.horizontal.decrease.circle.fill"
                            )
                        }
                        .accessibilityIdentifier("modelPicker.capabilityFilter")

                        configureButton
                    }
                }
            }
            .sheet(isPresented: $showingSetup, onDismiss: finishSetup) {
                FirstModelSetupSheet { verified = $0 }
            }
            .sheet(item: $pricingEntry) { item in
                ModelPricingSheet(provider: item.provider, modelID: item.modelID)
            }
            .sheet(item: $inspectorEntry) { item in
                ModelInspectorSheet(provider: item.provider, modelID: item.modelID)
            }
            .alert("操作失败", isPresented: Binding(get: { selectionError != nil }, set: { if !$0 { selectionError = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(verbatim: selectionError ?? "") }
            .onAppear {
                reloadProviders()
            }
            .onChange(of: SystemIntegration.fingerprint(providers)) { reloadProviders() }
            .onReceive(NotificationCenter.default.publisher(for: .iosBoxCredentialsChanged)) { _ in reloadProviders() }
        }
    }

    private var pricingHelp: some View {
        Section {
            Button {
                showsPricingHelp.toggle()
            } label: {
                HStack {
                    Text("模型能力与计费")
                    Spacer()
                    Image(systemName: showsPricingHelp ? "chevron.up" : "chevron.down")
                        .font(.caption)
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(preferences.accentTheme.readableText)
                .frame(minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("modelPicker.pricingHelp")
            if showsPricingHelp {
                Text("模型能力可能根据名称推测。点按模型旁的详情按钮可核对能力标记、设置单价。费用统计仅供参考。")
                    .font(.footnote)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var configureButton: some View {
        Button { showingSetup = true } label: { Label("连接模型", systemImage: "plus.circle") }
            .accessibilityIdentifier("modelPicker.configure")
    }

    private func quickAccessSection(_ title: LocalizedStringKey, systemImage: String, entries: [ModelEntry]) -> some View {
        Section {
            ForEach(entries, id: \.target.id) { entry in
                modelRow(target: entry.target, spec: entry.spec, provider: entry.provider, showProviderSubtitle: true)
            }
        } header: {
            Label(title, systemImage: systemImage).foregroundStyle(DS.Surface.inkSecondary)
        }
        .listRowBackground(DS.Surface.card)
    }

    private func capabilityTag(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(DS.Surface.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, DS.Spacing.xs)
            .padding(.vertical, 2)
            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.xs))
    }

    @ViewBuilder
    private func localTags(reasoning: Bool, vision: Bool) -> some View {
        if reasoning { capabilityTag("思考（本地标记）") }
        if vision { capabilityTag("识图（本地标记）") }
    }

    private func finishSetup() {
        guard let target = verified else { return }
        verified = nil
        reloadProviders()
        choose(target)
    }

    private func choose(_ target: ResolvedModelTarget) {
        do {
            try selectSingle(target)
            preferences.recordRecentModel(target)
            preferences.triggerSelectionHaptic()
            dismiss()
        } catch { selectionError = error.localizedDescription }
    }

    private func validTargets(_ selected: [ResolvedModelTarget]) -> [ResolvedModelTarget] {
        let ready = ProviderConfig.readyTargets(in: providers)
        return selected.compactMap { target in ready.first { $0.id == target.id } }
    }

    private func reloadProviders() {
        configuredProviders = providers.filter(\.hasConfiguredChatAPI)
        directory.update(configured: configuredProviders, in: modelContext)
    }

    @ViewBuilder
    private func modelRow(target: ResolvedModelTarget, spec: ModelSpec, provider: ProviderConfig, showProviderSubtitle: Bool) -> some View {
        let media = spec.mediaCapabilities(baseURL: provider.baseURL)
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isSelected = conversation.primaryTarget?.id == target.id && !conversation.isGroupMode

        HStack(spacing: DS.Spacing.xxs) {
            Button {
                guard let target = validTargets([target]).first else { reloadProviders(); return }
                choose(target)
            } label: {
                HStack(spacing: DS.Spacing.sm) {
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Text(target.modelDisplayName)
                            .font(.body.weight(isSelected ? .bold : .medium))
                            .foregroundStyle(isSelected ? preferences.accentTheme.readableText : Color.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        let localVision = target.supportsVision && media[.imageInput] == nil
                        if target.supportsReasoning || localVision {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: DS.Spacing.xs) {
                                    localTags(reasoning: target.supportsReasoning, vision: localVision)
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                                    localTags(reasoning: target.supportsReasoning, vision: localVision)
                                }
                            }
                        }

                        ModelMediaSummary(capabilities: media)
                        if ContextWindowCatalog.contextLimit(for: spec.id) >= 200_000 {
                            capabilityTag("长文本（估算）")
                        }
                        // Raw IDs only help while searching; otherwise they are noise next to the display name.
                        if showProviderSubtitle {
                            Text(verbatim: isSearching ? "\(provider.name) · \(target.modelID)" : provider.name)
                                .font(.caption2)
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .lineLimit(1)
                        } else if isSearching && target.modelID != target.modelDisplayName {
                            Text(target.modelID)
                                .font(.caption2.monospaced())
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                        // Missing prices are summarized once in the section footer instead of on every row.
                        if ModelPricingDisplay.hasPriceLabel(spec) && !showProviderSubtitle {
                            Text(ModelPricingDisplay.label(for: spec))
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Spacer()

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(preferences.accentTheme.readableText)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("modelPicker.select.\(target.modelID)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Button {
                inspectorEntry = InspectedEntry(provider: provider, modelID: spec.id)
            } label: {
                Image(systemName: "info.circle")
                    .foregroundStyle(preferences.accentTheme.readableText)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("模型详情与测速")
            .accessibilityValue(Text(verbatim: target.modelDisplayName))
            .accessibilityIdentifier("modelPicker.info.\(target.modelID)")

            Button {
                toggleFavorite(provider: provider, modelID: spec.id)
            } label: {
                Image(systemName: spec.isStarred ? "star.fill" : "star")
                    .font(.subheadline)
                    .foregroundStyle(spec.isStarred ? preferences.accentTheme.readableText : DS.Surface.inkSecondary)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("modelPicker.favorite.\(target.modelID)")
            .accessibilityLabel(spec.isStarred
                ? Text("取消置顶 \(provider.name) 的 \(target.modelDisplayName)")
                : Text("置顶 \(provider.name) 的 \(target.modelDisplayName)"))
        }
        .listRowBackground(isSelected ? preferences.accentTheme.softFill : DS.Surface.card)
        .contextMenu {
            Button {
                if let live = validTargets([target]).first { preferences.defaultTargetID = live.id }
            } label: {
                Label("设为默认模型", systemImage: "checkmark.seal")
            }
            Button {
                toggleFavorite(provider: provider, modelID: spec.id)
            } label: {
                Label(spec.isStarred ? String(localized: "取消常用置顶") : String(localized: "常用置顶"),
                      systemImage: spec.isStarred ? "star.slash" : "star")
            }
            Divider()
            Button {
                inspectorEntry = InspectedEntry(provider: provider, modelID: spec.id)
            } label: {
                Label("编辑模型与测速…", systemImage: "slider.horizontal.3")
            }
            Button {
                pricingEntry = InspectedEntry(provider: provider, modelID: spec.id)
            } label: {
                Label("设置单价…", systemImage: "creditcard")
            }
        }
    }

    private func discoveredRows(_ models: [ModelSpec], provider: ProviderConfig) -> some View {
        ForEach(models) { spec in
            Button {
                do {
                    let target = try ProviderModelCatalog.enable(modelID: spec.id, on: provider, in: modelContext)
                    choose(target)
                } catch { selectionError = error.localizedDescription }
            } label: {
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: spec.displayName)
                        if spec.displayName != spec.id { Text(verbatim: spec.id).font(.caption).foregroundStyle(DS.Surface.inkSecondary) }
                    }
                    Spacer()
                    Text("启用并使用").font(.caption)
                }
            }
        }
    }

    private func toggleFavorite(provider: ProviderConfig, modelID: String) {
        var list = provider.models
        guard let idx = list.firstIndex(where: { $0.id == modelID }) else { return }
        list[idx].isStarred.toggle()
        provider.models = list
        try? modelContext.save()
        preferences.triggerSelectionHaptic()
    }

    private func filterModels(_ models: [ModelSpec], query: String, providerBaseURL: String) -> [ModelSpec] {
        models.filter { spec in
            guard capabilityFilter.matches(spec: spec, providerBaseURL: providerBaseURL) else { return false }
            guard !query.isEmpty else { return true }
            return spec.id.lowercased().contains(query) || spec.displayName.lowercased().contains(query)
        }
    }
}
