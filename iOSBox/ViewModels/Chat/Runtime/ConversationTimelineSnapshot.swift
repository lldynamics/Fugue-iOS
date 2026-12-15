import Foundation

/// Cached structural snapshot of a conversation's active branch, branch sibling map, and prompt milestones,
/// avoiding repeated `O(M log M)` tree walks inside `ChatDetailView.body`.
@MainActor
struct ConversationTimelineSnapshot {
    static let pageSize = 60
    // Give the initial window room for a first drag without inserting rows after the first paint.
    static let openingPageSize = 24
    private static let openingBatchSize = 18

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
        // Live captions can precede persistence or belong to another branch.
        guard ids.contains(where: { entryIndexByMessageID[$0] != nil }) else { return self }
        return Self(active: activeMessages.filter { !ids.contains($0.id) }, siblings: branchSiblingsByID, total: totalMessageCount)
    }

    func contains(_ message: ChatMessage) -> Bool { entryIndexByMessageID[message.id] != nil }

    func scrollAnchor(for messageID: UUID) -> String? {
        entryIndexByMessageID[messageID] == nil ? nil : messageID.uuidString
    }

    // Cap both the number and the cost of rows measured up front. A single tall
    // Markdown reply makes replacing the stack at the next page boundary expensive.
    static func hasCompactOpening(_ entries: ArraySlice<ChatMessage>) -> Bool {
        guard !entries.isEmpty, entries.count <= openingPageSize else { return false }
        return entries.allSatisfy { message in
            // Avoid tracking individual streamed tokens in the timeline.
            !message.isStreaming && message.attachmentCount == 0 &&
                message.content.utf8.count + message.reasoningContent.utf8.count <= 512 &&
                !message.content.contains(where: \.isNewline)
        }
    }

    /// Prepend a bounded batch without pulling in replies that arrived during the drag.
    func extendingOpeningPage(_ entries: ArraySlice<ChatMessage>) -> ArraySlice<ChatMessage> {
        let limit = min(Self.pageSize, entries.count + Self.openingBatchSize)
        return activeMessages[..<entries.endIndex].suffix(limit)
    }

    func windowedEntries(_ page: Page = .latest, openingLimit: Int = Self.openingPageSize) -> ArraySlice<ChatMessage> {
        let size: Int
        if case .readingOpeningPage = page {
            size = min(Self.pageSize, max(Self.openingPageSize, openingLimit))
        } else {
            size = Self.pageSize
        }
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
