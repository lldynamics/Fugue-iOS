import Foundation
import SwiftData

/// Coordinates group-discussion turn opening and active-speaker tracking against `ConversationSession`.
@MainActor
enum GroupRelayRunner {
    static func updateActiveSpeaker(
        _ speaker: String?,
        in conversationID: UUID,
        activeGroupSpeakers: inout [UUID: String],
        sessionStore: ConversationSessionStore
    ) {
        if let speaker {
            activeGroupSpeakers[conversationID] = speaker
        } else {
            activeGroupSpeakers.removeValue(forKey: conversationID)
        }
        sessionStore.existingSession(for: conversationID)?.activeGroupSpeaker = speaker
    }
}
