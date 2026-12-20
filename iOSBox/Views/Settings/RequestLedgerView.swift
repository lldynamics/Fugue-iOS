import SwiftUI
import SwiftData
import Charts
import FugueCore
import FuguePersistence

struct RequestLedgerView: View {
    var onClose: (() -> Void)? = nil
    var benchmarkOnly = false
    var benchmarkWorkspace: SettingsWorkspaceController? = nil

    private struct PricingTarget: Identifiable {
        let provider: ProviderConfig
        let modelID: String
        let modelDisplayName: String
        var usesAudioPricing = false
        var id: String { "\(provider.id.uuidString)::\(modelID)" }
    }

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @State private var period: LedgerPeriod = .month
    @State private var referenceDate = Date()
    @State private var currentMonthAnchor = Date()
    @State private var providerID: UUID?
    @State private var modelID: String?
    @State private var visibleLimit = 50
    @State private var showsFilters = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var preferences = AppPreferences.shared
    @State private var showBudgetSheet = false
    @State private var budgetLimitInput = ""
    @State private var budgetCurrencyInput = "USD"
    @State private var budgetAlertRatioInput = 0.8
    @State private var pricingTarget: PricingTarget?
    @State private var autoPriceFeedback: String?

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private func compactTokenText(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    private func resolvePricingTarget(for record: RequestRecord) -> PricingTarget? {
        guard !record.kind.isNonModelRequest,
              let provider = providers.first(where: { $0.id == record.providerID }) else { return nil }
        return PricingTarget(provider: provider, modelID: record.modelID, modelDisplayName: record.modelDisplayName, usesAudioPricing: record.kind.usesAudioPricing)
    }

    private func isUnpricedCompletedModelRecord(_ record: RequestRecord) -> Bool {
        !record.kind.isNonModelRequest && record.status != .running && record.status != .blocked && !record.hasModelPricing
    }

    private func formattedTokenCount(_ count: Int) -> String {
        Double(count).formatted(.number.precision(.fractionLength(0)))
    }

    private func deleteRecord(_ record: RequestRecord) {
        modelContext.delete(record)
        try? modelContext.save()
    }

    private func resetListingPagination() {
        visibleLimit = 50
        autoPriceFeedback = nil
    }

    private func autoMatchAndBackfillUnpriced(targets: [PricingTarget]) {
        var changes: [RequestLedger.PricingChange] = []
        for group in Dictionary(grouping: targets, by: { $0.provider.id }).values {
            guard let provider = group.first?.provider else { continue }
            var models = provider.models
            var matched: [ModelSpec] = []
            for item in group {
                let existingIndex = models.firstIndex(where: { $0.id == item.modelID })
                var candidate = existingIndex.map { models[$0] } ?? ModelSpec(id: item.modelID, displayName: item.modelDisplayName, isEnabled: false)
                if existingIndex == nil { candidate.catalogStatus = .manual }
                guard let priced = ModelPricingCatalog.pricingForBackfill(candidate, baseURL: provider.baseURL) else { continue }
                if let existingIndex {
                    models[existingIndex] = priced
                } else {
                    models.append(priced)
                }
                matched.append(priced)
            }
            if !matched.isEmpty { changes.append(.init(provider: provider, models: models, backfill: matched)) }
        }
        guard !changes.isEmpty else {
            autoPriceFeedback = String(localized: "暂无内置同名单价，请手动点击模型设置单价。")
            return
        }
        do {
            let backfilled = try RequestLedger.savePricing(changes, in: modelContext)
            let matched = changes.reduce(0) { $0 + $1.backfill.count }
            autoPriceFeedback = String(localized: "已按 \(matched) 个模型的单价补算 \(backfilled) 条记录。")
        } catch {
            autoPriceFeedback = String(localized: "保存失败，请保留输入并重试。")
        }
    }

    var body: some View {
        let scope = LedgerScope(period: period, referenceDate: referenceDate, monthAnchor: currentMonthAnchor,
                                providerID: providerID, modelID: modelID)
        RequestLedgerRecordsProvider(scope: scope, limit: visibleLimit) { page, report in
            ledgerContent(page: page, report: report)
        }
        .onReceive(NotificationCenter.default.workspaceDateChanges) { _ in
            currentMonthAnchor = Date()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification).receive(on: RunLoop.main)) { _ in
            if !Calendar.current.isDate(currentMonthAnchor, equalTo: Date(), toGranularity: .month) { currentMonthAnchor = Date() }
        }
    }

    @ViewBuilder
    private func ledgerContent(page: [RequestRecord], report: LedgerReport) -> some View {
        let usage = report
        let totals = report.charges.totals
        let savings = report.savings
        let unpricedCount = report.charges.missingPrice
        let unpricedTargets = report.pricingItems.compactMap { item -> PricingTarget? in
            guard let provider = providers.first(where: { $0.id == item.providerID }) else { return nil }
            return PricingTarget(provider: provider, modelID: item.modelID, modelDisplayName: item.modelName, usesAudioPricing: item.audio)
        }
        let monthSpentByCurrency = report.monthlyCosts
        let budgetEval = MonthlyBudgetEvaluator.evaluate(
            spentByCurrency: monthSpentByCurrency,
            limit: preferences.monthlyBudgetLimit,
            currency: preferences.monthlyBudgetCurrency,
            alertRatio: preferences.monthlyBudgetAlertRatio
        )

        let ledger = Group {
            List {
                Section {
                    Picker("统计周期", selection: $period) {
                        ForEach(LedgerPeriod.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("usage.periodPicker")

                    if period == .today {
                        DatePicker("统计日期", selection: $referenceDate, displayedComponents: [.date])
                    } else if period == .month {
                        HStack {
                            monthButton(offset: -1, title: "上个月", icon: "chevron.backward")
                            Spacer()
                            Text(periodTitle)
                                .font(.subheadline.weight(.semibold))
                                .accessibilityIdentifier("usage.period")
                            Spacer()
                            monthButton(offset: 1, title: "下个月", icon: "chevron.forward")
                        }
                    } else {
                        Text(periodTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("usage.period")
                    }
                }

                if !benchmarkOnly {
                    Section {
                        let kpiColumnCount: Int = {
                            if dynamicTypeSize.isAccessibilitySize { return 1 }
                            if horizontalSizeClass == .regular && report.count > 0 { return 3 }
                            return 2
                        }()

                        LazyVGrid(
                            columns: Array(
                                repeating: GridItem(.flexible(), spacing: DS.Spacing.sm, alignment: .top),
                                count: kpiColumnCount
                            ),
                            spacing: DS.Spacing.sm
                        ) {
                            DSMetricTile(
                                title: String(localized: "预估费用"),
                                value: report.charges.text(requests: report.count, compact: true),
                                detail: additionalCostDetail(totals: totals, savings: savings, unpricedCount: unpricedCount)
                            )
                            DSMetricTile(
                                title: String(localized: "请求次数"), value: "\(report.count)",
                                detail: String(localized: "完整 \(usage.succeeded)")
                            )
                            if report.count > 0 {
                                DSMetricTile(title: String(localized: "已知 Token"),
                                             value: compactTokenText(LLMUsage.saturatedSum(usage.prompt, usage.completion)),
                                             detail: usage.cached > 0 ? String(localized: "缓存命中 \(compactTokenText(usage.cached))") : nil)
                            }
                        }
                        // Zero horizontal inset so tiles line up with the grouped cards above and below.
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(Color.clear)
                        if report.count == 0 {
                            Text(emptyMessage).foregroundStyle(.primary)
                                .accessibilityIdentifier("usage.empty")
                        }
                    }
                    .listSectionSpacing(DS.Spacing.md)
                }

                if !benchmarkOnly && budgetEval.level != .unconfigured {
                    let otherCurrencies = RequestLedger.sortedCurrencies(monthSpentByCurrency)
                        .filter { $0.caseInsensitiveCompare(budgetEval.currency) != .orderedSame && (monthSpentByCurrency[$0] ?? 0) > 0 }
                    let ratio = min(1.0, max(0.0, budgetEval.limit > 0 ? budgetEval.spent / budgetEval.limit : 0))
                    let barTint: Color = {
                        switch budgetEval.level {
                        case .exceeded: return DS.StatusText.error
                        case .warning: return DS.StatusText.warning
                        default: return theme.tintColor
                        }
                    }()
                    Section {
                        Button(action: openBudgetEditor) {
                            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                                HStack(spacing: 6) {
                                    Image(systemName: budgetEval.level == .normal ? "gauge.with.dots.needle.50percent" : "exclamationmark.circle.fill")
                                        .foregroundStyle(barTint)
                                    Text(budgetStatusLine(for: budgetEval))
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("\(RequestLedger.costText(budgetEval.spent, currency: budgetEval.currency)) / \(RequestLedger.costText(budgetEval.limit, currency: budgetEval.currency))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                ProgressView(value: ratio)
                                    .tint(barTint)
                                if !otherCurrencies.isEmpty {
                                    Text("本月另有 \(otherCurrencies.joined(separator: "、")) 支出，未计入 \(budgetEval.currency) 预算。")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(
                            (budgetEval.level == .warning || budgetEval.level == .exceeded)
                                ? "usage.budgetWarning"
                                : "usage.budgetProgress"
                        )
                    }
                }

                filterSection(report: report)
                if !benchmarkOnly && report.count > 0 {
                    Section("Token 与费用明细") {
                        let buckets = report.trend
                        if buckets.count >= 2 {
                            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                                Text("Token 消耗趋势")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Chart(buckets) { item in
                                    BarMark(
                                        x: .value(String(localized: "时间"), item.date, unit: period == .today ? .hour : (period == .month ? .day : .month)),
                                        y: .value("Tokens", item.totalTokens)
                                    )
                                    .foregroundStyle(theme.tintColor.gradient)
                                    .cornerRadius(4)
                                }
                                .frame(height: horizontalSizeClass == .regular ? 165 : 135)
                            }
                            .padding(.vertical, DS.Spacing.xxs)
                        }

                        LabeledContent("已知输入 Token", value: formattedTokenCount(usage.prompt))
                        LabeledContent("已知输出 Token", value: formattedTokenCount(usage.completion))
                        if usage.cached > 0 {
                            LabeledContent("缓存命中 Token", value: formattedTokenCount(usage.cached))
                        }
                        if report.charges.count > 0 {
                            DisclosureGroup("按任务查看费用") {
                                ForEach(report.byKind.keys.sorted { $0.rawValue < $1.rawValue }, id: \.self) { kind in
                                    if let charges = report.byKind[kind] {
                                        LabeledContent(kind.title, value: charges.text(requests: charges.count))
                                    }
                                }
                            }
                        }
                        let searchCount = report.count - report.charges.count
                        if searchCount > 0 { Text("含联网搜索 \(searchCount) 次；搜索费用另计。").font(.caption).foregroundStyle(.secondary) }
                        let orderedTotals = RequestLedger.sortedCurrencies(totals)
                        if orderedTotals.count > 1 {
                            ForEach(orderedTotals, id: \.self) { currency in
                                LabeledContent("预估费用", value: RequestLedger.costText(totals[currency] ?? 0, currency: currency))
                            }
                        }
                        ForEach(RequestLedger.sortedCurrencies(savings), id: \.self) { currency in
                            LabeledContent("缓存已节省", value: RequestLedger.costText(savings[currency] ?? 0, currency: currency))
                                .foregroundStyle(.primary)
                        }
                        if totals.isEmpty { Text("暂无可计价记录").foregroundStyle(.primary) }
                        let unpriced = report.charges.unavailable
                        Text("缺少用量或单价：\(unpriced) 次（不按零费用计算）")
                            .font(.footnote).foregroundStyle(Color(uiColor: .label))

                        if !unpricedTargets.isEmpty {
                            if unpricedTargets.count == 1, let single = unpricedTargets.first {
                                Button {
                                    pricingTarget = single
                                } label: {
                                    Label("补填「\(single.modelDisplayName)」单价并重算", systemImage: "creditcard")
                                        .font(.footnote.weight(.medium))
                                }
                            } else {
                                Menu {
                                    Button {
                                        autoMatchAndBackfillUnpriced(targets: unpricedTargets)
                                    } label: {
                                        Label("按已设单价补算，缺价时使用参考价", systemImage: "wand.and.stars")
                                    }
                                    Divider()
                                    ForEach(unpricedTargets) { target in
                                        Button("\(target.provider.name) · \(target.modelDisplayName)") {
                                            pricingTarget = target
                                        }
                                    }
                                } label: {
                                    Label("补填 \(unpricedTargets.count) 个未设价模型的单价…", systemImage: "creditcard")
                                        .font(.footnote.weight(.medium))
                                }
                            }
                        }

                        if let autoPriceFeedback {
                            Text(autoPriceFeedback)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Text("按请求开始时间归入本地日期。费用采用请求当时的单价，不合并不同币种；可在服务商的模型列表设置单价。")
                            .font(.footnote).foregroundStyle(Color(uiColor: .label))
                    }
                }

                if benchmarkOnly {
                    let groups = report.groups
                    let rankedSpeedGroups = Array(groups.filter { $0.medianTPS != nil }.prefix(6))
                    let speedSummary = report.speedSummary
                    if let speedSummary {
                        Section {
                            DSMetricTile(title: String(localized: "中位速率"),
                                         value: "\(speedSummary.tps.formatted(.number.precision(.fractionLength(1)))) tok/s",
                                         detail: String(localized: "\(speedSummary.count) 样本"))
                        }
                    } else if groups.isEmpty {
                        Section { Text(emptyMessage).foregroundStyle(.secondary) }
                    }

                    if !groups.isEmpty {
                    Section {
                        if rankedSpeedGroups.count >= 2 {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("输出吞吐速率对比 (tok/s)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Chart(rankedSpeedGroups) { item in
                                    BarMark(
                                        x: .value("tok/s", item.medianTPS ?? 0),
                                        y: .value(String(localized: "模型"), "\(item.modelName) (\(item.providerName))")
                                    )
                                    .foregroundStyle(theme.tintColor.gradient)
                                    .cornerRadius(4)
                                    // Model names sit above each bar instead of in a y-axis column,
                                    // so long "model (provider)" labels never overlap the bars.
                                    .annotation(position: .top, alignment: .leading, spacing: 2) {
                                        Text(verbatim: item.modelName)
                                            .font(.caption2)
                                            .foregroundStyle(DS.Surface.inkSecondary)
                                            .lineLimit(1)
                                    }
                                    .annotation(position: .trailing) {
                                        if let tps = item.medianTPS {
                                            Text("\(tps.formatted(.number.precision(.fractionLength(1))))")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .chartYAxis(.hidden)
                                .frame(height: CGFloat(max(horizontalSizeClass == .regular ? 165 : 110, rankedSpeedGroups.count * (horizontalSizeClass == .regular ? 46 : 44))))
                            }
                            .padding(.vertical, DS.Spacing.xxs)
                        }

                        if horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize && groups.count >= 2 {
                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: DS.Spacing.md, alignment: .top), count: 2),
                                spacing: DS.Spacing.md
                            ) {
                                ForEach(groups) { group in
                                    speedGroupCardContent(group)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                        .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.subtle, padding: DS.Spacing.md)
                                }
                            }
                            .padding(.vertical, DS.Spacing.xs)
                        } else {
                            ForEach(groups) { group in
                                speedGroupCardContent(group)
                                    .padding(.vertical, 3)
                            }
                        }
                    } header: {
                        Text("测速榜（中位数）").foregroundStyle(.primary)
                    } footer: {
                        Text("按服务商、模型和请求类型分组。首段包含思考；正文为首个正文片段。速度仅统计完整流式回复，用 API 返回的输出 Token 除以首末输出间隔，可能包含思考 Token。不同提示词和输入长度会影响结果。")
                    }
                    }
                }

                if !benchmarkOnly && report.count > 0 {
                    Section("请求明细") {
                        ForEach(page) { record in
                            let rowPricingTarget = isUnpricedCompletedModelRecord(record)
                                ? resolvePricingTarget(for: record)
                                : nil
                            NavigationLink {
                                RequestRecordDetailView(
                                    record: record,
                                    provider: providers.first { $0.id == record.providerID }
                                )
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(record.modelDisplayName).lineLimit(1)
                                        Spacer()
                                        if let cost = record.estimatedCost, let currency = record.chargeCurrency {
                                            Text(RequestLedger.costText(cost, currency: currency))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        } else if isUnpricedCompletedModelRecord(record) {
                                            Text("未定价")
                                                .font(.caption)
                                                .foregroundStyle(rowPricingTarget != nil ? Color.accentColor : Color.secondary)
                                        }
                                        Text(record.status.title).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text("\(record.providerName) · \(record.kind.title) · #\(record.attempt)")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(record.startedAt, format: .dateTime.month().day().hour().minute().second())
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { deleteRecord(record) } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                            .contextMenu {
                                if let rowPricingTarget {
                                    Button { pricingTarget = rowPricingTarget } label: {
                                        Label("设置模型单价并补算…", systemImage: "creditcard")
                                    }
                                }
                                Button(role: .destructive) { deleteRecord(record) } label: {
                                    Label("删除此条记录", systemImage: "trash")
                                }
                            }
                        }
                        if report.count > visibleLimit {
                            Button("显示更多") { visibleLimit += 50 }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .frame(maxWidth: horizontalSizeClass == .regular ? 960 : .infinity)
            .frame(maxWidth: .infinity)
            .background(DS.Surface.grouped.ignoresSafeArea())
            .navigationTitle(benchmarkOnly ? String(localized: "模型测速") : String(localized: "用量与费用账本"))
            .toolbar {
                if let onClose {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成", action: onClose)
                            .tint(.primary)
                    }
                }
                if benchmarkOnly {
                    if let benchmarkWorkspace, providers.contains(where: \.isReadyForChat) {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                Task { await benchmarkWorkspace.probeAllReadyProviders(providers) }
                            } label: {
                                if benchmarkWorkspace.isBatchProbing {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label("一键测速", systemImage: "bolt.horizontal.circle")
                                }
                            }
                            .disabled(benchmarkWorkspace.isBatchProbing)
                            .accessibilityIdentifier("settings.modelBenchmark.probeAll")
                        }
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: openBudgetEditor) { Label("月度预算", systemImage: "gauge.with.dots.needle.50percent") }
                            .accessibilityIdentifier("usage.budget")
                    }
                }
            }
            .onChange(of: referenceDate) { _, _ in resetListingPagination() }
            .onChange(of: providerID) { _, _ in modelID = nil; resetListingPagination() }
            .onChange(of: period) { _, _ in resetListingPagination() }
            .onChange(of: modelID) { _, _ in resetListingPagination() }
            .sheet(item: $pricingTarget) { target in
                ModelPricingSheet(provider: target.provider, modelID: target.modelID, defaultBackfill: true, showsAudioRates: target.usesAudioPricing)
            }
            .sheet(isPresented: $showBudgetSheet) {
                NavigationStack {
                    Form {
                        if budgetEval.level != .unconfigured {
                            Section("月度预算监控") {
                                LabeledContent("预估费用", value: RequestLedger.costText(budgetEval.spent, currency: budgetEval.currency))
                                Text(budgetStatusLine(for: budgetEval))
                            }
                        }
                        Section {
                            TextField("每月预算金额（填 0 停用）", text: $budgetLimitInput)
                                .keyboardType(.decimalPad)
                            Picker("预算币种", selection: $budgetCurrencyInput) {
                                ForEach(RequestRecord.currencies, id: \.self) { Text($0).tag($0) }
                            }
                            Picker("预警阈值", selection: $budgetAlertRatioInput) {
                                Text("70%").tag(0.7)
                                Text("80%").tag(0.8)
                                Text("90%").tag(0.9)
                            }
                        } footer: {
                            Text("预算监控统计当前自然月内所选币种的预估费用，达到阈值或超支时将在账本顶部提示。")
                        }
                    }
                    .navigationTitle("设置月度预算")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showBudgetSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") {
                                preferences.monthlyBudgetLimit = MonthlyBudgetEvaluator.parseInputAmount(budgetLimitInput)
                                preferences.monthlyBudgetCurrency = budgetCurrencyInput
                                preferences.monthlyBudgetAlertRatio = budgetAlertRatioInput
                                showBudgetSheet = false
                            }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
        }
        if onClose != nil {
            NavigationStack { ledger }
        } else {
            ledger
        }
    }

    private func speedGroupCardContent(_ group: LedgerReport.SpeedGroup) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(group.modelName).font(.subheadline.weight(.semibold))
                Spacer()
                if let tps = group.medianTPS {
                    Text("≈ \(tps.formatted(.number.precision(.fractionLength(1)))) tok/s")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(theme.readableText)
                }
            }
            Text("\(group.providerName) · \(group.kind.title)").font(.caption).foregroundStyle(.secondary)
            Text("已完成 \(group.completed)/\(group.count) · 速度样本 \(group.speedSampleCount)")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: DS.Spacing.md) {
                if let first = group.medianFirstOutputMs {
                    Text("首段 \(RequestLedger.seconds(Int(first)))")
                }
                if let content = group.medianFirstContentMs {
                    Text("正文 \(RequestLedger.seconds(Int(content)))")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            ForEach(RequestLedger.sortedCurrencies(group.costs), id: \.self) { currency in
                Text(RequestLedger.costText(group.costs[currency] ?? 0, currency: currency)).font(.caption)
            }
        }
    }

    private var periodTitle: String {
        switch period {
        case .month: referenceDate.formatted(.dateTime.year().month(.wide))
        case .today: referenceDate.formatted(date: .long, time: .omitted)
        case .all: String(localized: "全部时间")
        }
    }

    private var emptyMessage: String {
        if providerID != nil || modelID != nil { return String(localized: "当前筛选下没有请求") }
        switch period {
        case .month:
            return LedgerPeriod.month.includes(referenceDate) ? String(localized: "本月还没有请求") : String(localized: "该月没有请求")
        case .today:
            return Calendar.current.isDateInToday(referenceDate) ? String(localized: "今天还没有请求") : String(localized: "当天没有请求")
        case .all: return String(localized: "暂无请求记录")
        }
    }

    private func filterSection(report: LedgerReport) -> some View {
        let known = Set(report.providerOptions.map(\.0))
        let availableProviders = report.providerOptions + providers.filter { !known.contains($0.id) }.map { ($0.id, $0.name) }
        let availableModels = report.modelOptions
        return Section {
            DisclosureGroup(isExpanded: $showsFilters) {
                Picker("服务商", selection: $providerID) {
                    Text("全部").tag(UUID?.none)
                    ForEach(availableProviders, id: \.0) { id, name in Text(name).tag(Optional(id)) }
                }
                Picker("模型", selection: $modelID) {
                    Text("全部").tag(String?.none)
                    ForEach(availableModels, id: \.self) { Text($0).tag(Optional($0)) }
                }
                if providerID != nil || modelID != nil {
                    Button("清除筛选", role: .destructive) {
                        providerID = nil
                        modelID = nil
                    }
                }
            } label: {
                HStack {
                    Label("按服务商与模型筛选", systemImage: "line.3.horizontal.decrease")
                    Spacer()
                    Text(verbatim: [availableProviders.first { $0.0 == providerID }?.1, modelID]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("usage.filters")
        }
    }

    private func monthButton(offset: Int, title: LocalizedStringKey, icon: String) -> some View {
        Button {
            if let month = Calendar.current.date(byAdding: .month, value: offset, to: referenceDate) {
                referenceDate = month
            }
        } label: {
            Image(systemName: icon).frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(title))
    }

    private func additionalCostDetail(totals: [String: Double], savings: [String: Double], unpricedCount: Int) -> String? {
        let currencies = RequestLedger.sortedCurrencies(totals)
        guard let first = currencies.first else { return nil }
        var details = currencies.dropFirst(2).map { RequestLedger.costText(totals[$0] ?? 0, currency: $0) }
        if unpricedCount > 0 {
            details.insert(String(localized: "另有 \(unpricedCount) 次未定价"), at: 0)
        } else if currencies.count == 1, let saved = savings[first], saved > 0 {
            details.append(String(localized: "缓存省 \(RequestLedger.costText(saved, currency: first))"))
        } else if let topSavedCurrency = RequestLedger.sortedCurrencies(savings).first,
                  let saved = savings[topSavedCurrency], saved > 0 {
            details.append(String(localized: "缓存省 \(RequestLedger.costText(saved, currency: topSavedCurrency))"))
        }
        return details.isEmpty ? nil : details.joined(separator: " · ")
    }

    private func openBudgetEditor() {
        budgetLimitInput = MonthlyBudgetEvaluator.formatInputAmount(preferences.monthlyBudgetLimit)
        budgetCurrencyInput = preferences.monthlyBudgetCurrency
        let currentRatio = preferences.monthlyBudgetAlertRatio
        budgetAlertRatioInput = [0.7, 0.9].first { abs(currentRatio - $0) < 0.05 } ?? 0.8
        showBudgetSheet = true
    }

    private func budgetStatusLine(for evaluation: MonthlyBudgetEvaluation) -> String {
        switch evaluation.level {
        case .unconfigured:
            return ""
        case .exceeded:
            return String(localized: "已超支或达本月预算上限，建议切换轻量模型或本地模型")
        case .warning:
            return String(localized: "已接近本月预算上限，剩余 \(RequestLedger.costText(evaluation.remaining, currency: evaluation.currency))")
        case .normal:
            return String(localized: "本月预算充足，剩余 \(RequestLedger.costText(evaluation.remaining, currency: evaluation.currency))")
        }
    }
}
