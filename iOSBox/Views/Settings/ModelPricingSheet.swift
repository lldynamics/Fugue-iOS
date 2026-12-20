import SwiftUI
import SwiftData
import FugueCore
import FugueLLM
import FuguePersistence

struct ModelPricingSheet: View {
    let provider: ProviderConfig
    let modelID: String
    var defaultBackfill: Bool = false
    var showsAudioRates = false

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var modelRecords: [RequestRecord]

    init(provider: ProviderConfig, modelID: String, defaultBackfill: Bool = false, showsAudioRates: Bool = false) {
        self.provider = provider
        self.modelID = modelID
        self.defaultBackfill = defaultBackfill
        self.showsAudioRates = showsAudioRates
        let targetProviderID = provider.id
        let targetModelID = modelID
        let webSearchRaw = RequestKind.webSearch.rawValue
        let mcpRaw = RequestKind.mcpTool.rawValue
        let runningRaw = RequestStatus.running.rawValue
        let blockedRaw = RequestStatus.blocked.rawValue
        _modelRecords = Query(
            filter: #Predicate<RequestRecord> {
                $0.providerID == targetProviderID
                    && $0.modelID == targetModelID
                    && $0.kindRaw != webSearchRaw
                    && $0.kindRaw != mcpRaw
                    && $0.statusRaw != runningRaw
                    && $0.statusRaw != blockedRaw
            }
        )
    }

    @State private var input = ""
    @State private var output = ""
    @State private var cacheRead = ""
    @State private var cacheWrite = ""
    @State private var audioInput = ""
    @State private var audioOutput = ""
    @State private var cachedAudio = ""
    @State private var minute = ""
    @State private var currency = "USD"
    @State private var backfillUnpriced = false
    @State private var error: String?

    @State private var initialModel: ModelSpec?
    @State private var automaticModel: ModelSpec?
    @State private var fetchingPrice = false

    private var unpricedRecordCount: Int {
        modelRecords.filter { !$0.hasModelPricing }.count
    }

    private var isTTSModel: Bool {
        modelID.lowercased().contains("tts")
    }

    private var isAudioVoiceModel: Bool {
        let lower = modelID.lowercased()
        return showsAudioRates || initialModel?.audioRates != nil || audioRates != nil
            || lower.contains("realtime") || lower.contains("transcrib")
            || lower.contains("whisper") || lower.contains("audio") || lower.contains("live")
    }

    private var hasAnyPricingInput: Bool {
        (price(input) != nil && price(output) != nil)
            || audioRates != nil
            || (isTTSModel && price(input) != nil)
    }

    private var supportsPriceSync: Bool {
        OpenAICompatibleAdapter.isOpenRouter(provider.baseURL)
            || URLComponents(string: provider.baseURL)?.host?.lowercased() == "api.openai.com"
    }

    private func matchesFields(_ model: ModelSpec) -> Bool {
        model.inputPricePerMillion == price(input) && model.outputPricePerMillion == price(output)
            && model.cacheReadPricePerMillion == price(cacheRead) && model.cacheWritePricePerMillion == price(cacheWrite)
            && model.audioRates == audioRates && (model.priceCurrency ?? "USD") == currency
    }

    private var audioRates: PracticeAudioRates? {
        let rates = PracticeAudioRates(input: price(audioInput), output: price(audioOutput), cachedInput: price(cachedAudio), perMinute: price(minute))
        return rates == PracticeAudioRates() ? nil : rates
    }

    private var automaticSource: ModelPriceSource? {
        guard let automaticModel, matchesFields(automaticModel) else { return nil }
        return automaticModel.priceSource
    }

    private static func formatPrice(_ value: Double?) -> String {
        value.map(String.init(describing:)) ?? ""
    }

    private func applyAudioRates(_ rates: PracticeAudioRates?) {
        audioInput = Self.formatPrice(rates?.input)
        audioOutput = Self.formatPrice(rates?.output)
        cachedAudio = Self.formatPrice(rates?.cachedInput)
        minute = Self.formatPrice(rates?.perMinute)
    }

    private func loadFields(_ spec: ModelSpec) {
        input = Self.formatPrice(spec.inputPricePerMillion)
        output = Self.formatPrice(spec.outputPricePerMillion)
        cacheRead = Self.formatPrice(spec.cacheReadPricePerMillion)
        cacheWrite = Self.formatPrice(spec.cacheWritePricePerMillion)
        applyAudioRates(spec.audioRates)
        currency = spec.priceCurrency ?? "USD"
        automaticModel = spec.priceSource == .manual || spec.priceSource == nil ? nil : spec
    }

    private func fetchPrice() async {
        let baseURL = provider.baseURL
        defer { fetchingPrice = false }
        do {
            let published = try await ProviderPricing.publishedModel(id: modelID, baseURL: baseURL)
            try Task.checkCancellation()
            guard baseURL == provider.baseURL, let model = published else {
                error = String(localized: "服务商暂未提供此模型的可用单价。")
                return
            }
            var publishedModel = model
            if initialModel?.priceCurrency == model.priceCurrency { publishedModel.audioRates = initialModel?.audioRates }
            loadFields(publishedModel)
        } catch {
            if !Task.isCancelled { self.error = String(localized: "获取单价失败，请稍后重试。") }
        }
    }

    private func price(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return RequestRecord.validPrice(Double(trimmed.replacingOccurrences(of: ",", with: ".")))
    }

    private func isOptionalFieldValid(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || price(trimmed) != nil
    }

    private var isValid: Bool {
        let inEmpty = input.trimmingCharacters(in: .whitespaces).isEmpty
        let outEmpty = output.trimmingCharacters(in: .whitespaces).isEmpty
        let baseValid = (inEmpty && outEmpty)
            || (price(input) != nil && price(output) != nil)
            || (isTTSModel && price(input) != nil && outEmpty)
        return baseValid && [cacheRead, cacheWrite, audioInput, audioOutput, cachedAudio, minute].allSatisfy(isOptionalFieldValid)
    }

    private func applyPreset(_ preset: ModelPricingCatalog.Preset) {
        automaticModel = nil
        currency = preset.currency
        input = String(describing: preset.inputPerMillion)
        output = String(describing: preset.outputPerMillion)
        cacheRead = Self.formatPrice(preset.cacheReadPerMillion)
        cacheWrite = Self.formatPrice(preset.cacheWritePerMillion)
        applyAudioRates(preset.audioRates)
    }

    var body: some View {
        NavigationStack {
            Form {
                if supportsPriceSync {
                    Section {
                        Button {
                            error = nil
                            fetchingPrice = true
                        } label: {
                            if fetchingPrice { ProgressView() } else { Label("从服务商获取单价", systemImage: "arrow.clockwise") }
                        }
                    } footer: {
                        switch automaticSource {
                        case .openAIShortContext: Text("OpenAI 标准档短上下文参考价。长上下文或其他服务档位的费用可能不同。")
                        case .openAIStandard: Text("来自 OpenAI 官方标准价目表。")
                        case .openRouter: Text("来自 OpenRouter 模型目录。")
                        case .variableRoute: Text("按实际路由计费，服务商没有固定单价。")
                        default: EmptyView()
                        }
                    }
                }
                Section("快捷填充参考单价") {
                    if let matched = ModelPricingCatalog.match(modelID: modelID, baseURL: provider.baseURL) {
                        Button {
                            applyPreset(matched)
                        } label: {
                            Label("一键填入：\(matched.label)", systemImage: "wand.and.stars")
                                .font(.subheadline.weight(.medium))
                        }
                    }

                    Menu {
                        ForEach(ModelPricingCatalog.presets) { preset in
                            Button(preset.label) {
                                applyPreset(preset)
                            }
                        }
                    } label: {
                        Label("从主流模型单价表选择…", systemImage: "list.bullet.rectangle")
                            .font(.subheadline)
                    }
                }

                Section {
                    Text(modelID).font(.subheadline.monospaced())
                    Picker("币种", selection: $currency) {
                        ForEach(RequestRecord.currencies, id: \.self) { Text($0).tag($0) }
                    }
                    tokenPriceField(isTTSModel ? "每百万字符单价" : "每百万输入 Token 单价", placeholder: "未设置", text: $input)
                    tokenPriceField("每百万输出 Token 单价", placeholder: "未设置", text: $output)
                } header: {
                    Text("模型计价")
                }

                Section {
                    tokenPriceField("每百万缓存命中单价（选填）", placeholder: "留空则按普通输入计价", text: $cacheRead, accessibilityLabel: "每百万缓存命中单价")
                    tokenPriceField("每百万缓存写入单价（选填）", placeholder: "留空则按普通输入计价", text: $cacheWrite, accessibilityLabel: "每百万缓存写入单价")
                } header: {
                    Text("Prompt 缓存折扣（选填）")
                } footer: {
                    Text("填写缓存命中或写入单价后，新请求将自动按实际缓存 Token 折算费用并统计缓存节省金额。单价只影响新请求，清空输入与输出两项可停止计价。")
                }

                if isAudioVoiceModel && !isTTSModel {
                    Section("语音计价") {
                        audioField("每百万音频输入 Token", $audioInput)
                        audioField("每百万音频输出 Token", $audioOutput)
                        audioField("每百万缓存音频 Token", $cachedAudio)
                        audioField("按时长转写的每分钟单价", $minute)
                    }
                }
                if unpricedRecordCount > 0 && hasAnyPricingInput {
                    Section {
                        Toggle("同步补算历史未定价请求（\(unpricedRecordCount) 次）", isOn: $backfillUnpriced)
                    } footer: {
                        Text("开启后，仅对缺少单价的历史记录补充本次单价，不会覆盖已有计价快照。")
                    }
                }

                if !isValid { Text("请同时填写两个非负单价，或同时留空。").foregroundStyle(DS.StatusText.warning) }
                if let error { Text(error).foregroundStyle(DS.StatusText.error) }
            }
            .disabled(fetchingPrice)
            .task(id: fetchingPrice) { if fetchingPrice { await fetchPrice() } }
            .navigationTitle("设置单价")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }.disabled(!isValid || fetchingPrice)
                }
            }
            .onAppear {
                backfillUnpriced = defaultBackfill
                if let spec = provider.models.first(where: { $0.id == modelID }) {
                    initialModel = spec
                    loadFields(spec)
                }
            }
        }
    }

    private func tokenPriceField(_ title: LocalizedStringKey, placeholder: LocalizedStringKey, text: Binding<String>, accessibilityLabel: LocalizedStringKey? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(placeholder, text: text).keyboardType(.decimalPad).accessibilityLabel(accessibilityLabel ?? title)
        }
    }

    private func audioField(_ title: LocalizedStringKey, _ value: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField("未设置", text: value).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                .accessibilityLabel(Text(title))
        }
    }

    private func save() {
        var models = provider.models
        let existingIndex = models.firstIndex(where: { $0.id == modelID })
        if existingIndex == nil {
            var created = ModelSpec(id: modelID, isEnabled: false)
            created.catalogStatus = .manual
            models.append(created)
        }
        guard let index = models.firstIndex(where: { $0.id == modelID }) else {
            error = String(localized: "模型已被删除，请关闭后重试。")
            return
        }
        let inVal = price(input)
        let outVal = (isTTSModel && inVal != nil && output.trimmingCharacters(in: .whitespaces).isEmpty) ? 0.0 : price(output)
        models[index].inputPricePerMillion = inVal
        models[index].outputPricePerMillion = outVal
        models[index].cacheReadPricePerMillion = inVal == nil ? nil : price(cacheRead)
        models[index].cacheWritePricePerMillion = inVal == nil ? nil : price(cacheWrite)
        models[index].audioRates = audioRates
        models[index].priceCurrency = inVal == nil && audioRates == nil ? nil : currency
        let source = automaticSource ?? .manual
        let longContext = (source == .openAIShortContext && inVal != nil) ? automaticModel : nil
        let nextLongIn = longContext?.longContextInputPricePerMillion
        let nextLongOut = longContext?.longContextOutputPricePerMillion
        let nextLongCached = longContext?.longContextCachedInputPricePerMillion
        let modelUnchanged = initialModel.map {
            matchesFields($0)
                && source == ($0.priceSource ?? .manual)
                && $0.longContextInputPricePerMillion == nextLongIn
                && $0.longContextOutputPricePerMillion == nextLongOut
                && $0.longContextCachedInputPricePerMillion == nextLongCached
        } ?? false
        if modelUnchanged && (!backfillUnpriced || unpricedRecordCount == 0) {
            dismiss()
            return
        }
        models[index].longContextInputPricePerMillion = nextLongIn
        models[index].longContextOutputPricePerMillion = nextLongOut
        models[index].longContextCachedInputPricePerMillion = nextLongCached
        models[index].priceSource = source
        do {
            let backfill = backfillUnpriced && hasAnyPricingInput ? [models[index]] : []
            try RequestLedger.savePricing([.init(provider: provider, models: models, backfill: backfill)], in: context)
            dismiss()
        } catch {
            self.error = String(localized: "保存失败，请保留输入并重试。")
        }
    }
}
