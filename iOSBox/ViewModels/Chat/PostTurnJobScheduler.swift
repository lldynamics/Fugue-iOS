import Foundation
import SwiftData
import UIKit

/// Coordinates active generation/title/summary/friend-memory tasks and iOS background renewal
/// independently of UI views.
@MainActor
final class PostTurnJobScheduler {
    private let sessionStore: ConversationSessionStore

    init(sessionStore: ConversationSessionStore) {
        self.sessionStore = sessionStore
    }

    func updateBackgroundExecution(
        hasActiveWork: Bool,
        backgroundTaskID: inout UIBackgroundTaskIdentifier,
        onExpire: @escaping @MainActor () -> Void
    ) {
        if hasActiveWork && backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "ChatGeneration") {
                Task { @MainActor in
                    onExpire()
                }
            }
        } else if !hasActiveWork && backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    func finishTurnLifecycle(
        conversation: Conversation,
        context: ModelContext,
        appendedReply: ChatMessage? = nil,
        searchIndexer: SearchIndexer = .shared
    ) {
        guard ChatEngine.isAlive(conversation) else { return }
        sessionStore.finishAllSlots(in: conversation.id)
        try? saveConversationChanges(conversation, context: context, appendedReply: appendedReply, searchIndexer: searchIndexer)
    }

    func saveConversationChanges(
        _ conversation: Conversation,
        context: ModelContext,
        appendedReply: ChatMessage? = nil,
        searchIndexer: SearchIndexer = .shared
    ) throws {
        let changedReply = appendedReply.flatMap { reply -> ChatMessage? in
            ChatEngine.isAlive(reply) && conversation.finishLinearAppend(reply: reply) ? reply : nil
        }
        if changedReply == nil { conversation.recomputeSummary() }
        conversation.updatedAt = Date()
        try context.save()
        sessionStore.existingSession(for: conversation.id)?.invalidateTimelineSnapshot()
        if let changedReply {
            searchIndexer.markMessagesChanged([changedReply.id], conversationID: conversation.id, in: context.container)
        } else {
            searchIndexer.markConversationDirty(conversation.id, in: context.container)
        }
        SpotlightIndexService.shared.indexConversation(conversation, changedMessages: changedReply.map { [$0] })
    }
}
