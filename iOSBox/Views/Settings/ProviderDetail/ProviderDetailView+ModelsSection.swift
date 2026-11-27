import SwiftData
import SwiftUI
import UIKit

extension ProviderDetailView {
    @ViewBuilder
    var modelsManagementSection: some View {
        Section {
            if onVerifiedModel == nil {
                ModelCatalogRefreshButton(catalog: catalog, request: catalogRequest, refresh: { refreshModels() })
                    .disabled(isPinging)
            }

            if onVerifiedModel == nil, let probeSpec = activeProbeSpec {
                modelsProbeRow(probeSpec)
            }

            Button {
                newModelID = ""
                newModelDisplayName = ""
                newModelVision = true
                newModelReasoning = false
                showAddModelSheet = true
            } label: {
                Label("手动添加模型 ID", systemImage: "plus")
            }

            if let banner = fetchBannerMessage {
                HStack(spacing: 8) {
                    Image(systemName: fetchBannerIsError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                        .foregroundStyle(fetchBannerIsError ? .red : .green)
                    Text(banner)
                        .font(.caption)
                        .foregroundStyle(fetchBannerIsError ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                }
            }

            if provider.models.count > 5 || modelFilter != .all {
                modelsFilterBar
            }

            if filteredModels.isEmpty && !provider.models.isEmpty {
                HStack {
                    Text("当前筛选下无匹配模型")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重置筛选") {
                        modelFilter = .all
                        modelSearchText = ""
                    }
                    .font(.footnote)
                    .buttonStyle(.borderless)
                }
            }

            ForEach(filteredModels) { spec in
                modelConfigRow(spec)
            }
            .onDelete { offsets in
                MainActor.assumeIsolated {
                    let idsToDelete = offsets.map { filteredModels[$0].id }
                    var updated = provider.models
                    updated.removeAll { idsToDelete.contains($0.id) }
                    provider.models = updated
                    try? modelContext.save()
                }
            }
            .onMove(perform: canReorderModels ? { offsets, dest in
                MainActor.assumeIsolated { moveModels(from: offsets, to: dest) }
            } : nil)
        } header: {
            modelsManagementHeader
        } footer: {
            Text("点击模型名称可修改显示别名与单独测速；启用后的模型会出现在对话切换器与并发对比列表中。左滑可删除模型。")
        }
    }

    @ViewBuilder
    func modelsProbeRow(_ probeSpec: ModelSpec) -> some View {
        HStack(spacing: 8) {
            Button {
                Task { await pingProviderModel(probeSpec) }
            } label: {
                HStack {
                    if isPinging {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在测速验证…")
                    } else {
                        Image(systemName: "bolt.horizontal.circle")
                        Text("测试连通性与首字测速 (\(probeSpec.displayName))")
                            .lineLimit(1)
                    }
                }
            }
            .disabled(isPinging || catalog.isLoading || mismatchedIssuer != nil)

            if provider.enabledModels.count > 1 {
                Spacer()
                Menu {
                    ForEach(provider.enabledModels) { candidate in
                        Button {
                            selectedProbeModelID = candidate.id
                            Task { await pingProviderModel(candidate) }
                        } label: {
                            HStack {
                                Text(verbatim: candidate.displayName)
                                if candidate.id == probeSpec.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text("换模型测")
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isPinging || catalog.isLoading || mismatchedIssuer != nil)
            }
        }
    }

    @ViewBuilder
    var modelsFilterBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("在 \(provider.models.count) 个模型中搜索…", text: $modelSearchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !modelSearchText.isEmpty {
                    Button {
                        modelSearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterChip(.all, title: String(localized: "全部 (\(provider.models.count))"))
                    filterChip(.enabled, title: String(localized: "已启用 (\(provider.enabledModels.count))"))
                    filterChip(.vision, title: String(localized: "识图"))
                    filterChip(.reasoning, title: String(localized: "思考"))
                    if freeModelCount > 0 || modelFilter == .free {
                        filterChip(.free, title: String(localized: "免费 (\(freeModelCount))"))
                    }
                    if unlistedCount > 0 || modelFilter == .unlisted {
                        filterChip(.unlisted, title: String(localized: "已下架 (\(unlistedCount))"))
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    var modelsManagementHeader: some View {
        HStack {
            Text("模型列表（已启用 \(provider.enabledModels.count)/\(provider.models.count)）")
            Spacer()
            if canReorderModels {
                Button(isReorderingModels ? String(localized: "完成排序") : String(localized: "排序")) {
                    isReorderingModels.toggle()
                }
                .font(.caption)
                .padding(.trailing, 8)
            }
            if !provider.models.isEmpty {
                modelsBatchMenu
            }
        }
    }

    @ViewBuilder
    var modelsBatchMenu: some View {
        Menu {
            if provider.models.count > 4 {
                Button("仅保留推荐常用模型") {
                    let recommended = Set(
                        ClipboardProviderParser.pickRecommendedStarterModels(
                            from: provider.models,
                            protocolType: provider.protocolType,
                            limit: 4
                        ).map(\.id)
                    )
                    guard !recommended.isEmpty else { return }
                    provider.models = provider.models.map {
                        var m = $0
                        if m.catalogStatus != .unlisted {
                            m.isEnabled = recommended.contains(m.id)
                        }
                        return m
                    }
                    try? modelContext.save()
                    fetchBannerIsError = false
                    fetchBannerMessage = String(localized: "已精简启用 \(provider.enabledModels.count) 个推荐模型。")
                }
                Divider()
            }
            Button("全部启用") {
                provider.models = provider.models.map {
                    var m = $0
                    m.isEnabled = true
                    return m
                }
                try? modelContext.save()
            }
            Button("全部停用") {
                provider.models = provider.models.map {
                    var m = $0
                    m.isEnabled = false
                    return m
                }
                try? modelContext.save()
            }
            Divider()
            Button("自动匹配主流参考单价") {
                var matchedCount = 0
                var updatedSpecs: [ModelSpec] = []
                provider.models = provider.models.map { spec in
                    var copy = spec
                    if copy.inputPricePerMillion == nil && copy.audioRates == nil,
                       let preset = ModelPricingCatalog.match(modelID: copy.id, baseURL: provider.baseURL) {
                        ModelPricingCatalog.apply(preset, to: &copy)
                        updatedSpecs.append(copy)
                        matchedCount += 1
                    }
                    return copy
                }
                if !updatedSpecs.isEmpty,
                   let existingRecords = try? modelContext.fetch(FetchDescriptor<RequestRecord>()) {
                    for spec in updatedSpecs {
                        _ = RequestLedger.backfillUnpricedRecords(
                            in: existingRecords,
                            providerID: provider.id,
                            modelID: spec.id,
                            spec: spec
                        )
                    }
                }
                try? modelContext.save()
                fetchBannerIsError = false
                fetchBannerMessage = String(localized: "已为 \(matchedCount) 个未设价模型填入参考单价。")
            }
            if unlistedCount > 0 {
                Divider()
                Button(role: .destructive) {
                    let removed = unlistedCount
                    provider.models = provider.models.filter { $0.catalogStatus != .unlisted }
                    if modelFilter == .unlisted { modelFilter = .all }
                    try? modelContext.save()
                    fetchBannerIsError = false
                    fetchBannerMessage = String(localized: "已清理 \(removed) 个已下架模型。")
                } label: {
                    Label("清理已下架模型 (\(unlistedCount))", systemImage: "trash")
                }
            }
        } label: {
            Text("批量操作")
                .frame(minHeight: DS.TouchTarget.minimum + 2)
                .contentShape(Rectangle())
        }
        .font(.caption)
    }

    func filterChip(_ filter: ModelListFilter, title: String) -> some View {
        let selected = modelFilter == filter
        return Button {
            modelFilter = filter
        } label: {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : .primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(selected ? Color.accentColor : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    func moveModels(from source: IndexSet, to destination: Int) {
        var updated = provider.models
        updated.move(fromOffsets: source, toOffset: destination)
        provider.models = updated
        try? modelContext.save()
    }

    func moveModelToTop(id: String) {
        var updated = provider.models
        guard let idx = updated.firstIndex(where: { $0.id == id }), idx > 0 else { return }
        let item = updated.remove(at: idx)
        updated.insert(item, at: 0)
        provider.models = updated
        try? modelContext.save()
    }

    @ViewBuilder
    func modelConfigRow(_ spec: ModelSpec) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    inspectedModel = InspectedModelID(id: spec.id)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(spec.displayName)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(spec.isSelectable ? .primary : .secondary)
                            if !spec.isSelectable {
                                if spec.supportsReasoning {
                                    Image(systemName: "brain")
                                        .font(.caption2)
                                        .foregroundStyle(.purple.opacity(0.8))
                                }
                                if spec.supportsVision {
                                    Image(systemName: "eye")
                                        .font(.caption2)
                                        .foregroundStyle(.blue.opacity(0.8))
                                }
                                if Self.isFreeModel(spec) {
                                    DSBadge(text: String(localized: "免费"), style: .tinted(.green))
                                }
                            }
                        }
                        if spec.id != spec.displayName {
                            Text(spec.id)
                                .font(.caption2.monospaced())
                                .foregroundStyle(spec.isSelectable ? .primary : .secondary)
                        }
                        ModelMediaSummary(capabilities: spec.mediaCapabilities(baseURL: provider.baseURL))
                        if spec.catalogStatus == .unlisted {
                            Text("已移出可选列表，可手动启用").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum + 2, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("provider.inspect.\(spec.id)")

                Toggle("启用 \(spec.displayName)", isOn: Binding(
                    get: { spec.isSelectable },
                    set: { newVal in
                        updateModel(id: spec.id) {
                            $0.isEnabled = newVal
                            if newVal && $0.catalogStatus == .unlisted { $0.catalogStatus = .manual }
                        }
                    }
                ))
                .labelsHidden()
            }

            if spec.isSelectable {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 0) { modelConfigActions(spec) }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { modelConfigActions(spec) }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 0) { modelConfigActions(spec) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                inspectedModel = InspectedModelID(id: spec.id)
            } label: {
                Label("编辑别名与单独测速…", systemImage: "slider.horizontal.3")
            }
            Button {
                pricingModel = spec
            } label: {
                Label("设置单价…", systemImage: "creditcard")
            }
            if provider.models.first?.id != spec.id {
                Button {
                    moveModelToTop(id: spec.id)
                } label: {
                    Label("移至列表顶部", systemImage: "arrow.up.to.line")
                }
            }
            Divider()
            Button(role: .destructive) {
                provider.models = provider.models.filter { $0.id != spec.id }
                try? modelContext.save()
            } label: {
                Label("删除模型", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    func modelConfigActions(_ spec: ModelSpec) -> some View {
        let rates = ModelPricingDisplay.configuredRates(for: spec)
        let price = rates.map {
            "\($0.currency) \(ModelPricingDisplay.rateText($0.input))/\(ModelPricingDisplay.rateText($0.output))"
        } ?? ModelPricingDisplay.label(for: spec)
        Button { pricingModel = spec } label: {
            Label(price, systemImage: "creditcard")
                .labelStyle(.titleAndIcon)
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: dynamicTypeSize.isAccessibilitySize)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .frame(minWidth: DS.TouchTarget.minimum + 2, minHeight: DS.TouchTarget.minimum + 2)
                .background(rates == nil ? Color.secondary.opacity(0.08) : Color.green.opacity(0.12), in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("\(spec.displayName) 的单价：\(price)"))

        Button { updateModel(id: spec.id) { $0.supportsVision.toggle() } } label: {
            Label("识图", systemImage: spec.supportsVision ? "eye.fill" : "eye.slash")
                .labelStyle(.titleAndIcon)
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: dynamicTypeSize.isAccessibilitySize)
                .font(.caption2.weight(.medium)).foregroundStyle(.primary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .frame(minWidth: DS.TouchTarget.minimum + 2, minHeight: DS.TouchTarget.minimum + 2)
                .background(spec.supportsVision ? Color.blue.opacity(0.12) : Color.secondary.opacity(0.08), in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("\(spec.displayName) 的识图能力"))
        .accessibilityValue(spec.supportsVision ? Text("已开启") : Text("已关闭"))

        Button { updateModel(id: spec.id) { $0.supportsReasoning.toggle() } } label: {
            HStack(spacing: 4) {
                Label("思考链", systemImage: "brain")
                    .labelStyle(.titleAndIcon)
                Image(systemName: spec.supportsReasoning ? "checkmark.circle.fill" : "circle")
                    .accessibilityHidden(true)
            }
            .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: dynamicTypeSize.isAccessibilitySize)
            .font(.caption2.weight(.medium)).foregroundStyle(.primary)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .frame(minWidth: DS.TouchTarget.minimum + 2, minHeight: DS.TouchTarget.minimum + 2)
            .background(spec.supportsReasoning ? Color.purple.opacity(0.12) : Color.secondary.opacity(0.08), in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("\(spec.displayName) 的思考能力"))
        .accessibilityValue(spec.supportsReasoning ? Text("已开启") : Text("已关闭"))
    }
    func updateModel(id: String, mutate: (inout ModelSpec) -> Void) {
        var copy = provider.models
        guard let idx = copy.firstIndex(where: { $0.id == id }) else { return }
        mutate(&copy[idx])
        provider.models = copy
        try? modelContext.save()
    }

    func chooseSetupModel(_ model: ModelSpec) {
        let previous = provider.models
        guard let index = previous.firstIndex(where: { $0.id == model.id }) else { return }
        if !previous[index].isEnabled || index != 0 {
            var updated = previous
            var selected = updated.remove(at: index)
            selected.isEnabled = true
            updated.insert(selected, at: 0)
            provider.models = updated
            do { try modelContext.save() } catch {
                provider.models = previous
                saveError = error.localizedDescription
                return
            }
        }
        setupModelID = model.id
    }

    func refreshModels() {
        let request = catalogRequest
        fetchBannerMessage = nil
        catalog.refresh(request: request, onSuccess: { live in
            guard request == catalogRequest, provider.modelContext != nil, !provider.isDeleted else { throw CancellationError() }
            let added = try ProviderModelCatalog.save(live, to: provider, in: modelContext)
            fetchBannerIsError = false
            fetchBannerMessage = String(localized: "连接正常，共同步 \(live.count) 个可用模型（新增 \(added) 个）。")
        })
    }
}
