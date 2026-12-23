import SwiftData
import SwiftUI
import FugueCore

struct ModelRecommendation: View {
    let providers: [ProviderConfig]
    let conversation: Conversation
    let draft: ChatDraft
    let requestOptions: ComposerRequestOptions
    var applyBudget: ((TurnBudget?) -> Void)?
    let choose: (ResolvedModelTarget) -> Void
    @Environment(\.modelContext) private var context
    @State private var preference = "速度优先"
    @State private var currency = "CNY"
    @State private var budget = ""
    @State private var requirement = "当前草稿"
    @State private var localOnly = false
    @State private var recent: [RequestRecord] = []
    @State private var ranked: [Candidate] = []
    @State private var ranking = false
    @State private var generation = UUID()

    private struct RankingInput: Equatable {
        let draft: ChatDraft
        let chat: UUID
        let options: ComposerRequestOptions
        let settings: [String]
        let localOnly: Bool
        let providerDates: [Date]
        let generation: UUID
    }

    @State private var open = false

    struct Candidate: Identifiable {
        let model: TaskModel
        var id: String { model.id }
        let performance: Performance
        let input: Int
        let window: Int
        let estimate: Double?
        let historyTokens: Int
        let saving: Double?
        let unusualCost: Bool
        let verified: [String]
        let unverified: [String]
        let preferred: Bool

        var exceedsWindow: Bool { input >= window }
        var capacity: Int { window - input }

        var explanation: String {
            var parts: [String] = []
            if preferred { parts.append(String(localized: "已指定的任务模型")) }
            if !verified.isEmpty { parts.append(String(localized: "实测通过 · \(verified.joined(separator: " / "))")) }
            if !unverified.isEmpty { parts.append(String(localized: "待验证 · \(unverified.joined(separator: " / "))")) }
            if exceedsWindow { parts.append(String(localized: "预计输入已达到参考窗口")) }
            return parts.joined(separator: " · ")
        }
    }

    /// Compare attempts for the same account, model and protocol only. Cancellations,
    /// interrupted processes, setup probes and unrelated background tasks are not outcomes.
    struct Performance {
        let successes: Int
        let attempts: Int
        let medianMS: Double?
        let speedCount: Int
        let lastFailure: String?

        init(_ records: [RequestRecord]) {
            let sampled = records.prefix(20)
            let completed = sampled.filter { $0.status == .succeeded }
            let times = completed.compactMap { LLMUsage.valid($0.firstContentMs) }.map(Double.init)
            successes = completed.count
            attempts = sampled.count
            speedCount = times.count
            medianMS = RequestLedger.median(times)
            lastFailure = sampled.first(where: { $0.status != .succeeded }).map { failure in
                if let code = failure.httpStatus, (400...599).contains(code) {
                    if [408, 504].contains(code) { return String(localized: "超时") + " · HTTP \(code)" }
                    return "HTTP \(code)"
                }
                return failure.status.title
            }
        }

        // Add one success and one failure to temper the ranking of small samples.
        // The user sees exact counts and the unadjusted rate, never this ranking score.
        var stability: Double { Double(successes + 1) / Double(attempts + 2) }

        var label: String {
            guard attempts > 0 else { return String(localized: "暂无对话样本") }
            let rate = (Double(successes) / Double(attempts)).formatted(.percent.precision(.fractionLength(0)))
            let summary = String(localized: "成功率 \(rate)（\(successes)/\(attempts)）")
            guard let lastFailure else { return summary }
            return summary + " · " + String(localized: "最近异常 \(lastFailure)")
        }
    }

    var body: some View {
        DisclosureGroup("按任务推荐模型", isExpanded: $open) {
            TaskModelPresets(providers: providers, choose: choose)
            Picker("用途", selection: $requirement) {
                Text("当前草稿").tag("当前草稿")
                Text("全部").tag("全部")
                ForEach(CapabilityProbe.allCases) { probe in Text(probe.title).tag(probe.rawValue) }
            }
            Picker("偏好", selection: $preference) {
                Text("速度优先").tag("速度优先")
                Text("省钱优先").tag("省钱优先")
                Text("稳定优先").tag("稳定优先")
                Text("长文本优先").tag("长文本优先")
            }
            .accessibilityIdentifier("modelPicker.preference")
            Toggle("仅推荐本机和局域网地址", isOn: $localOnly)
            if localOnly {
                Text("地址筛选只影响推荐列表，无法判断服务是否转发请求。").font(.footnote).foregroundStyle(.secondary)
            }
            Picker("预算币种", selection: $currency) { ForEach(RequestRecord.currencies, id: \.self) { Text($0) } }
            TextField("本次预算（可选）", text: $budget).keyboardType(.decimalPad)
            if let applyBudget {
                let amount = Double(budget.replacingOccurrences(of: ",", with: "."))
                Button("应用到本轮发送") {
                    if let amount { applyBudget(TurnBudget(currency: currency, amount: amount)) }
                }.disabled(amount?.isFinite != true || (amount ?? -1) < 0)
                Button("取消本轮预算") { applyBudget(nil); budget = "" }
                Text("超出预算或价格未知时确认。输出、重试和工具用量按实际计费。").font(.footnote)
            }
            if open {
                if ranking { ProgressView() }
                else if ranked.isEmpty { Text("当前没有满足所选条件的模型") }
                ForEach(ranked.prefix(4)) { item in
                    candidateButton(item)
                }
                DisclosureGroup("推荐依据") {
                    Text("先考虑参考窗口和草稿所需能力。指定用途仅列出实测通过的模型。选择模型后才会切换。")
                    Text("从最近 500 条请求中取各模型最近 20 次对话、重答和续写尝试，统计成功、失败及输出不完整。稳定排序会降低小样本的影响。")
                    Text("首字时间取成功尝试的中位数。费用按预计输入和最多 1,000 个输出 Token 估算，填写预算后仅列出同币种且费用已知的候选。")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }.onAppear {
            if let saved = requestOptions.budget { currency = saved.currency; budget = String(saved.amount) }
        }.task(id: open) {
            guard open else { return }
            ranked = []
            var descriptor = FetchDescriptor<RequestRecord>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
            descriptor.fetchLimit = 500
            recent = (try? context.fetch(descriptor)) ?? []
            generation = UUID()
        }
        .task(id: open ? RankingInput(draft: draft, chat: conversation.id, options: requestOptions,
                 settings: [requirement, preference, currency, budget], localOnly: localOnly,
                 providerDates: providers.map(\.updatedAt), generation: generation) : nil) {
            guard open else { return }
            ranking = true
            ranked = []
            defer { if !Task.isCancelled { ranking = false } }
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            guard !conversation.isDeleted else { return }
            let input = TokenEstimator.DraftInput(text: draft.text, attachments: draft.attachments,
                quote: draft.quotedText, materials: draft.quotedMaterials, group: conversation.isGroupMode,
                windowAPI: conversation.isGroupMode ? .openAICompatible : conversation.primaryTarget?.protocolType ?? .openAICompatible)
            let measured = await input.measureInBackground(for: Set(providers.map(\.protocolType)))
            guard !Task.isCancelled, !conversation.isDeleted else { return }
            ranked = Self.rank(providers: providers, recent: recent, requirement: requirement, preference: preference,
                               currency: currency, budget: budget, conversation: conversation, draft: draft,
                               options: requestOptions, localOnly: localOnly, measuredDraft: measured)
        }
    }

    private func candidateButton(_ item: Candidate) -> some View {
        Button {
            choose(item.model.provider.makeTarget(for: item.model.spec))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.model.recipient).font(.subheadline.weight(.medium))
                if !item.explanation.isEmpty {
                    Text(item.explanation).font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                }
                let price = item.estimate.map { RequestLedger.costText($0, currency: currency) } ?? String(localized: "所选币种费用未知")
                let speed = item.performance.medianMS.map {
                    String(localized: "\(Int($0)) ms（\(item.performance.speedCount) 次）")
                } ?? String(localized: "速度样本不足")
                Text(item.performance.label)
                Text(price + " · " + speed)
                if item.unusualCost {
                    Text("预估费用超过近期同模型费用中位数的 3 倍").foregroundStyle(DS.StatusText.error)
                }
                if item.historyTokens > 0 {
                    Text("去掉历史可少用约 \(item.historyTokens) 个输入 Token")
                    if let value = item.saving, value > 0 {
                        Text("预计节省") + Text(verbatim: " " + RequestLedger.costText(value, currency: currency))
                    }
                }
                Text("预计输入 \(item.input) / 参考窗口 \(ContextWindowCatalog.formattedWindow(item.window))")
            }
            .font(.caption)
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("modelPicker.recommend.\(item.model.spec.id)")
    }

    static func rank(providers: [ProviderConfig], recent: [RequestRecord], requirement: String, preference: String,
                     currency: String, budget: String, conversation: Conversation, draft: ChatDraft,
                     options: ComposerRequestOptions, localOnly: Bool = false,
                     measuredDraft: TokenEstimator.DraftMeasurement? = nil) -> [Candidate] {
        let settings = conversation.assistanceSettings
        var preferredID: String?
        if requirement == "当前草稿", settings.automaticRouting {
            if draft.attachments.contains(where: { $0.kind == .image }) { preferredID = settings.imageTarget?.id }
            else if AssistancePolicy.isCode(text: draft.text, attachments: draft.attachments) { preferredID = settings.codeTarget?.id }
        }
        // Most models on the same protocol have the exact same input. Avoid rebuilding
        // a long history for every enabled model if the system prompt is model-agnostic.
        let template = settings.studyCheckpoint?.tutoringPrompt(base: conversation.systemPrompt) ?? conversation.systemPrompt
        let personalized = ["{{model}}", "{{model_id}}", "{{provider}}"].contains(where: template.contains)
        var inputs: [APIProtocolType: (Int, Int)] = [:]
        let output = conversation.maxOutputTokens > 0 ? min(conversation.maxOutputTokens, 1_000) : 1_000
        return rank(providers: providers, recent: recent, requirement: requirement, preference: preference,
                    currency: currency, budget: budget, attachments: draft.attachments, tools: settings.enableAgentTools,
                    preferredID: preferredID, localOnly: localOnly, output: output) { target in
            if !personalized, let cached = inputs[target.protocolType] { return cached }
            let estimate = TokenEstimator.estimateUpcomingInput(
                conversation: conversation, providers: providers, draftText: draft.text, attachments: draft.attachments,
                quotedText: draft.quotedText, target: target, omitMemory: options.omitMemory,
                omitKnowledge: options.omitKnowledge, selectedMemoryIDs: options.retryMemoryIDs.map { Set($0) },
                quotedMaterials: draft.quotedMaterials, historySelection: options.historySelection, retryReplyID: options.retryReplyID, measuredDraft: measuredDraft
            )
            let result = (estimate.inputTokens, estimate.history)
            inputs[target.protocolType] = result
            return result
        }
    }

    static func rank(providers: [ProviderConfig], recent: [RequestRecord], requirement: String, preference: String,
                     currency: String, budget: String, estimate: Int) -> [Candidate] {
        rank(providers: providers, recent: recent, requirement: requirement, preference: preference, currency: currency,
             budget: budget, attachments: [], tools: false, preferredID: nil, localOnly: false, output: 1_000) { _ in (estimate, 0) }
    }

    private static func rank(providers: [ProviderConfig], recent: [RequestRecord], requirement: String, preference: String,
                             currency: String, budget: String, attachments: [MessageAttachment], tools: Bool,
                             preferredID: String?, localOnly: Bool, output: Int,
                             estimate: (ResolvedModelTarget) -> (Int, Int)) -> [Candidate] {
        let clean = budget.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxCost = Double(clean.replacingOccurrences(of: ",", with: "."))
        guard clean.isEmpty || (maxCost?.isFinite == true && (maxCost ?? -1) >= 0) else { return [] }
        let attempts = recent.filter {
            [.answer, .regeneration, .continuation].contains($0.kind) && [.succeeded, .failed, .incomplete].contains($0.status)
        }.sorted { $0.startedAt > $1.startedAt }
        let groups = Dictionary(grouping: attempts) { $0.providerID.uuidString + "/" + $0.modelID }
        let models = TaskModel.options(localOnly ? providers.filter { NetworkLocation.isLocalOrPrivate(baseURL: $0.baseURL) } : providers)
        return models.compactMap { model -> Candidate? in
            let target = model.provider.makeTarget(for: model.spec)
            let probes = needs(requirement, attachments: attachments, api: target.protocolType, tools: tools)
            var verified: [String] = [], unverified: [String] = []
            for probe in probes {
                let result = probe.result(model)
                if result?.passed == true { verified.append(probe.title) }
                else if requirement != "当前草稿" || result?.passed == false { return nil }
                else { unverified.append(probe.title) }
            }
            let (input, history) = estimate(target)
            let price = cost(model.spec, currency: currency, input: input, output: output)
            if let maxCost, price.map({ $0 <= maxCost }) != true { return nil }
            let rows = (groups[model.id] ?? []).filter { $0.protocolRaw == target.protocolType.rawValue }
            let typical = rows.lazy.filter { $0.status == .succeeded && $0.chargeCurrency == currency }
                .compactMap(\.estimatedCost).prefix(20)
            let withoutHistory = cost(model.spec, currency: currency, input: max(0, input - history), output: output)
            let saving = price.flatMap { full in withoutHistory.map { max(0, full - $0) } }
            return Candidate(model: model, performance: Performance(rows), input: input,
                             window: ContextWindowCatalog.contextLimit(for: model.spec.id), estimate: price,
                             historyTokens: history, saving: saving,
                             unusualCost: isUnusual(price, comparedTo: Array(typical)),
                             verified: verified, unverified: unverified, preferred: preferredID == target.id)
        }.sorted { lhs, rhs in
            if lhs.exceedsWindow != rhs.exceedsWindow { return !lhs.exceedsWindow }
            if lhs.unverified.count != rhs.unverified.count { return lhs.unverified.count < rhs.unverified.count }
            if lhs.preferred != rhs.preferred { return lhs.preferred }
            if preference == "省钱优先", lhs.estimate != rhs.estimate {
                return (lhs.estimate ?? .infinity) < (rhs.estimate ?? .infinity)
            }
            if preference == "稳定优先", lhs.performance.stability != rhs.performance.stability {
                return lhs.performance.stability > rhs.performance.stability
            }
            if preference == "长文本优先", lhs.capacity != rhs.capacity { return lhs.capacity > rhs.capacity }
            if lhs.performance.medianMS != rhs.performance.medianMS {
                return (lhs.performance.medianMS ?? .infinity) < (rhs.performance.medianMS ?? .infinity)
            }
            return (lhs.model.recipient, lhs.id) < (rhs.model.recipient, rhs.id)
        }
    }

    static func isUnusual(_ estimate: Double?, comparedTo samples: [Double]) -> Bool {
        let values = samples.filter { $0.isFinite && $0 > 0 }
        guard let estimate, estimate.isFinite, values.count >= 5, let median = RequestLedger.median(values) else { return false }
        return estimate > 3 * median
    }

    static func needs(_ requirement: String, attachments: [MessageAttachment], api: APIProtocolType, tools: Bool) -> [CapabilityProbe] {
        if let explicit = CapabilityProbe(rawValue: requirement) { return [explicit] }
        guard requirement == "当前草稿" else { return [] }
        var result: [CapabilityProbe] = []
        if attachments.contains(where: { $0.kind == .image }) { result.append(.image) }
        if attachments.contains(where: { item in
            item.mimeType == "application/pdf" && (api == .openAICompatible ? item.hasRequestedPDFFile : item.hasBinaryPayload)
        }) { result.append(.pdf) }
        if tools { result.append(.tool) }
        return result
    }

    static func cost(_ spec: ModelSpec, currency: String, input: Int, output: Int) -> Double? {
        guard spec.priceSource != .variableRoute,
              let rates = ModelPricingDisplay.configuredRates(for: spec), rates.currency == currency else { return nil }
        let long = spec.priceSource == .openAIShortContext && input > 272_000
        let inputPrice = long ? RequestRecord.validPrice(spec.longContextInputPricePerMillion) ?? rates.input : rates.input
        let outputPrice = long ? RequestRecord.validPrice(spec.longContextOutputPricePerMillion) ?? rates.output : rates.output
        let price = (inputPrice * Double(input) + outputPrice * Double(output)) / 1_000_000
        return price.isFinite ? price : nil
    }
}

private struct TaskModelPresets: View {
    let providers: [ProviderConfig]
    let choose: (ResolvedModelTarget) -> Void
    @AppStorage("model.task.presets") private var data = Data()
    @State private var task = 0
    var body: some View {
        let options = TaskModel.options(providers)
        let saved = (try? JSONDecoder().decode([Int: String].self, from: data)) ?? [:]
        DisclosureGroup("任务模型预设") {
            Picker("用途", selection: $task) {
                Text("日常问答").tag(0)
                Text("代码").tag(1)
                Text("翻译").tag(2)
                Text("长文分析").tag(3)
                Text("图片识别").tag(4)
                Text("深度推理").tag(5)
            }
            Picker("默认模型", selection: Binding(get: { saved[task] ?? "" }, set: { selected in
                var next = saved
                next[task] = selected.isEmpty ? nil : selected
                if let encoded = try? JSONEncoder().encode(next) { data = encoded }
            })) {
                Text("无").tag("")
                ForEach(options) { model in Text(verbatim: model.recipient).tag(model.id) }
            }
            if let model = options.first(where: { $0.id == saved[task] }) {
                Button("切换模型") { choose(model.provider.makeTarget(for: model.spec)) }
            }
        }
    }
}
