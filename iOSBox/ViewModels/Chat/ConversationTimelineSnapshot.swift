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
    static let defaultTailWindowSize = 60

    struct VersionKey: Equatable {
        var totalMessageCount: Int
        var activeLeafMessageID: UUID?
        var hiddenCallIDs: Set<UUID>
        var messageOrderSignature: Int

        static func compute(for conversation: Conversation, hiddenCallIDs: Set<UUID>) -> VersionKey {
            var hasher = Hasher()
            for msg in conversation.messages {
                hasher.combine(msg.id)
                hasher.combine(msg.sortIndex)
                hasher.combine(msg.parentMessageID)
                hasher.combine(msg.comparisonGroupID)
                hasher.combine(msg.isSelectedInGroup)
                hasher.combine(msg.assistanceMetadata.isExcludedFromContext)
            }
            return VersionKey(
                totalMessageCount: conversation.messages.count,
                activeLeafMessageID: conversation.activeLeafMessageID,
                hiddenCallIDs: hiddenCallIDs,
                messageOrderSignature: hasher.finalize()
            )
        }
    }

    let versionKey: VersionKey
    let activeMessages: [ChatMessage]
    let branchSiblingsByID: [UUID: [ChatMessage]]
    let allEntries: [ChatTimelineEntry]
    let promptMilestones: [ChatTopicScrubberView.PromptMilestone]
    let latestUserPromptID: UUID?

    static let empty = ConversationTimelineSnapshot(
        versionKey: VersionKey(totalMessageCount: -1, activeLeafMessageID: nil, hiddenCallIDs: [], messageOrderSignature: 0),
        activeMessages: [],
        branchSiblingsByID: [:],
        allEntries: [],
        promptMilestones: [],
        latestUserPromptID: nil
    )

    @MainActor
    static func build(for conversation: Conversation, hiddenCallIDs: Set<UUID>, versionKey: VersionKey) -> ConversationTimelineSnapshot {
        let active = ConversationTree.activeMessages(in: conversation)
        let currentActive = hiddenCallIDs.isEmpty ? active : active.filter { !hiddenCallIDs.contains($0.id) }
        let entries = ChatTimelineEntry.build(from: currentActive)
        let siblings = ConversationTree.branchSiblingsMap(in: conversation)
        let milestones = ChatTopicScrubberView.PromptMilestone.questions(in: currentActive)
        let latestPromptID = currentActive.last(where: { $0.role == .user })?.id
        return ConversationTimelineSnapshot(
            versionKey: versionKey,
            activeMessages: currentActive,
            branchSiblingsByID: siblings,
            allEntries: entries,
            promptMilestones: milestones,
            latestUserPromptID: latestPromptID
        )
    }

    func windowedEntries(tailLimit: Int, forceIncludeMessageID: UUID? = nil) -> ArraySlice<ChatTimelineEntry> {
        let effectiveLimit = max(ConversationTimelineSnapshot.defaultTailWindowSize, tailLimit)
        guard allEntries.count > effectiveLimit else { return allEntries[...] }
        var startIndex = allEntries.count - effectiveLimit
        if let targetID = forceIncludeMessageID,
           let targetEntryIdx = allEntries.firstIndex(where: { entry in
               switch entry {
               case .single(let m): return m.id == targetID
               case .arenaGroup(_, let list): return list.contains(where: { $0.id == targetID })
               }
           }) {
            startIndex = min(startIndex, targetEntryIdx)
        }
        return allEntries[startIndex...]
    }

    func hiddenEarlierCount(tailLimit: Int, forceIncludeMessageID: UUID? = nil) -> Int {
        let visible = windowedEntries(tailLimit: tailLimit, forceIncludeMessageID: forceIncludeMessageID)
        return max(0, allEntries.count - visible.count)
    }
}
