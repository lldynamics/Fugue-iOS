import Foundation
import FugueCore
import Observation
import SwiftData

/// Single source of truth for per-conversation runtime sessions, active foreground generation
/// handles, streaming slots, and lightweight active-ID tracking for list/idle listeners.
@MainActor
@Observable
final class ConversationSessionStore {
    static let shared = ConversationSessionStore()

    private struct ActiveGeneration {
        let token: UUID
        let task: Task<Void, Never>
        let context: ModelContext
        let leaseID: UUID
        let onStop: (@MainActor () -> Void)?
    }

    @ObservationIgnored let backgroundLease: BackgroundExecutionLease
    @ObservationIgnored private var sessions: [UUID: ConversationSession] = [:]
    @ObservationIgnored private var activeGenerations: [UUID: ActiveGeneration] = [:]

    private(set) var slotsByMessageID: [UUID: StreamingSlotState] = [:]
    /// Lightweight active set observed by conversation lists and idle sync triggers.
    /// Detail views should observe `session(for: id).isGenerating` instead.
    private(set) var activeConversationIDs: Set<UUID> = []

    init(backgroundLease: BackgroundExecutionLease = BackgroundExecutionLease()) {
        self.backgroundLease = backgroundLease
    }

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

    func isGenerating(in conversationID: UUID) -> Bool {
        activeConversationIDs.contains(conversationID)
    }

    func activeGroupSpeaker(in conversationID: UUID) -> String? {
        sessions[conversationID]?.activeGroupSpeaker
    }

    func activeGenerationToken(for conversationID: UUID) -> UUID? {
        activeGenerations[conversationID]?.token
    }

    func activeGenerationTask(for conversationID: UUID) -> Task<Void, Never>? {
        activeGenerations[conversationID]?.task
    }

    func activeContext(for conversationID: UUID) -> ModelContext? {
        activeGenerations[conversationID]?.context
    }

    @discardableResult
    func startGeneration(
        for conversationID: UUID,
        context: ModelContext,
        onStop: (@MainActor () -> Void)? = nil,
        operation: @escaping @MainActor (_ token: UUID) async -> Void
    ) -> UUID {
        if let previous = activeGenerations.removeValue(forKey: conversationID) {
            previous.onStop?()
            previous.task.cancel()
            finishAllSlots(in: conversationID)
            backgroundLease.release(previous.leaseID)
        }
        let token = UUID()
        activeConversationIDs.insert(conversationID)
        session(for: conversationID).phase = .running(token: token)

        // The system can expire the lease synchronously while it is being acquired.
        let leaseID = UUID()
        let task = Task { @MainActor in
            await operation(token)
        }
        activeGenerations[conversationID] = ActiveGeneration(
            token: token,
            task: task,
            context: context,
            leaseID: leaseID,
            onStop: onStop
        )
        backgroundLease.acquire(id: leaseID) { [weak self] in
            guard let self, let active = self.activeGenerations[conversationID], active.token == token else { return }
            if PersistenceController.canCommitUserData(in: active.context) {
                if let session = self.sessions[conversationID] {
                    for slot in session.streamingSlots.values {
                        slot.flushFrame(forceCheckpoint: true)
                    }
                }
                if active.context.hasChanges { try? active.context.save() }
            }
            self.stopGeneration(for: conversationID)
        }

        return token
    }

    func setActiveGroupSpeaker(_ speaker: String?, for conversationID: UUID) {
        session(for: conversationID).activeGroupSpeaker = speaker
    }

    func setPendingApproval(_ approval: PendingToolApproval?, for conversationID: UUID) {
        if let approval {
            session(for: conversationID).pendingApproval = approval
        } else {
            sessions[conversationID]?.pendingApproval = nil
        }
    }

    func finishGeneration(
        conversationID: UUID,
        token: UUID,
        statuses: [RequestStatus],
        stopped: Bool = Task.isCancelled,
        liveActivity: LiveActivityCoordinator = .shared
    ) {
        guard let active = activeGenerations[conversationID], active.token == token else { return }
        activeGenerations.removeValue(forKey: conversationID)
        activeConversationIDs.remove(conversationID)
        backgroundLease.release(active.leaseID)
        finishAllSlots(in: conversationID)
        if let session = sessions[conversationID] {
            session.phase = .idle
            session.activeGroupSpeaker = nil
        }
        liveActivity.end(conversationID: conversationID, outcome: GenerationOutcome(
            statuses: statuses, stopped: stopped, saveFailed: sessions[conversationID]?.unsavedTurn != nil
        ))
    }

    func stopGeneration(for conversationID: UUID) {
        guard let active = activeGenerations[conversationID] else { return }
        if let session = sessions[conversationID], case .running(let token) = session.phase, token == active.token {
            session.phase = .stopping(token: token)
        }
        active.onStop?()
        active.task.cancel()
    }

    func stopGenerationAndWait(for conversationID: UUID) async {
        let task = activeGenerations[conversationID]?.task
        stopGeneration(for: conversationID)
        await task?.value
    }

    func stopAllGenerationsAndWait() async {
        let ids = Array(activeGenerations.keys)
        let tasks = ids.compactMap { activeGenerations[$0]?.task }
        for id in ids {
            stopGeneration(for: id)
        }
        for task in tasks {
            await task.value
        }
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
