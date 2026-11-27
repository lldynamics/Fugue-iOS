import Foundation

enum TokenSavingsPreset: String {
    case standard, economy, custom

    var options: TokenSavingsOptions? {
        switch self {
        case .standard: return .standard
        case .economy: return .economy
        case .custom: return nil
        }
    }
}

struct TokenSavingsOptions: Codable, Equatable {
    var historyTextBudget = 0
    var excerptHistoricalDocuments = true
    var deduplicateToolResults = false
    var relevantMemoryOnly = false
    var autoRollingSummaryEnabled = false
    var batchRollingSummaries = false
    var friendMemoryInterval = 4
    var toolRoundLimit = 6
    var compactKnowledgeReferences = false
    var mediaMessageLimit = 2

    static let standard = Self()
    static let economy = Self(historyTextBudget: 2048, deduplicateToolResults: true, relevantMemoryOnly: true,
                              batchRollingSummaries: true, friendMemoryInterval: 8, toolRoundLimit: 1,
                              compactKnowledgeReferences: true, mediaMessageLimit: 0)
}

extension TokenSavingsOptions {
    @MainActor init(_ preferences: AppPreferences) {
        self.init(historyTextBudget: preferences.historyTextBudget,
                  excerptHistoricalDocuments: preferences.excerptHistoricalDocuments,
                  deduplicateToolResults: preferences.deduplicateToolResults,
                  relevantMemoryOnly: preferences.relevantMemoryOnly,
                  autoRollingSummaryEnabled: preferences.autoRollingSummaryEnabled,
                  batchRollingSummaries: preferences.batchRollingSummaries,
                  friendMemoryInterval: preferences.friendMemoryInterval,
                  toolRoundLimit: preferences.toolRoundLimit,
                  compactKnowledgeReferences: preferences.compactKnowledgeReferences,
                  mediaMessageLimit: preferences.mediaMessageLimit)
    }

    @MainActor func apply(to preferences: AppPreferences) {
        preferences.historyTextBudget = historyTextBudget
        preferences.excerptHistoricalDocuments = excerptHistoricalDocuments
        preferences.deduplicateToolResults = deduplicateToolResults
        preferences.relevantMemoryOnly = relevantMemoryOnly
        preferences.autoRollingSummaryEnabled = autoRollingSummaryEnabled
        preferences.batchRollingSummaries = batchRollingSummaries
        preferences.friendMemoryInterval = friendMemoryInterval
        preferences.toolRoundLimit = toolRoundLimit
        preferences.compactKnowledgeReferences = compactKnowledgeReferences
        preferences.mediaMessageLimit = mediaMessageLimit
    }
}
