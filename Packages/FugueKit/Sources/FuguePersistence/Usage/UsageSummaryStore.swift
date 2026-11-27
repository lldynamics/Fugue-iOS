import Foundation
import Synchronization

public struct UsageSummarySnapshot: Codable, Equatable, Sendable {
    public var monthIdentifier: String
    public var monthlyRequestCount: Int
    public var allTimeRequestCount: Int
    public var monthlyInputTokens: Int
    public var monthlyOutputTokens: Int
    public var allTimeInputTokens: Int
    public var allTimeOutputTokens: Int
    public var monthlyCostByCurrency: [String: Double]
    public var allTimeCostByCurrency: [String: Double]
    public var perProviderMonthlyCost: [String: [String: Double]]
    public var recentFirstOutputMsSample: [Double]
    public var recentTPSSample: [Double]
    public var isBootstrapped: Bool
    public var updatedAt: Date

    public init(
        monthIdentifier: String = UsageSummaryStore.currentMonthIdentifier(),
        monthlyRequestCount: Int = 0,
        allTimeRequestCount: Int = 0,
        monthlyInputTokens: Int = 0,
        monthlyOutputTokens: Int = 0,
        allTimeInputTokens: Int = 0,
        allTimeOutputTokens: Int = 0,
        monthlyCostByCurrency: [String: Double] = [:],
        allTimeCostByCurrency: [String: Double] = [:],
        perProviderMonthlyCost: [String: [String: Double]] = [:],
        recentFirstOutputMsSample: [Double] = [],
        recentTPSSample: [Double] = [],
        isBootstrapped: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.monthIdentifier = monthIdentifier
        self.monthlyRequestCount = monthlyRequestCount
        self.allTimeRequestCount = allTimeRequestCount
        self.monthlyInputTokens = monthlyInputTokens
        self.monthlyOutputTokens = monthlyOutputTokens
        self.allTimeInputTokens = allTimeInputTokens
        self.allTimeOutputTokens = allTimeOutputTokens
        self.monthlyCostByCurrency = monthlyCostByCurrency
        self.allTimeCostByCurrency = allTimeCostByCurrency
        self.perProviderMonthlyCost = perProviderMonthlyCost
        self.recentFirstOutputMsSample = recentFirstOutputMsSample
        self.recentTPSSample = recentTPSSample
        self.isBootstrapped = isBootstrapped
        self.updatedAt = updatedAt
    }

    public var medianFirstOutputMs: Double? {
        Self.median(recentFirstOutputMsSample)
    }

    public var medianTPS: Double? {
        Self.median(recentTPSSample)
    }

    private static func median(_ values: [Double]) -> Double? {
        let valid = values.filter(\.isFinite).sorted()
        guard !valid.isEmpty else { return nil }
        let mid = valid.count / 2
        return valid.count.isMultiple(of: 2) ? (valid[mid - 1] + valid[mid]) / 2 : valid[mid]
    }
}

/// Thread-safe incremental telemetry summary backed by `Synchronization.Mutex` and atomic disk cache.
/// Eliminates the need for the home workspace to execute an unbounded `@Query var records: [RequestRecord]`.
public final class UsageSummaryStore: Sendable {
    public static let shared = UsageSummaryStore(fileURL: UsageSummaryStore.defaultFileURL())

    private static let maxVelocitySamples = 200
    private let fileURL: URL?
    private let state: Mutex<UsageSummarySnapshot>

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        let loaded: UsageSummarySnapshot
        if let fileURL,
           let data = try? Data(contentsOf: fileURL),
           var decoded = try? JSONDecoder().decode(UsageSummarySnapshot.self, from: data) {
            let currentMonth = Self.currentMonthIdentifier()
            if decoded.monthIdentifier != currentMonth {
                decoded.monthIdentifier = currentMonth
                decoded.monthlyRequestCount = 0
                decoded.monthlyInputTokens = 0
                decoded.monthlyOutputTokens = 0
                decoded.monthlyCostByCurrency = [:]
                decoded.perProviderMonthlyCost = [:]
            }
            loaded = decoded
        } else {
            loaded = UsageSummarySnapshot()
        }
        self.state = Mutex(loaded)
    }

    public static func defaultFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("fugue-usage-summary.json")
    }

    public static func currentMonthIdentifier(date: Date = Date(), calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        return String(format: "%04d-%02d", year, month)
    }

    public func currentSnapshot() -> UsageSummarySnapshot {
        state.withLock { $0 }
    }

    public func recordCompletedRequest(
        startedAt: Date,
        providerID: UUID,
        succeeded: Bool,
        promptTokens: Int?,
        completionTokens: Int?,
        cost: Double?,
        currency: String?,
        firstOutputMs: Int?,
        tokensPerSecond: Double?
    ) {
        let nowMonth = Self.currentMonthIdentifier()
        let requestMonth = Self.currentMonthIdentifier(date: startedAt)
        let snapshotToSave: UsageSummarySnapshot = state.withLock { s in
            if s.monthIdentifier != nowMonth {
                s.monthIdentifier = nowMonth
                s.monthlyRequestCount = 0
                s.monthlyInputTokens = 0
                s.monthlyOutputTokens = 0
                s.monthlyCostByCurrency = [:]
                s.perProviderMonthlyCost = [:]
            }

            s.allTimeRequestCount += 1
            let safeIn = max(0, promptTokens ?? 0)
            let safeOut = max(0, completionTokens ?? 0)
            s.allTimeInputTokens = s.allTimeInputTokens + safeIn
            s.allTimeOutputTokens = s.allTimeOutputTokens + safeOut

            if let currency, !currency.isEmpty, let cost, cost.isFinite, cost >= 0 {
                s.allTimeCostByCurrency[currency, default: 0] += cost
                if requestMonth == nowMonth {
                    s.monthlyCostByCurrency[currency, default: 0] += cost
                    var providerMap = s.perProviderMonthlyCost[providerID.uuidString] ?? [:]
                    providerMap[currency, default: 0] += cost
                    s.perProviderMonthlyCost[providerID.uuidString] = providerMap
                }
            }

            if requestMonth == nowMonth {
                s.monthlyRequestCount += 1
                s.monthlyInputTokens += safeIn
                s.monthlyOutputTokens += safeOut
            }

            if succeeded {
                if let firstOutputMs, firstOutputMs > 0 {
                    s.recentFirstOutputMsSample.append(Double(firstOutputMs))
                    if s.recentFirstOutputMsSample.count > Self.maxVelocitySamples {
                        s.recentFirstOutputMsSample.removeFirst(s.recentFirstOutputMsSample.count - Self.maxVelocitySamples)
                    }
                }
                if let tps = tokensPerSecond, tps.isFinite, tps > 0 {
                    s.recentTPSSample.append(tps)
                    if s.recentTPSSample.count > Self.maxVelocitySamples {
                        s.recentTPSSample.removeFirst(s.recentTPSSample.count - Self.maxVelocitySamples)
                    }
                }
            }

            s.isBootstrapped = true
            s.updatedAt = Date()
            return s
        }
        persist(snapshotToSave)
    }

    public func replaceSummary(_ snapshot: UsageSummarySnapshot) {
        var copy = snapshot
        copy.isBootstrapped = true
        copy.updatedAt = Date()
        state.withLock { $0 = copy }
        persist(copy)
    }

    public func reset() {
        let fresh = UsageSummarySnapshot()
        state.withLock { $0 = fresh }
        if let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private func persist(_ snapshot: UsageSummarySnapshot) {
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // Summary cache is strictly derived telemetry; failures are non-fatal.
        }
    }
}
