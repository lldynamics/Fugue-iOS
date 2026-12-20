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
    case mcpTool(serverID: UUID, title: String, detail: String)
}

/// Read-only value snapshot of the head pending tool approval for a conversation.
/// Continuations stay private inside `ToolExecutionCoordinator`.
struct PendingToolApproval: Identifiable, Equatable, Sendable {
    let id: UUID
    let conversationID: UUID
    let url: URL
    let kind: ToolApprovalKind
    var toolCallID: String? = nil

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

    /// Retained only while the failed turn is still open in this app process.
    struct UnsavedTurn {
        let answerText: String
        let retry: @MainActor () -> Bool
        var retryFailed = false
    }
    var unsavedTurn: UnsavedTurn?

    @discardableResult
    func retrySavingTurn() -> Bool {
        guard !isGenerating, var pending = unsavedTurn else { return false }
        if pending.retry() {
            unsavedTurn = nil
            return true
        }
        pending.retryFailed = true
        unsavedTurn = pending
        return false
    }

    private(set) var streamingSlots: [UUID: StreamingSlotState] = [:]

    @ObservationIgnored private var timelineCache: TimelineCache?

    private final class TimelineCache {
        weak var conversation: Conversation?
        let validity: ObservedCacheValidity
        let snapshot: ConversationTimelineSnapshot
        var filtered: (ids: Set<UUID>, snapshot: ConversationTimelineSnapshot)?

        @MainActor init(_ conversation: Conversation) {
            self.conversation = conversation
            let validity = ObservedCacheValidity()
            self.validity = validity
            snapshot = validity.tracking {
                ConversationTimelineSnapshot(for: conversation)
            }
        }
    }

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
        let cache: TimelineCache
        if let current = timelineCache, current.conversation === conversation, current.validity.isValid {
            cache = current
        } else {
            cache = TimelineCache(conversation)
            timelineCache = cache
            _ = cache.validity.isValid // Also subscribe the first SwiftUI render.
        }
        guard !hiddenCallIDs.isEmpty else { return cache.snapshot }
        if let filtered = cache.filtered, filtered.ids == hiddenCallIDs { return filtered.snapshot }
        let filtered = cache.snapshot.hiding(hiddenCallIDs)
        cache.filtered = (hiddenCallIDs, filtered)
        return filtered
    }

    func invalidateTimelineSnapshot() {
        timelineCache?.validity.invalidate()
        timelineCache = nil
    }
}
