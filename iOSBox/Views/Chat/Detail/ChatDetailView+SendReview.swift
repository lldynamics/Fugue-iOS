import SwiftData
import SwiftUI
import FugueCore

enum SendReviewPolicy {
    struct Input: Equatable, Sendable {
        var force: Bool
        var action: TurnReviewPrompt.Action
        var hasTurnBudget: Bool
        var hasProjectSpendingLimit: Bool
        var hasMonthlyBudgetLimit: Bool
        var hasTools: Bool
        var usesSearch: Bool
        var usesNativeGrounding: Bool
        var hasIncludedMemories: Bool
        var hasKnowledge: Bool
        var attachmentCount: Int
        var quoteCount: Int
        var targetCount: Int
        var hasRouteNotice: Bool
        var hasCustomHistorySelection: Bool
        var skipRoutineSendReview: Bool
    }

    static func requiresReview(_ input: Input, hasSpendingAlert: () -> Bool) -> Bool {
        let highRisk = input.force || input.action != .send || input.hasTurnBudget ||
            input.hasTools || input.usesSearch || input.usesNativeGrounding ||
            input.targetCount > 1 || input.hasRouteNotice
        if highRisk { return true }
        let routineTriggers = input.hasProjectSpendingLimit || input.hasMonthlyBudgetLimit ||
            input.hasIncludedMemories || input.hasKnowledge ||
            input.attachmentCount > 0 || input.quoteCount > 0 ||
            input.hasCustomHistorySelection
        guard routineTriggers else { return false }
        if !input.skipRoutineSendReview { return true }
        return hasSpendingAlert()
    }
}

extension ChatDetailView {
    /// Every entry point passes the same reviewed options through the recipient
    /// authorization step. A changed branch, tool list or budget invalidates it.
    func reviewTurn(_ prompt: TurnReviewPrompt, answers: [ResolvedModelTarget], title: ResolvedModelTarget? = nil,
                    automaticPlan: AutomaticAIRecipientPlan, force: Bool = false, route: String? = nil,
                    previousSearch: Bool = false, isCurrent: @escaping () -> Bool,
                    send: @escaping (GenerationOptions, @escaping () -> Bool) -> Void) {
        guard sendReview == nil, reviewedSend == nil else { return }
        let targets = answers.filter(isReady)
        guard !targets.isEmpty else { sendBlockedReason = .noAvailableModel; return }
        let memories: [ChatSendReview.MemoryItem]
        do { memories = try prompt.reviewedMemories(in: conversation, context: modelContext) }
        catch { presentHistoryError(error.localizedDescription); return }
        let query = prompt.options.searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
        let readsPage = query.flatMap(TavilySearchClient.explicitPageURL) != nil
        let hasSearchTool = prompt.tools.contains { $0.name == "web_search" }
        let usesSearch = query != nil || hasSearchTool
        let native = !conversation.isGroupMode && conversation.assistanceSettings.enableNativeGrounding
        let destination = WebSearchClient.manualDestination(query: query)
        let canSearch = WebSearchClient.isConfigured(engine: readsPage ? .tavily : nil)
        let allTargets = targets + (title.map { [$0] } ?? [])
        let identities = recipientIdentities(for: allTargets)
        let snapshot = ConversationTree.reviewSnapshot(in: conversation)
        let settings = conversation.assistanceSettingsData
        let limits = TurnReviewSettings(conversation, preferences: preferences)
        let budget = prompt.action == .send ? requestOptions.budget : nil
        let validate = {
            guard ChatExecutionUtilities.isAlive(conversation), !appEnvironment.lockController.effectiveIsLocked(),
                  settings == conversation.assistanceSettingsData,
                  limits == TurnReviewSettings(conversation, preferences: preferences),
                  prompt.action != .send || budget == requestOptions.budget,
                  snapshot == ConversationTree.reviewSnapshot(in: conversation),
                  answers.filter(isReady) == targets, recipientIdentities(for: allTargets) == identities,
                  !usesSearch || (WebSearchClient.manualDestination(query: query) == destination &&
                                 WebSearchClient.isConfigured(engine: readsPage ? .tavily : nil) == canSearch),
                  prompt.tools == TurnExecutionCoordinator.agentTools(for: conversation,
                      omitKnowledge: prompt.options.omitKnowledge,
                      enabled: prompt.action != .continuation && !conversation.isGroupMode && conversation.assistanceSettings.enableAgentTools),
                  (try? prompt.reviewedMemories(in: conversation, context: modelContext)) == memories else { return false }
            return isCurrent()
        }
        func costReview() -> TurnCostReview {
            TurnCostReview(targets: targets, providers: providers, conversation: conversation,
                           turnBudget: budget, context: modelContext,
                           monthly: .init(limit: preferences.monthlyBudgetLimit, currency: preferences.monthlyBudgetCurrency,
                                          alertRatio: preferences.monthlyBudgetAlertRatio, context: modelContext))
        }
        func estimates(_ ids: Set<UUID>) -> [TokenEstimator.Estimate] {
            targets.map { target in
                TokenEstimator.estimateUpcomingInput(conversation: conversation, providers: providers,
                    draftText: prompt.topic, attachments: [], quotedText: nil, target: target,
                    omitMemory: prompt.options.omitMemory, omitKnowledge: prompt.options.omitKnowledge,
                    selectedMemoryIDs: ids, historySelection: prompt.options.historySelection, review: prompt)
            }
        }
        let policyInput = SendReviewPolicy.Input(
            force: force,
            action: prompt.action,
            hasTurnBudget: budget != nil,
            hasProjectSpendingLimit: (conversation.assistanceSettings.project?.spendingLimit ?? 0) > 0,
            hasMonthlyBudgetLimit: preferences.monthlyBudgetLimit > 0,
            hasTools: !prompt.tools.isEmpty,
            usesSearch: usesSearch,
            usesNativeGrounding: native,
            hasIncludedMemories: memories.contains(where: \.included),
            hasKnowledge: !prompt.knowledgeIDs.isEmpty,
            attachmentCount: prompt.attachmentCount,
            quoteCount: prompt.quoteCount,
            targetCount: targets.count,
            hasRouteNotice: route != nil,
            hasCustomHistorySelection: prompt.options.historySelection != nil,
            skipRoutineSendReview: preferences.skipRoutineSendReview
        )
        var evaluatedCost: TurnCostReview?
        let mustReview = SendReviewPolicy.requiresReview(policyInput) {
            let review = costReview()
            evaluatedCost = review
            let includedMemoryIDs = Set(memories.filter(\.included).map(\.id))
            return review.evaluate(estimates(includedMemoryIDs)).spendingNotice != nil
        }
        let cost = mustReview ? (evaluatedCost ?? costReview()) : nil
        let proceed: (Set<UUID>?) -> Void = { selected in
            var approved = prompt.options
            approved.selectedMemoryIDs = selected ?? approved.selectedMemoryIDs
            approved.automaticAIPlan = automaticPlan
            approved.approvedSearchDestination = destination
            approved.searchDestinationWasReviewed = usesSearch
            let stillCurrent = {
                guard validate() else { return false }
                guard let cost, selected != nil else { return true }
                let latest = costReview()
                return latest.limits == cost.limits && latest.specs == cost.specs && latest.monthly == cost.monthly
            }
            guard stillCurrent() else { presentHistoryError(AppCompliance.RequestChanged().localizedDescription); return }
            authorize(allTargets, search: usesSearch, tools: !prompt.tools.isEmpty, automaticPlan: automaticPlan,
                      pageReader: readsPage ? destination : nil, isCurrent: stillCurrent) {
                send(approved, stillCurrent)
            }
        }
        guard let cost else { proceed(nil); return }

        var searchRecipients: [String] = []
        if usesSearch {
            if canSearch, let destination { searchRecipients.append(destination.displayName) }
            else if query != nil { searchRecipients.append(String(localized: "未配置外部搜索服务")) }
        }
        if native { searchRecipients.append(String(localized: "回答模型的原生联网")) }
        let adjust: (() -> Void)? = prompt.action == .send ? {
            reviewedSend = { presentSheet(.model) }
            sendReview = nil
        } : nil
        inputFocused = false
        sendReview = ChatSendReview(action: prompt.action, historySelection: prompt.options.historySelection,
            messageCount: prompt.messageCount, quoteCount: prompt.quoteCount, toolNames: prompt.tools.map(\.name),
            route: route, previousSearch: previousSearch, answerRecipients: recipients(for: targets),
            titleRecipient: title.flatMap { recipients(for: [$0]).first }, attachmentCount: prompt.attachmentCount,
            knowledgeCount: prompt.knowledgeIDs.count,
            searchRecipient: searchRecipients.isEmpty ? nil : searchRecipients.joined(separator: " · "),
            searchQuery: query, requestCount: String(targets.count), estimateSelection: { cost.evaluate(estimates($0)) },
            adjustModels: adjust, memories: memories, automaticRecipients: automaticPlan.disclosures, send: proceed)
    }
}

private struct TurnReviewSettings: Equatable {
    let system: String
    let contextLimit: Int
    let outputLimit: Int
    let historyBudget: Int
    let mediaLimit: Int
    let excerpt: Bool
    let summary: Bool
    let batch: Bool
    let monthlyLimit: Double
    let currency: String
    let ratio: Double

    @MainActor init(_ chat: Conversation, preferences: AppPreferences) {
        system = chat.systemPrompt
        contextLimit = chat.contextMessageLimit
        outputLimit = chat.maxOutputTokens
        historyBudget = preferences.historyTextBudget
        mediaLimit = preferences.mediaMessageLimit
        excerpt = preferences.excerptHistoricalDocuments
        summary = preferences.autoRollingSummaryEnabled
        batch = preferences.batchRollingSummaries
        monthlyLimit = preferences.monthlyBudgetLimit
        currency = preferences.monthlyBudgetCurrency
        ratio = preferences.monthlyBudgetAlertRatio
    }
}
