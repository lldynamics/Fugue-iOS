import Foundation
import Observation

/// Isolated per-conversation observable controller so generation and token streaming in one
/// conversation never trigger SwiftUI view invalidations in other conversations or list rows.
@MainActor
@Observable
final class ConversationSession {
    let conversationID: UUID

    var isGenerating: Bool = false
    var activeGroupSpeaker: String? = nil
    var visibleTailLimit: Int = ConversationTimelineSnapshot.defaultTailWindowSize
    private(set) var streamingSlots: [UUID: StreamingSlotState] = [:]

    @ObservationIgnored private(set) var timelineSnapshot: ConversationTimelineSnapshot = .empty

    init(conversationID: UUID) {
        self.conversationID = conversationID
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
