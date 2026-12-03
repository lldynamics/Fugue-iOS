import Foundation
import Observation

/// Explicit lifecycle phase for foreground generation in a single conversation.
enum GenerationPhase: Equatable, Sendable {
    case idle
    case running(token: UUID)
    case stopping(token: UUID)

    var isActive: Bool {
        if case .idle = self { return false }
        return true
    }

    var token: UUID? {
        switch self {
        case .idle:
            return nil
        case .running(let token), .stopping(let token):
            return token
        }
    }
}

/// Strongly-typed approval prompt kind surfaced from `ToolExecutionCoordinator`.
enum ToolApprovalKind: Equatable, Sendable {
    case webpage
    case webSearch(query: String)
    case mcpTool(serverID: UUID, title: String, detail: String?)
}

/// Read-only value snapshot of the head pending tool approval for a conversation.
/// Continuations stay private inside `ToolExecutionCoordinator`.
struct PendingToolApproval: Identifiable, Equatable, Sendable {
    let id: UUID
    let conversationID: UUID
    let url: URL
    let kind: ToolApprovalKind

    var host: String { url.host ?? url.absoluteString }

    var searchQuery: String? {
        if case .webSearch(let query) = kind { return query }
        return nil
    }

    var mcpServerID: UUID? {
        if case .mcpTool(let serverID, _, _) = kind { return serverID }
        return nil
    }

    var mcpToolTitle: String? {
        if case .mcpTool(_, let title, _) = kind { return title }
        return nil
    }

    var mcpToolDetail: String? {
        if case .mcpTool(_, _, let detail) = kind { return detail }
        return nil
    }
}

/// Isolated per-conversation observable controller so generation, speaker changes,
/// tool approval prompts, and token streaming in one conversation never trigger
/// SwiftUI invalidations in unrelated views or other conversations.
@MainActor
@Observable
final class ConversationSession {
    let conversationID: UUID

    var phase: GenerationPhase = .idle
    var activeGroupSpeaker: String? = nil
    var pendingApproval: PendingToolApproval? = nil
    var visibleTailLimit: Int = ConversationTimelineSnapshot.defaultTailWindowSize
    private(set) var streamingSlots: [UUID: StreamingSlotState] = [:]

    @ObservationIgnored private(set) var timelineSnapshot: ConversationTimelineSnapshot = .empty

    init(conversationID: UUID) {
        self.conversationID = conversationID
    }

    var isGenerating: Bool {
        phase.isActive
    }

    var activeGenerationToken: UUID? {
        phase.token
    }

    var activeStreamLength: Int {
        var total = 0
        for slot in streamingSlots.values {
            total += slot.liveContent.utf8.count + slot.liveReasoning.utf8.count
        }
        return total
    }

    func registerSlot(_ slot: StreamingSlotState) {
        streamingSlots[slot.messageID] = slot
    }

    func unregisterSlot(messageID: UUID) -> StreamingSlotState? {
        streamingSlots.removeValue(forKey: messageID)
    }

    func unregisterAllSlots() {
        for slot in streamingSlots.values {
            slot.cancelAndDetach()
        }
        streamingSlots.removeAll()
    }

    func snapshot(for conversation: Conversation, hiddenCallIDs: Set<UUID>) -> ConversationTimelineSnapshot {
        let key = ConversationTimelineSnapshot.VersionKey.compute(for: conversation, hiddenCallIDs: hiddenCallIDs)
        if timelineSnapshot.versionKey == key {
            return timelineSnapshot
        }
        let rebuilt = ConversationTimelineSnapshot.build(for: conversation, hiddenCallIDs: hiddenCallIDs, versionKey: key)
        timelineSnapshot = rebuilt
        return rebuilt
    }

    func invalidateTimelineSnapshot() {
        timelineSnapshot = .empty
    }

    func expandEarlierPage(step: Int = ConversationTimelineSnapshot.defaultTailWindowSize) {
        visibleTailLimit += max(20, step)
    }
}
