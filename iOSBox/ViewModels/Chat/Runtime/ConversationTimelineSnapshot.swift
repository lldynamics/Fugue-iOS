import Foundation

/// Cached structural snapshot of a conversation's active branch, branch sibling map, and prompt milestones,
/// avoiding repeated `O(M log M)` tree walks inside `ChatDetailView.body`.
@MainActor
struct ConversationTimelineSnapshot {
    static let pageSize = 60
    static let openingPageSize = 6

    enum Page: Equatable {
        case latest
        case readingOpeningPage(UUID)
        case startingAt(UUID)
        case endingAt(UUID)
    }

    let totalMessageCount: Int
    let activeMessages: [ChatMessage]
    let branchSiblingsByID: [UUID: [ChatMessage]]
    let promptMilestones: [ChatTopicScrubberView.PromptMilestone]
    let latestUserPromptID: UUID?
    private let entryIndexByMessageID: [UUID: Int]

    init(for conversation: Conversation) {
        let sorted = conversation.sortedMessages
        let leaf = conversation.activeLeafMessageID
        let usesTree = leaf != nil || sorted.contains { $0.parentMessageID != nil }
        self.init(active: ConversationTree.activeMessages(sorted: sorted, usesTree: usesTree, leafID: leaf),
                  siblings: usesTree ? ConversationTree.branchSiblingsMap(sorted: sorted) : [:],
                  total: sorted.count)
    }

    private init(active: [ChatMessage], siblings: [UUID: [ChatMessage]], total: Int) {
        totalMessageCount = total
        activeMessages = active
        branchSiblingsByID = siblings
        promptMilestones = ChatTopicScrubberView.PromptMilestone.questions(in: active)
        latestUserPromptID = active.last { $0.role == .user }?.id
        var indices: [UUID: Int] = [:]
        indices.reserveCapacity(active.count)
        for (index, message) in active.enumerated() { indices[message.id] = index }
        entryIndexByMessageID = indices
    }

    func hiding(_ ids: Set<UUID>) -> Self {
        Self(active: activeMessages.filter { !ids.contains($0.id) }, siblings: branchSiblingsByID, total: totalMessageCount)
    }

    func scrollAnchor(for messageID: UUID) -> String? {
        entryIndexByMessageID[messageID] == nil ? nil : messageID.uuidString
    }

    func windowedEntries(_ page: Page = .latest) -> ArraySlice<ChatMessage> {
        let size: Int
        if case .readingOpeningPage = page { size = Self.openingPageSize } else { size = Self.pageSize }
        guard activeMessages.count > size else { return activeMessages[...] }
        let latest = activeMessages.count - size
        let start: Int
        switch page {
        case .latest: start = latest
        case .readingOpeningPage(let id), .startingAt(let id):
            start = min(latest, entryIndexByMessageID[id] ?? latest)
        case .endingAt(let id):
            start = entryIndexByMessageID[id].map { max(0, $0 + 1 - size) } ?? latest
        }
        return activeMessages[start..<(start + size)]
    }
}
