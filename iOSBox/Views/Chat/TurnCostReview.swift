import Foundation
import SwiftData
import FugueCore

/// Budget state is captured once for the review. Memory switches only re-estimate
/// the reviewed prompt, so they never scan the whole ledger on each tap.
@MainActor
struct TurnCostReview {
    struct Limit: Equatable {
        let name: String
        let budget: TurnBudget
        let spent: Double?
        var knownSubtotal: Double?
    }

    struct Monthly: Equatable {
        let month: DateInterval?
        let limit: Double
        let currency: String
        let alertRatio: Double
        let spent: Double?

        init?(limit: Double, currency: String, alertRatio: Double, context: ModelContext, now: Date = .now) {
            guard limit > 0 else { return nil }
            self.limit = limit
            self.currency = currency
            self.alertRatio = alertRatio
            month = Calendar.current.dateInterval(of: .month, for: now)
            if let month, let totals = try? LedgerReport.costs(in: month, context: context) {
                spent = totals[currency] ?? 0
            } else {
                spent = nil
            }
        }

        func notice(_ estimates: [TokenEstimator.Estimate]) -> String {
            guard let spent else { return String(localized: "本月预算数据暂不可用。") }
            let knownInput = estimates.compactMap(\.cost).filter { $0.currency == currency }.reduce(0) { $0 + $1.amount }
            let projected = MonthlyBudgetEvaluator.evaluate(spentByCurrency: [currency: spent + knownInput],
                limit: limit, currency: currency, alertRatio: alertRatio)
            let current = RequestLedger.costText(spent, currency: currency)
            let total = RequestLedger.costText(projected.limit, currency: currency)
            let remaining = RequestLedger.costText(max(0, projected.limit - spent), currency: currency)
            let estimate = RequestLedger.costText(knownInput, currency: currency)
            var notice = String(localized: "本月已知费用 \(current) / \(total)，本次已知同币种输入约 \(estimate)。")
            notice += " " + String(localized: "剩余 \(remaining) / \(total)")
            if projected.level == .exceeded { notice += " " + String(localized: "已达或预计达到预算上限。") }
            else if projected.level == .warning { notice += " " + String(localized: "已达或预计达到预算预警线。") }
            return notice
        }
    }

    let targets: [ResolvedModelTarget]
    let specs: [ModelSpec?]
    let outputTokens: Int
    let limits: [Limit]
    let monthly: Monthly?

    init(targets: [ResolvedModelTarget], providers: [ProviderConfig], conversation: Conversation,
         turnBudget: TurnBudget?, context: ModelContext,
         monthly: Monthly? = nil) {
        self.targets = targets
        self.specs = targets.map { target in
            providers.first { $0.id == target.providerID }?.models.first { $0.id == target.modelID }
        }
        outputTokens = conversation.maxOutputTokens > 0 ? conversation.maxOutputTokens : 1_000
        self.monthly = monthly
        var limits: [Limit] = []
        if let turnBudget {
            limits.append(.init(name: String(localized: "本次预算（可选）"), budget: turnBudget, spent: 0))
        }
        if let project = conversation.assistanceSettings.project, let amount = project.spendingLimit, amount > 0 {
            let currency = project.currency ?? "CNY"
            let spent = try? Self.spending(project: project, currency: currency, context: context)
            limits.append(.init(name: String(localized: "项目预算"), budget: .init(currency: currency, amount: amount),
                                spent: spent?.complete == true ? spent?.known : nil, knownSubtotal: spent?.known))
        }
        self.limits = limits
    }

    static func spending(project: ChatProject, currency: String, context: ModelContext) throws -> (known: Double, complete: Bool) {
        var members: [UUID] = []
        var chats = FetchDescriptor<Conversation>(predicate: #Predicate { $0.assistanceSettingsData != nil })
        chats.propertiesToFetch = [\.id, \.assistanceSettingsData]
        try context.enumerate(chats, batchSize: 128) { chat in
            if chat.assistanceSettings.project?.id == project.id { members.append(chat.id) }
        }
        var total = 0.0
        var complete = true
        for start in stride(from: 0, to: members.count, by: 400) {
            let ids = Array(members[start..<min(members.count, start + 400)])
            let rows = FetchDescriptor<RequestRecord>(predicate: #Predicate { ids.contains($0.conversationID) })
            try context.enumerate(rows, batchSize: 256) { row in
                guard row.status != .blocked, !row.kind.isNonModelRequest else { return }
                guard row.status != .running, let cost = row.estimatedCost, row.chargeCurrency == currency else {
                    complete = false
                    return
                }
                total += cost
            }
        }
        return (total, complete)
    }

    func evaluate(_ estimates: [TokenEstimator.Estimate]) -> ChatSendReview.Costs {
        let inputs = zip(targets, estimates).map { target, estimate in
            ChatSendReview.InputEstimate(id: target.id, name: target.providerName + " · " + target.modelDisplayName,
                                         cost: estimate.estimatedCostText, tokens: estimate.inputTokens)
        }
        var warnings = [String]()
        var details = [String]()
        for limit in limits {
            let budget = limit.budget
            let amounts = zip(specs, estimates).compactMap { spec, estimate -> Double? in
                guard let spec else { return nil }
                return ModelRecommendation.cost(spec, currency: budget.currency, input: estimate.inputTokens, output: outputTokens)
            }
            let amount = amounts.count == targets.count && !amounts.isEmpty ? amounts.reduce(0, +) : nil
            let total = RequestLedger.costText(budget.amount, currency: budget.currency)
            if let spent = limit.spent {
                let remaining = RequestLedger.costText(max(0, budget.amount - spent), currency: budget.currency)
                details.append(limit.name + " · " + String(localized: "剩余 \(remaining) / \(total)"))
            }
            if limit.spent == nil, let known = limit.knownSubtotal {
                let subtotal = RequestLedger.costText(known, currency: budget.currency)
                details.append(limit.name + " · " + String(localized: "已知费用") + " " + subtotal + " / " + total)
            }
            if budget.needsConfirmation(estimate: amount, spent: limit.spent ?? .nan) {
                let projected = amount.flatMap { cost in limit.spent.map { RequestLedger.costText(cost + $0, currency: budget.currency) } }
                warnings.append(limit.name + " · " + (projected ?? String(localized: "费用未知")) + " / " + total)
            }
        }
        if let month = monthly?.notice(estimates) { details.append(month) }
        if !warnings.isEmpty {
            warnings.append(String(localized: "含备用模型估算。可减少历史或附件后重试，实际费用可能更高。"))
        }
        return .init(inputs: inputs, budgetNotice: details.isEmpty ? nil : details.joined(separator: "\n"),
                     spendingNotice: warnings.isEmpty ? nil : warnings.joined(separator: "\n"))
    }
}
