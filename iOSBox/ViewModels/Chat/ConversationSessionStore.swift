import Foundation
import Observation

/// Registry of active per-conversation sessions and live streaming slots.
@MainActor
@Observable
final class ConversationSessionStore {
    static let shared = ConversationSessionStore()

    @ObservationIgnored private var sessions: [UUID: ConversationSession] = [:]
    private(set) var slotsByMessageID: [UUID: StreamingSlotState] = [:]

    func session(for conversationID: UUID) -> ConversationSession {
        if let existing = sessions[conversationID] {
            return existing
        }
        let created = ConversationSession(conversationID: conversationID)
        sessions[conversationID] = created
        return created
    }

    func existingSession(for conversationID: UUID) -> ConversationSession? {
        sessions[conversationID]
    }

    func slotState(for messageID: UUID) -> StreamingSlotState? {
        slotsByMessageID[messageID]
    }

    func registerSlot(_ slot: StreamingSlotState) {
        let sess = session(for: slot.conversationID)
        sess.registerSlot(slot)
        slotsByMessageID[slot.messageID] = slot
    }

    func finishSlot(messageID: UUID, conversationID: UUID) {
        if let slot = slotsByMessageID.removeValue(forKey: messageID) {
            slot.cancelAndDetach()
        }
        _ = sessions[conversationID]?.unregisterSlot(messageID: messageID)
    }

    func finishAllSlots(in conversationID: UUID) {
        guard let sess = sessions[conversationID] else { return }
        for id in sess.streamingSlots.keys {
            slotsByMessageID.removeValue(forKey: id)
        }
        sess.unregisterAllSlots()
    }

    func removeSession(for conversationID: UUID) {
        finishAllSlots(in: conversationID)
        sessions.removeValue(forKey: conversationID)
    }
}
