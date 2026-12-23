import Foundation
import FuguePersistence
import SwiftData
import FugueCore

enum LedgerPeriod: String, CaseIterable, Identifiable {
    case today, month, all
    var id: String { rawValue }
    var title: String {
        switch self {
        case .today: return String(localized: "按日")
        case .month: return String(localized: "按月")
        case .all: return String(localized: "全部")
        }
    }

    func dateInterval(for now: Date = Date(), calendar: Calendar = .current) -> DateInterval? {
        guard self != .all else { return nil }
        return calendar.dateInterval(of: self == .today ? .day : .month, for: now)
    }

    func includes(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard self != .all else { return true }
        guard let interval = dateInterval(for: now, calendar: calendar) else { return false }
        return date >= interval.start && date < interval.end
    }
}

enum RequestLedger {
    struct TokenUsage: Identifiable, Sendable {
        let id: RequestKind
        var requests = 0
        var reported = 0
        var input: Int?
        var output: Int?

        var total: Int { LLMUsage.saturatedSum(input ?? 0, output ?? 0) }
    }

    static func tokenUsageByKind(_ records: [RequestRecord]) -> [TokenUsage] {
        var groups: [RequestKind: TokenUsage] = [:]
        for record in records { accumulate(record, in: &groups) }
        return sortedUsage(groups)
    }

    @concurrent
    static func tokenUsage(in container: ModelContainer, month: DateInterval) async throws -> [TokenUsage] {
        let start = month.start, end = month.end
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<RequestRecord>(predicate: #Predicate { $0.startedAt >= start && $0.startedAt < end })
        descriptor.propertiesToFetch = [\.kindRaw, \.promptTokens, \.completionTokens]
        var groups: [RequestKind: TokenUsage] = [:]
        try context.enumerate(descriptor, batchSize: 256) { record in
            try Task.checkCancellation()
            accumulate(record, in: &groups)
        }
        return sortedUsage(groups)
    }

    private static func accumulate(_ record: RequestRecord, in groups: inout [RequestKind: TokenUsage]) {
        let kind = record.kind
        let input = LLMUsage.valid(record.promptTokens)
        let output = LLMUsage.valid(record.completionTokens)
        var usage = groups[kind] ?? TokenUsage(id: kind)
        usage.requests += 1
        if input != nil || output != nil { usage.reported += 1 }
        if let input { usage.input = LLMUsage.saturatedSum(usage.input ?? 0, input) }
        if let output { usage.output = LLMUsage.saturatedSum(usage.output ?? 0, output) }
        groups[kind] = usage
    }

    private static func sortedUsage(_ groups: [RequestKind: TokenUsage]) -> [TokenUsage] {
        return groups.values.sorted { lhs, rhs in
            if lhs.total != rhs.total { return lhs.total > rhs.total }
            if (lhs.reported > 0) != (rhs.reported > 0) { return lhs.reported > 0 }
            return lhs.id.rawValue < rhs.id.rawValue
        }
    }

    /// Approximate USD multiplier used strictly to order multi-currency summaries by spend magnitude
    /// without merging distinct currencies into a synthetic sum.
    private static func approximateUSDMultiplier(for currency: String) -> Double {
        switch currency.uppercased() {
        case "USD": return 1.0
        case "EUR": return 1.08
        case "GBP": return 1.27
        case "CNY": return 0.14
        case "HKD": return 0.128
        case "JPY": return 0.0067
        default: return 1.0
        }
    }

    static func sortedCurrencies(_ totals: [String: Double]) -> [String] {
        totals.keys.sorted { lhs, rhs in
            let lhsAmount = max(0, totals[lhs] ?? 0)
            let rhsAmount = max(0, totals[rhs] ?? 0)
            let lhsUSD = lhsAmount * approximateUSDMultiplier(for: lhs)
            let rhsUSD = rhsAmount * approximateUSDMultiplier(for: rhs)
            if lhsUSD != rhsUSD {
                return lhsUSD > rhsUSD
            }
            if lhsAmount != rhsAmount {
                return lhsAmount > rhsAmount
            }
            if (lhs == "USD") != (rhs == "USD") {
                return lhs == "USD"
            }
            return lhs < rhs
        }
    }

    static func costOverviewText(totals: [String: Double], modelRecords: [RequestRecord], requestCount: Int, compact: Bool = false) -> String {
        let ordered = sortedCurrencies(totals)
        func format(_ value: Double, _ currency: String) -> String {
            compact ? compactCostText(value, currency: currency) : costText(value, currency: currency)
        }
        if !ordered.isEmpty {
            if ordered.count == 1, let currency = ordered.first, let amount = totals[currency] {
                return format(amount, currency)
            }
            let first = ordered[0]
            let second = ordered[1]
            let combined = "\(format(totals[first] ?? 0, first)) + \(format(totals[second] ?? 0, second))"
            let extraCount = ordered.count - 2
            return extraCount > 0 ? "\(combined) +\(extraCount)" : combined
        }
        guard requestCount > 0 else { return "0" }
        guard !modelRecords.isEmpty else { return String(localized: "搜索费用另计") }
        let completed = modelRecords.filter { $0.status != .running && $0.status != .blocked }
        if completed.isEmpty {
            return modelRecords.contains { $0.status == .running } ? String(localized: "等待用量") : String(localized: "无计费记录")
        }
        let missingPrice = completed.contains { !$0.hasModelPricing }
        return missingPrice ? String(localized: "未定价") : String(localized: "缺少用量")
    }

    struct Group: Identifiable {
        let id: String
        let providerName: String
        let modelName: String
        let kind: RequestKind
        let records: [RequestRecord]

        let completed: [RequestRecord]
        let medianFirstOutputMs: Double?
        let medianFirstContentMs: Double?
        let medianTPS: Double?
        let speedSampleCount: Int
        let costs: [String: Double]

        init(id: String, providerName: String, modelName: String, kind: RequestKind, records: [RequestRecord]) {
            self.id = id
            self.providerName = providerName
            self.modelName = modelName
            self.kind = kind
            self.records = records
            completed = records.filter { $0.status == .succeeded }
            medianFirstOutputMs = median(completed.compactMap { $0.firstOutputMs.map(Double.init) })
            medianFirstContentMs = median(completed.compactMap { $0.firstContentMs.map(Double.init) })
            let speeds = completed.compactMap(\.tokensPerSecond)
            medianTPS = median(speeds)
            speedSampleCount = speeds.count
            costs = RequestLedger.costs(records)
        }

    }

    static func groups(_ records: [RequestRecord]) -> [Group] {
        let grouped = Dictionary(grouping: records) { "\($0.providerID)/\($0.modelID)/\($0.kindRaw)" }
        return grouped.compactMap { key, records in
            guard let latest = records.max(by: { $0.startedAt < $1.startedAt }) else { return nil }
            return Group(id: key, providerName: latest.providerName, modelName: latest.modelDisplayName,
                         kind: latest.kind, records: records)
        }.sorted {
            let lhs = $0.medianTPS ?? -1
            let rhs = $1.medianTPS ?? -1
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
    }

    static func median(_ values: [Double]) -> Double? {
        let values = values.filter(\.isFinite).sorted()
        guard !values.isEmpty else { return nil }
        let mid = values.count / 2
        return values.count.isMultiple(of: 2) ? (values[mid - 1] + values[mid]) / 2 : values[mid]
    }

    private static func sumByCurrency(_ records: [RequestRecord], currency: (RequestRecord) -> String?, amount: (RequestRecord) -> Double?) -> [String: Double] {
        var result: [String: Double] = [:]
        for record in records where record.status != .running {
            if let currency = currency(record), let value = amount(record) {
                result[currency, default: 0] += value
            }
        }
        return result
    }

    static func costs(_ records: [RequestRecord]) -> [String: Double] {
        sumByCurrency(records, currency: \.chargeCurrency, amount: \.estimatedCost)
    }

    static func cacheSavings(_ records: [RequestRecord]) -> [String: Double] {
        sumByCurrency(records, currency: \.currency, amount: \.estimatedCacheSavings)
    }

    struct TrendBucket: Identifiable {
        let id: Date
        let date: Date
        let requestCount: Int
        let totalTokens: Int
    }

    static func costText(_ value: Double, currency: String) -> String {
        if value > 0 && value < 0.000001 {
            let threshold = 0.000001.formatted(.number.precision(.fractionLength(6)))
            return "\(currency) <\(threshold)"
        }
        return "\(currency) \(value.formatted(.number.precision(.fractionLength(0...6))))"
    }

    /// Headline-friendly amount: 2 decimals from 1 upward, 3 significant digits below 1,
    /// and `< 0.0001` for tiny non-zero totals (never shown as zero).
    static func compactCostText(_ value: Double, currency: String) -> String {
        if value > 0 && value < 0.0001 {
            return "\(currency) <\(0.0001.formatted(.number.precision(.fractionLength(4))))"
        }
        if value >= 1 {
            return "\(currency) \(value.formatted(.number.precision(.fractionLength(2))))"
        }
        return "\(currency) \(value.formatted(.number.precision(.significantDigits(1...3))))"
    }

    static func seconds(_ milliseconds: Int) -> String {
        String(format: "%.2f s", Double(milliseconds) / 1000)
    }

    struct PricingChange {
        let provider: ProviderConfig
        let models: [ModelSpec]
        let backfill: [ModelSpec]
    }

    /// All SwiftData changes commit together. Supplemental rates become visible only after commit.
    @MainActor
    @discardableResult
    static func savePricing(_ changes: [PricingChange], in context: ModelContext,
                            priceStore: CachePriceSnapshotStore = .shared,
                            save: (ModelContext) throws -> Void = { try $0.save() }) throws -> Int {
        guard !changes.isEmpty else { return 0 }
        if context.hasChanges { try context.save() }
        try LedgerPriceRecovery.prepareForRead(in: context.container, store: priceStore)
        let providers = changes.filter { !$0.backfill.isEmpty }.map { $0.provider.id }
        let records = providers.isEmpty ? [] : try context.fetch(FetchDescriptor<RequestRecord>(
            predicate: #Predicate { providers.contains($0.providerID) }
        ))
        let grouped = Dictionary(grouping: records, by: \.providerID)
        var count = 0
        var supplemental: [UUID: CachePriceSnapshotStore.Pair] = [:]
        do {
            for change in changes {
                change.provider.models = change.models
                let byModel = Dictionary(grouping: grouped[change.provider.id] ?? [], by: \.modelID)
                for spec in change.backfill {
                    count += try backfillUnpricedRecords(in: byModel[spec.id] ?? [], providerID: change.provider.id,
                                                         modelID: spec.id, spec: spec) { staged in
                        supplemental.merge(staged) { _, new in new }
                    }
                }
            }
            try LedgerPriceRecovery.stage(supplemental, in: context)
            try save(context)
        } catch {
            context.rollback()
            throw error
        }
        if !supplemental.isEmpty {
            try? LedgerPriceRecovery.publish(in: context.container, store: priceStore, notify: false)
        }
        NotificationCenter.default.post(name: .fugueLedgerPricesCommitted, object: context.container)
        return count
    }

    @MainActor
    @discardableResult
    static func backfillUnpricedRecords(in records: [RequestRecord], providerID: UUID, modelID: String,
                                        spec: ModelSpec, applySupplemental: ([UUID: CachePriceSnapshotStore.Pair]) -> Void
                                            = CachePriceSnapshotStore.shared.setBatch) throws -> Int {
        var cacheBatch: [UUID: CachePriceSnapshotStore.Pair] = [:]
        guard let currency = spec.priceCurrency,
              RequestRecord.currencies.contains(currency) else { return 0 }
        let inPrice = RequestRecord.validPrice(spec.inputPricePerMillion)
        let outPrice = RequestRecord.validPrice(spec.outputPricePerMillion)
        let hasTextPricing = inPrice != nil && outPrice != nil
        let hasAudioPricing = spec.audioRates != nil || inPrice != nil
        guard hasTextPricing || hasAudioPricing else { return 0 }

        let readPrice = RequestRecord.validPrice(spec.cacheReadPricePerMillion)
        let writePrice = RequestRecord.validPrice(spec.cacheWritePricePerMillion)
        let lcIn = RequestRecord.validPrice(spec.longContextInputPricePerMillion)
        let lcOut = RequestRecord.validPrice(spec.longContextOutputPricePerMillion)
        let lcCached = RequestRecord.validPrice(spec.longContextCachedInputPricePerMillion)
        let supplementalPair: CachePriceSnapshotStore.Pair? =
            (readPrice != nil || writePrice != nil || spec.priceSource != nil || lcIn != nil || lcOut != nil || lcCached != nil)
            ? .init(read: readPrice, write: writePrice, priceSource: spec.priceSource,
                    longContextInput: lcIn, longContextOutput: lcOut, longContextCachedInput: lcCached)
            : nil
        let decoder = JSONDecoder()
        var updatedCount = 0

        for record in records where record.providerID == providerID && record.modelID == modelID && !record.kind.isNonModelRequest && !record.hasModelPricing {
            if record.kind.usesAudioPricing {
                guard let context = record.modelContext,
                      let meterRow = try PracticeMeterRecord.find(record.id, in: context) else { continue }
                var meter = try decoder.decode(PracticeMeter.self, from: meterRow.data)
                if meter.rates == nil, let rates = spec.audioRates {
                    meter.rates = rates
                    try meterRow.setMeter(meter)
                }
                record.currency = currency
                if let inPrice { record.inputPricePerMillion = inPrice }
                if let outPrice { record.outputPricePerMillion = outPrice }
                if let supplementalPair { cacheBatch[record.id] = supplementalPair }
                // Only count as backfilled when the record actually becomes priceable now.
                if meter.cost(currency: currency, inputPricePerMillion: record.inputPricePerMillion,
                              outputPricePerMillion: record.outputPricePerMillion,
                              cacheReadPricePerMillion: readPrice ?? record.cacheReadPricePerMillion) != nil {
                    updatedCount += 1
                }
            } else if let inPrice, let outPrice {
                record.inputPricePerMillion = inPrice
                record.outputPricePerMillion = outPrice
                record.currency = currency
                if let supplementalPair { cacheBatch[record.id] = supplementalPair }
                updatedCount += 1
            }
        }
        applySupplemental(cacheBatch)
        return updatedCount
    }

}
