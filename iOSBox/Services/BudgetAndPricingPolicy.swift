import Foundation
import SwiftData
import FugueCore

enum MonthlyBudgetLevel: Equatable {
    case unconfigured
    case normal
    case warning
    case exceeded
}

struct MonthlyBudgetEvaluation: Equatable {
    let spent: Double
    let limit: Double
    let currency: String
    let alertRatio: Double
    let ratio: Double
    let remaining: Double
    let level: MonthlyBudgetLevel
}

enum MonthlyBudgetEvaluator {
    static func formatInputAmount(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "" }
        return value.formatted(
            .number
                .grouping(.never)
                .precision(.fractionLength(0...4))
                .locale(Locale(identifier: "en_US_POSIX"))
        )
    }

    static func parseInputAmount(_ raw: String) -> Double {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("-") else { return 0 }
        let allowed = trimmed
            .filter { $0.isASCII && ($0.isNumber || $0 == "." || $0 == ",") }
        guard !allowed.isEmpty else { return 0 }

        let normalized: String
        let hasComma = allowed.contains(",")
        let hasDot = allowed.contains(".")
        if hasComma && hasDot {
            let lastComma = allowed.lastIndex(of: ",")!
            let lastDot = allowed.lastIndex(of: ".")!
            if lastDot > lastComma {
                // e.g. "1,000.50" -> "1000.50"
                normalized = allowed.replacingOccurrences(of: ",", with: "")
            } else {
                // e.g. "1.000,50" -> "1000.50"
                normalized = allowed.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
            }
        } else if hasComma {
            if allowed.wholeMatch(of: #/\d{1,3}(?:,\d{3})+/#) != nil {
                // Thousands grouping such as "1,000" or "12,500"
                normalized = allowed.replacingOccurrences(of: ",", with: "")
            } else if allowed.filter({ $0 == "," }).count == 1 {
                // European decimal such as "12,5"
                normalized = allowed.replacingOccurrences(of: ",", with: ".")
            } else {
                normalized = allowed.replacingOccurrences(of: ",", with: "")
            }
        } else {
            normalized = allowed
        }

        guard let parsed = Double(normalized), parsed.isFinite, parsed > 0 else { return 0 }
        return parsed
    }

    static func evaluate(
        spentByCurrency: [String: Double],
        limit: Double,
        currency: String,
        alertRatio: Double = 0.8
    ) -> MonthlyBudgetEvaluation {
        let trimmedCurrency = currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normalizedCurrency = trimmedCurrency.isEmpty ? "USD" : trimmedCurrency
        let matchedSpent = spentByCurrency[normalizedCurrency]
            ?? spentByCurrency.first(where: { $0.key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == normalizedCurrency })?.value
            ?? 0
        let spent = max(0, matchedSpent)
        let cleanAlertRatio = min(max(alertRatio.isFinite ? alertRatio : 0.8, 0.5), 0.95)

        guard limit.isFinite, limit > 0 else {
            return MonthlyBudgetEvaluation(
                spent: spent,
                limit: 0,
                currency: normalizedCurrency,
                alertRatio: cleanAlertRatio,
                ratio: 0,
                remaining: 0,
                level: .unconfigured
            )
        }

        let ratio = spent / limit
        let remaining = max(0, limit - spent)
        let level: MonthlyBudgetLevel
        if ratio >= 1.0 {
            level = .exceeded
        } else if ratio >= cleanAlertRatio {
            level = .warning
        } else {
            level = .normal
        }

        return MonthlyBudgetEvaluation(
            spent: spent,
            limit: limit,
            currency: normalizedCurrency,
            alertRatio: cleanAlertRatio,
            ratio: ratio,
            remaining: remaining,
            level: level
        )
    }

    @MainActor
    static func evaluateCurrentMonth(
        in context: ModelContext,
        preferences: AppPreferences,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> MonthlyBudgetEvaluation {
        let limit = preferences.monthlyBudgetLimit
        let currency = preferences.monthlyBudgetCurrency
        let alertRatio = preferences.monthlyBudgetAlertRatio
        guard limit.isFinite, limit > 0,
              let interval = calendar.dateInterval(of: .month, for: now) else {
            return evaluate(spentByCurrency: [:], limit: 0, currency: currency, alertRatio: alertRatio)
        }
        let start = interval.start
        let end = interval.end
        let searchRaw = RequestKind.webSearch.rawValue
        let mcpRaw = RequestKind.mcpTool.rawValue
        let descriptor = FetchDescriptor<RequestRecord>(
            predicate: #Predicate<RequestRecord> {
                $0.startedAt >= start && $0.startedAt < end && $0.kindRaw != searchRaw && $0.kindRaw != mcpRaw
            }
        )
        let monthRecords = (try? context.fetch(descriptor)) ?? []
        let spentByCurrency = RequestLedger.costs(monthRecords)
        return evaluate(spentByCurrency: spentByCurrency, limit: limit, currency: currency, alertRatio: alertRatio)
    }
}
