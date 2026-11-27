import Foundation

@MainActor
enum PromptHistoryWindow {
    static let summaryBatchSize = 6

    static func messages(_ eligible: [ChatMessage], limit: Int, conversation: Conversation? = nil,
                         dividerID: UUID? = nil) -> ArraySlice<ChatMessage> {
        guard limit > 0 else { return eligible[...] }
        let preferences = AppPreferences.shared
        var start = max(0, eligible.count - limit)
        if start > 0, preferences.autoRollingSummaryEnabled, preferences.batchRollingSummaries,
           let conversation, !conversation.isArenaMode, !conversation.isGroupMode {
            let dropped = Array(eligible[..<start])
            let summary = RollingContextSummaryStore.shared.summary(for: conversation.id)
            let covered = summary.flatMap {
                RollingContextSummaryStore.isSummaryValid($0, dropped: dropped, latestContextDividerID: dividerID)
                    ? $0.coveredMessageCount : nil
            } ?? 0
            start -= min(summaryBatchSize, dropped.count - covered)
        }

        let window = eligible[start...]
        var remaining = preferences.historyTextBudget
        guard remaining > 0, let currentQuestion = window.lastIndex(where: { $0.role == .user }) else { return window }
        var first = currentQuestion
        for index in window[..<currentQuestion].indices.reversed() {
            let msg = eligible[index]
            let body = msg.assistanceMetadata.sourceNotice?.body ?? ChatEngine.promptContent(
                msg.content, quotedExcerpt: msg.role == .user ? msg.assistanceMetadata.quotedExcerpt : nil
            )
            let tokens = TokenEstimator.estimateTokens(for: body) + 4
            guard tokens <= remaining else { break }
            remaining -= tokens
            first = index
        }
        return window[first...]
    }
}
