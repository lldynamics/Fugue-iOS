import Foundation
import SwiftData
import FugueCore

extension Notification.Name {
    static let fugueLedgerPricesCommitted = Notification.Name("fugue.ledgerPricesCommitted")
}

/// A sidebar projection of committed ledger rows. Each window reads its own database.
actor MonthlySpendProjection {
    private struct Charge {
        let currency: String?
        let amount: Double?
        let missingPrice: Bool
    }
    private weak var source: ModelContainer?
    private var month: DateInterval?
    private var charges: [PersistentIdentifier: Charge] = [:]
    private var totals: [String: Double] = [:]
    private var pricedCounts: [String: Int] = [:]
    private var missingPrices = 0

    func text(in container: ModelContainer, changed: Set<PersistentIdentifier>? = nil,
              now: Date = .now, calendar: Calendar = .current) throws -> String? {
        guard let interval = calendar.dateInterval(of: .month, for: now) else { return nil }
        let start = interval.start, end = interval.end
        let context = ModelContext(container)
        let web = RequestKind.webSearch.rawValue, mcp = RequestKind.mcpTool.rawValue, running = RequestStatus.running.rawValue
        let blocked = RequestStatus.blocked.rawValue
        if source === container, month == interval, let changed, changed.count <= 64 {
            // Query committed rows in a fresh context. A deletion returns no replacement.
            let keys = Array(changed)
            let updated = try context.fetch(FetchDescriptor<RequestRecord>(predicate: #Predicate {
                keys.contains($0.persistentModelID) && $0.startedAt >= start && $0.startedAt < end &&
                $0.kindRaw != web && $0.kindRaw != mcp && $0.statusRaw != running && $0.statusRaw != blocked
            }))
            for key in changed {
                guard let old = charges.removeValue(forKey: key) else { continue }
                if old.missingPrice { missingPrices -= 1 }
                if let code = old.currency, let amount = old.amount {
                    totals[code, default: 0] -= amount
                    pricedCounts[code, default: 0] -= 1
                    if pricedCounts[code] == 0 { totals.removeValue(forKey: code) }
                }
            }
            for item in updated { add(item) }
        } else {
            let rows = try context.fetch(FetchDescriptor<RequestRecord>(predicate: #Predicate {
                $0.startedAt >= start && $0.startedAt < end && $0.kindRaw != web && $0.kindRaw != mcp &&
                $0.statusRaw != running && $0.statusRaw != blocked
            }))
            charges.removeAll(keepingCapacity: true)
            totals.removeAll(keepingCapacity: true)
            pricedCounts.removeAll(keepingCapacity: true)
            missingPrices = 0
            for row in rows { add(row) }
            month = interval
            source = container
        }
        guard !charges.isEmpty else { return nil }
        let amount: String
        if totals.isEmpty {
            amount = missingPrices > 0 ? String(localized: "未定价") : String(localized: "缺少用量")
        } else {
            amount = RequestLedger.costOverviewText(totals: totals, modelRecords: [], requestCount: charges.count, compact: true)
        }
        return String(localized: "本月 \(amount)")
    }

    private func add(_ record: RequestRecord) {
        let cost = record.estimatedCost
        let entry = Charge(currency: record.chargeCurrency, amount: cost, missingPrice: cost == nil && !record.hasModelPricing)
        charges[record.persistentModelID] = entry
        if entry.missingPrice { missingPrices += 1 }
        if let code = entry.currency, let amount = entry.amount {
            totals[code, default: 0] += amount
            pricedCounts[code, default: 0] += 1
        }
    }
}
