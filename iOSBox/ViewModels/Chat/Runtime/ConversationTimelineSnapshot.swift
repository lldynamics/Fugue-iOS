import Foundation

enum ChatTimelineEntry: Identifiable {
    case single(ChatMessage)
    case arenaGroup(UUID, [ChatMessage])

    var id: String {
        switch self {
        case .single(let m): return m.id.uuidString
        case .arenaGroup(let gid, _): return "group-\(gid.uuidString)"
        }
    }

    var firstMessageID: UUID? {
        switch self {
        case .single(let message): return message.id
        case .arenaGroup(_, let messages): return messages.first?.id
        }
    }

    static func build(from sorted: [ChatMessage]) -> [ChatTimelineEntry] {
        var result: [ChatTimelineEntry] = []
        var index = 0
        while index < sorted.count {
            let current = sorted[index]
            if let gid = current.comparisonGroupID {
                var group: [ChatMessage] = [current]
                var lookahead = index + 1
                while lookahead < sorted.count, sorted[lookahead].comparisonGroupID == gid {
                    group.append(sorted[lookahead])
                    lookahead += 1
                }
                result.append(.arenaGroup(gid, group))
                index = lookahead
            } else {
                result.append(.single(current))
                index += 1
            }
        }
        return result
    }
}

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
    let allEntries: [ChatTimelineEntry]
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
        allEntries = ChatTimelineEntry.build(from: active)
        promptMilestones = ChatTopicScrubberView.PromptMilestone.questions(in: active)
        latestUserPromptID = active.last { $0.role == .user }?.id
        var indices: [UUID: Int] = [:]
        indices.reserveCapacity(active.count)
        for (index, entry) in allEntries.enumerated() {
            switch entry {
            case .single(let message): indices[message.id] = index
            case .arenaGroup(_, let members):
                for member in members { indices[member.id] = index }
            }
        }
        entryIndexByMessageID = indices
    }

    func hiding(_ ids: Set<UUID>) -> Self {
        Self(active: activeMessages.filter { !ids.contains($0.id) }, siblings: branchSiblingsByID, total: totalMessageCount)
    }

    func searchFocus(for messageID: UUID) -> MessageSearchFocus? {
        guard let index = entryIndexByMessageID[messageID] else { return nil }
        let groupID: UUID?
        switch allEntries[index] {
        case .single: groupID = nil
        case .arenaGroup(let id, _): groupID = id
        }
        return MessageSearchFocus(messageID: messageID, groupID: groupID)
    }

    func windowedEntries(_ page: Page = .latest) -> ArraySlice<ChatTimelineEntry> {
        let size: Int
        if case .readingOpeningPage = page { size = Self.openingPageSize } else { size = Self.pageSize }
        guard allEntries.count > size else { return allEntries[...] }
        let latest = allEntries.count - size
        let start: Int
        switch page {
        case .latest: start = latest
        case .readingOpeningPage(let id), .startingAt(let id):
            start = min(latest, entryIndexByMessageID[id] ?? latest)
        case .endingAt(let id):
            start = entryIndexByMessageID[id].map { max(0, $0 + 1 - size) } ?? latest
        }
        return allEntries[start..<(start + size)]
    }
}
