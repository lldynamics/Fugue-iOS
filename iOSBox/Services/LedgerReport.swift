import Foundation
import FugueCore
import SwiftData

/// Only the detail query has a row limit. The same period and filters drive every aggregate.
struct LedgerScope: Equatable, Sendable {
    let period: LedgerPeriod
    let referenceDate: Date
    let monthAnchor: Date
    var providerID: UUID?
    var modelID: String?

    private static let unfilteredProvider = UUID()

    func descriptor(detailLimit: Int? = nil) -> FetchDescriptor<RequestRecord> {
        let interval = period.dateInterval(for: referenceDate)
        let start = interval?.start ?? .distantPast
        let end = interval?.end ?? .distantFuture
        let provider = providerID ?? Self.unfilteredProvider
        let model = modelID ?? ""
        let anyProvider = detailLimit == nil || providerID == nil
        let anyModel = detailLimit == nil || modelID == nil
        var query = FetchDescriptor<RequestRecord>(predicate: #Predicate {
            $0.startedAt >= start && $0.startedAt < end &&
            (anyProvider || $0.providerID == provider) && (anyModel || $0.modelID == model)
        }, sortBy: [SortDescriptor(\RequestRecord.startedAt, order: .reverse), SortDescriptor(\RequestRecord.id)])
        query.fetchLimit = detailLimit
        return query
    }
}

/// Batch enumeration releases SwiftData models between batches. Only totals, labels and
/// numeric samples for exact medians survive the scan. No model crosses the actor boundary.
struct LedgerReport: Sendable {
    struct Charges: Sendable {
        var totals: [String: Double] = [:]
        var count = 0, completed = 0, running = 0, missingPrice = 0, unavailable = 0

        mutating func add(_ row: RequestRecord, cost: Double?, currency: String?, hasPricing: Bool) {
            count += 1
            guard row.status != .running else { running += 1; return }
            if let cost, let currency { totals[currency, default: 0] += cost }
            if row.status != .blocked {
                completed += 1
                if !hasPricing { missingPrice += 1 }
                if cost == nil { unavailable += 1 }
            }
        }

        func text(requests: Int, compact: Bool = false) -> String {
            if !totals.isEmpty || count == 0 {
                return RequestLedger.costOverviewText(totals: totals, modelRecords: [], requestCount: requests, compact: compact)
            }
            if completed == 0 { return running > 0 ? String(localized: "等待用量") : String(localized: "无计费记录") }
            return missingPrice > 0 ? String(localized: "未定价") : String(localized: "缺少用量")
        }
    }

    struct PricingItem: Sendable {
        let providerID: UUID
        let modelID: String
        let modelName: String
        let audio: Bool
    }
    struct SpeedGroup: Identifiable, Sendable {
        let id: String
        let providerName: String
        let modelName: String
        let kind: RequestKind
        var count = 0, completed = 0, speedSampleCount = 0
        var medianTPS: Double?, medianFirstOutputMs: Double?, medianFirstContentMs: Double?
        var costs: [String: Double] = [:]
    }
    private struct Samples {
        var group: SpeedGroup
        var speed = [Double](), output = [Double](), content = [Double]()

        mutating func add(_ row: RequestRecord, cost: Double?, currency: String?) {
            group.count += 1
            if row.status != .running, let cost, let currency { group.costs[currency, default: 0] += cost }
            guard row.status == .succeeded else { return }
            group.completed += 1
            if let value = row.tokensPerSecond { speed.append(value) }
            if let value = row.firstOutputMs { output.append(Double(value)) }
            if let value = row.firstContentMs { content.append(Double(value)) }
        }

        var summary: SpeedGroup {
            var result = group
            result.medianTPS = RequestLedger.median(speed)
            result.medianFirstOutputMs = RequestLedger.median(output)
            result.medianFirstContentMs = RequestLedger.median(content)
            result.speedSampleCount = speed.count
            return result
        }
    }

    var count = 0, succeeded = 0, prompt = 0, completion = 0, cached = 0
    var charges = Charges()
    var byKind: [RequestKind: Charges] = [:]
    var savings = [String: Double]()
    var monthlyCosts = [String: Double]()
    var pricingItems = [PricingItem]()
    var groups = [SpeedGroup]()
    var speedSummary: (tps: Double, count: Int)?
    var trend = [RequestLedger.TrendBucket]()
    var providerOptions: [(UUID, String)] = []
    var modelOptions: [String] = []

    @concurrent
    static func load(scope: LedgerScope, container: ModelContainer, calendar: Calendar = .current) async throws -> LedgerReport {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var report = LedgerReport()
        var providers = Set<UUID>(), models = Set<String>(), pricingKeys = Set<String>()
        var samples = [String: Samples]()
        var buckets: [Date: (count: Int, tokens: Int)] = [:]
        let component: Calendar.Component = scope.period == .today ? .hour : (scope.period == .month ? .day : .month)
        var lastInterval: DateInterval?
        try context.enumerate(scope.descriptor(), batchSize: 256) { row in
            try Task.checkCancellation()
            if providers.insert(row.providerID).inserted { report.providerOptions.append((row.providerID, row.providerName)) }
            guard scope.providerID == nil || row.providerID == scope.providerID else { return }
            models.insert(row.modelID)
            guard scope.modelID == nil || row.modelID == scope.modelID else { return }
            report.count += 1
            report.prompt = LLMUsage.saturatedSum(report.prompt, LLMUsage.valid(row.promptTokens) ?? 0)
            report.completion = LLMUsage.saturatedSum(report.completion, LLMUsage.valid(row.completionTokens) ?? 0)
            report.cached = LLMUsage.saturatedSum(report.cached, LLMUsage.valid(row.cachedTokens) ?? 0)
            if row.status == .succeeded { report.succeeded += 1 }
            if lastInterval == nil || row.startedAt < lastInterval!.start || row.startedAt >= lastInterval!.end {
                lastInterval = calendar.dateInterval(of: component, for: row.startedAt)
            }
            let date = lastInterval?.start ?? row.startedAt
            let tokens = LLMUsage.combined(row.promptTokens, row.completionTokens) ?? 0
            let old = buckets[date] ?? (count: 0, tokens: 0)
            buckets[date] = (old.count + 1, LLMUsage.saturatedSum(old.tokens, tokens))
            guard !row.kind.isNonModelRequest else { return }
            let cost = row.estimatedCost, currency = row.chargeCurrency, hasPricing = row.hasModelPricing
            report.charges.add(row, cost: cost, currency: currency, hasPricing: hasPricing)
            report.byKind[row.kind, default: Charges()].add(row, cost: cost, currency: currency, hasPricing: hasPricing)
            if row.status != .running, let code = row.currency, let value = row.estimatedCacheSavings {
                report.savings[code, default: 0] += value
            }
            let key = "\(row.providerID)/\(row.modelID)"
            if !hasPricing, row.status != .running, row.status != .blocked, pricingKeys.insert(key).inserted {
                report.pricingItems.append(.init(providerID: row.providerID, modelID: row.modelID,
                                                 modelName: row.modelDisplayName, audio: row.kind.usesAudioPricing))
            }
            let id = key + "/" + row.kindRaw
            samples[id, default: Samples(group: .init(id: id, providerName: row.providerName,
                                                      modelName: row.modelDisplayName, kind: row.kind))]
                .add(row, cost: cost, currency: currency)
        }
        report.modelOptions = models.sorted()
        report.trend = buckets.map { .init(id: $0.key, date: $0.key, requestCount: $0.value.count, totalTokens: $0.value.tokens) }
            .sorted { $0.date < $1.date }
        let speeds = samples.values.flatMap(\.speed)
        if let median = RequestLedger.median(speeds) { report.speedSummary = (median, speeds.count) }
        report.groups = samples.values.map(\.summary).sorted {
            let lhs = $0.medianTPS ?? -1, rhs = $1.medianTPS ?? -1
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
        // The monthly budget is independent of the currently selected period, provider and model.
        if let interval = calendar.dateInterval(of: .month, for: scope.monthAnchor) {
            report.monthlyCosts = try costs(in: interval, context: context)
        }
        return report
    }

    static func costs(in interval: DateInterval, context: ModelContext) throws -> [String: Double] {
        let start = interval.start, end = interval.end, search = RequestKind.webSearch.rawValue, mcp = RequestKind.mcpTool.rawValue
        let monthly = FetchDescriptor<RequestRecord>(predicate: #Predicate {
            $0.startedAt >= start && $0.startedAt < end && $0.kindRaw != search && $0.kindRaw != mcp
        })
        var totals: [String: Double] = [:]
        try context.enumerate(monthly, batchSize: 256) { row in
            try Task.checkCancellation()
            guard row.status != .running, let code = row.chargeCurrency, let value = row.estimatedCost else { return }
            totals[code, default: 0] += value
        }
        return totals
    }
}
