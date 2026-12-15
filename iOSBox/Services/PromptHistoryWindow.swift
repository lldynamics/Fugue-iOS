import Foundation
import FugueCore

@MainActor
enum PromptHistoryWindow {
    static let summaryBatchSize = 6

    private static func estimatedMessageTokens(_ msg: ChatMessage, api: APIProtocolType) -> Int {
        let body = msg.assistanceMetadata.sourceNotice?.body ?? PromptAssembler.promptContent(
            msg.content, quotedExcerpt: msg.role == .user ? msg.assistanceMetadata.quotedExcerpt : nil
        )
        return TokenEstimator.estimateTokens(for: body, attachments: msg.attachments, api: api, role: msg.role,
                                             estimateStoredDocumentText: true) + 4
    }

    static func messages(_ eligible: [ChatMessage], limit: Int, conversation: Conversation? = nil,
                         dividerID: UUID? = nil, draftCost: Int? = nil, allowRollingBatch: Bool = true) -> ArraySlice<ChatMessage> {
        let preferences = AppPreferences.shared
        var start = limit > 0 ? max(0, eligible.count - limit) : 0
        if allowRollingBatch, start > 0, preferences.autoRollingSummaryEnabled, preferences.batchRollingSummaries,
           let conversation, !conversation.isGroupMode {
            let dropped = Array(eligible[..<start])
            let summary = RollingContextSummaryStore.shared.summary(for: conversation.id)
            let covered = summary.flatMap {
                RollingContextSummaryStore.isSummaryValid($0, dropped: dropped, latestContextDividerID: dividerID)
                    ? $0.coveredMessageCount : nil
            } ?? 0
            let uncovered = max(0, dropped.count - covered)
            start = max(0, start - min(summaryBatchSize, uncovered))
        }

        let window = eligible[start...]
        var remaining = preferences.historyTextBudget
        guard remaining > 0, !window.isEmpty else { return window }
        let anchorIndex = window.lastIndex(where: { $0.role == .user }) ?? window.index(before: window.endIndex)
        let api = conversation?.primaryTarget?.protocolType ?? .openAICompatible
        for index in window[anchorIndex...].indices {
            if index == anchorIndex, let draftCost {
                remaining -= draftCost
            } else {
                remaining -= estimatedMessageTokens(window[index], api: api)
            }
        }
        var first = anchorIndex
        guard remaining > 0 else { return window[first...] }
        for index in window[..<anchorIndex].indices.reversed() {
            let tokens = estimatedMessageTokens(eligible[index], api: api)
            guard tokens <= remaining else { break }
            remaining -= tokens
            first = index
        }
        return window[first...]
    }
}
