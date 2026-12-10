import Foundation
import FugueCore
import Observation
import SwiftData

/// Coordinates post-turn background jobs (auto-title, rolling summary, friend memory extraction),
/// per-conversation cancellation, and shared `BackgroundExecutionLease` lifetime.
@MainActor
@Observable
final class PostTurnJobCoordinator {
    final class SummaryJob {
        var queued: ((_ drainThrough: UUID?) -> Void)?
    }

    private(set) var extractingFriendKeys: Set<String> = []

    @ObservationIgnored let backgroundLease: BackgroundExecutionLease
    @ObservationIgnored let stream: @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>
    @ObservationIgnored let friendMemoryStore: FriendMemoryStore
    @ObservationIgnored let rollingSummaryStore: RollingContextSummaryStore

    @ObservationIgnored private var activeTitleTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeTitleTokens: [UUID: UUID] = [:]
    @ObservationIgnored private var activeSummaryTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeSummaryJobs: [UUID: SummaryJob] = [:]
    @ObservationIgnored private var activeFriendMemoryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeFriendMemoryTokens: [String: UUID] = [:]
    @ObservationIgnored private var personalMemoryTasks: [UUID: (conversationID: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var leaseID: UUID?

    init(
        backgroundLease: BackgroundExecutionLease,
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>,
        friendMemoryStore: FriendMemoryStore = .shared,
        rollingSummaryStore: RollingContextSummaryStore = .shared
    ) {
        self.backgroundLease = backgroundLease
        self.stream = stream
        self.friendMemoryStore = friendMemoryStore
        self.rollingSummaryStore = rollingSummaryStore
    }

    func hasActiveJobs(for conversationID: UUID) -> Bool {
        if activeTitleTasks[conversationID] != nil || activeSummaryTasks[conversationID] != nil ||
            personalMemoryTasks.values.contains(where: { $0.conversationID == conversationID }) {
            return true
        }
        let prefix = "\(conversationID.uuidString):"
        return activeFriendMemoryTasks.keys.contains { $0.hasPrefix(prefix) }
    }

    func activeTitleTask(for conversationID: UUID) -> Task<Void, Never>? {
        activeTitleTasks[conversationID]
    }

    func activeSummaryTask(for conversationID: UUID) -> Task<Void, Never>? {
        activeSummaryTasks[conversationID]
    }

    var hasActiveFriendMemoryTasks: Bool {
        !activeFriendMemoryTasks.isEmpty
    }

    func waitForFriendMemoryTasks() async {
        for task in Array(activeFriendMemoryTasks.values) {
            await task.value
        }
    }

    func cancelRollingSummary(for conversationID: UUID) {
        activeSummaryJobs.removeValue(forKey: conversationID)
        activeSummaryTasks.removeValue(forKey: conversationID)?.cancel()
        refreshBackgroundLease()
    }

    func cancelJobs(for conversationID: UUID) {
        _ = cancelJobsReturningTasks(for: conversationID)
    }

    @discardableResult
    func cancelJobsReturningTasks(for conversationID: UUID) -> [Task<Void, Never>] {
        let prefix = "\(conversationID.uuidString):"
        let friendTasks = activeFriendMemoryTasks.compactMap { key, task in key.hasPrefix(prefix) ? task : nil }
        let personalTasks = personalMemoryTasks.filter { $0.value.conversationID == conversationID }
        for (id, job) in personalTasks {
            personalMemoryTasks.removeValue(forKey: id)
            job.task.cancel()
        }
        let tasks = [activeTitleTasks[conversationID], activeSummaryTasks[conversationID]].compactMap { $0 } + friendTasks + personalTasks.values.map(\.task)
        activeTitleTokens.removeValue(forKey: conversationID)
        activeTitleTasks.removeValue(forKey: conversationID)?.cancel()
        activeSummaryJobs.removeValue(forKey: conversationID)
        activeSummaryTasks.removeValue(forKey: conversationID)?.cancel()
        for key in Array(activeFriendMemoryTasks.keys) where key.hasPrefix(prefix) {
            activeFriendMemoryTokens.removeValue(forKey: key)
            activeFriendMemoryTasks.removeValue(forKey: key)?.cancel()
            let friendKey = String(key.dropFirst(prefix.count))
            refreshExtractingFriendKey(friendKey)
        }
        refreshBackgroundLease()
        return tasks
    }

    func cancelJobsAndWait(for conversationID: UUID) async {
        for task in cancelJobsReturningTasks(for: conversationID) {
            await task.value
        }
    }

    @discardableResult
    func cancelAllJobsReturningTasks() -> [Task<Void, Never>] {
        let tasks = Array(activeTitleTasks.values) + Array(activeSummaryTasks.values) + Array(activeFriendMemoryTasks.values) + personalMemoryTasks.values.map(\.task)
        handleBackgroundExpiration()
        return tasks
    }

    func cancelAllJobsAndWait() async {
        for task in cancelAllJobsReturningTasks() {
            await task.value
        }
    }

    // MARK: - Auto Title

    func scheduleAutoTitleGeneration(
        for conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        expectedUnchangedTitle approval: AutoTitleApproval
    ) {
        let convID = conversation.id
        activeTitleTasks[convID]?.cancel()
        let token = UUID()
        activeTitleTokens[convID] = token
        let streamFn = stream
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeTitleTokens[convID] == token {
                    self.activeTitleTokens.removeValue(forKey: convID)
                    self.activeTitleTasks.removeValue(forKey: convID)
                    self.refreshBackgroundLease()
                }
            }
            _ = await AutoTitleWorker.generateSmartTitle(
                for: conversation,
                providers: providers,
                context: context,
                stream: streamFn,
                expectedUnchangedTitle: approval.previousTitle,
                automaticApproval: approval
            )
        }
        activeTitleTasks[convID] = task
        refreshBackgroundLease()
    }

    @discardableResult
    func generateSmartTitle(
        for conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        expectedUnchangedTitle: String? = nil,
        automaticApproval: AutoTitleApproval? = nil,
        manualApproval: ManualTitleApproval? = nil
    ) async -> String? {
        await AutoTitleWorker.generateSmartTitle(
            for: conversation,
            providers: providers,
            context: context,
            stream: stream,
            expectedUnchangedTitle: expectedUnchangedTitle,
            automaticApproval: automaticApproval,
            manualApproval: manualApproval
        )
    }

    // MARK: - Rolling Summary

    func scheduleRollingSummaryIfNeeded(
        for conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil,
        drainThrough: UUID? = nil
    ) {
        let convID = conversation.id
        if let job = activeSummaryJobs[convID] {
            let plan = automaticAIPlan
            job.queued = { [weak self] endID in
                self?.scheduleRollingSummaryIfNeeded(
                    for: conversation,
                    providers: providers,
                    context: context,
                    automaticAIPlan: plan,
                    drainThrough: endID
                )
            }
            return
        }

        guard let work = RollingSummaryWorker.prepare(
            for: conversation,
            providers: providers,
            context: context,
            automaticAIPlan: automaticAIPlan,
            drainThrough: drainThrough,
            rollingSummaryStore: rollingSummaryStore
        ) else {
            return
        }

        let job = SummaryJob()
        activeSummaryJobs[convID] = job
        let streamFn = stream
        let summaryStore = rollingSummaryStore
        let summaryTask = Task { @MainActor [weak self] in
            var saved = false
            defer {
                if let self, self.activeSummaryJobs[convID] === job {
                    self.activeSummaryJobs.removeValue(forKey: convID)
                    self.activeSummaryTasks.removeValue(forKey: convID)
                    if let queued = job.queued {
                        queued(saved ? work.remainingEnd : nil)
                    } else if saved, let remainingEnd = work.remainingEnd {
                        self.scheduleRollingSummaryIfNeeded(
                            for: conversation,
                            providers: providers,
                            context: context,
                            automaticAIPlan: work.plan,
                            drainThrough: remainingEnd
                        )
                    }
                    self.refreshBackgroundLease()
                }
            }
            saved = await RollingSummaryWorker.execute(work, stream: streamFn, rollingSummaryStore: summaryStore)
        }
        activeSummaryTasks[convID] = summaryTask
        refreshBackgroundLease()
    }

    func schedulePersonalMemory(_ extraction: PersonalMemoryExtraction, in context: ModelContext) {
        let id = UUID()
        let task = Task { @MainActor in
            defer {
                personalMemoryTasks.removeValue(forKey: id)
                refreshBackgroundLease()
            }
            try? await extraction.run(in: context, stream: stream)
        }
        personalMemoryTasks[id] = (extraction.conversationID, task)
        refreshBackgroundLease()
    }

    // MARK: - Friend Memory

    func scheduleFriendMemoryExtractionIfNeeded(
        for conversation: Conversation,
        speakerKeysFilter: Set<String>? = nil,
        providers: [ProviderConfig],
        context: ModelContext?,
        store: FriendMemoryStore? = nil,
        automaticAIPlan: AutomaticAIRecipientPlan? = nil
    ) {
        let store = store ?? friendMemoryStore
        if store === FriendMemoryStore.shared,
           let checkContext = context ?? conversation.modelContext,
           checkContext.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            return
        }
        let interval = AppPreferences.shared.friendMemoryInterval
        guard interval > 0, ChatExecutionUtilities.isAlive(conversation), !conversation.isArenaMode else { return }
        let subjects = FriendMemorySubject.subjects(in: conversation).filter { subject in
            guard let filter = speakerKeysFilter else { return true }
            return filter.contains(subject.friendKey)
        }
        guard !subjects.isEmpty else { return }

        let answerTargets = conversation.isGroupMode
            ? conversation.activeGroupMembers.map(\.target)
            : [conversation.primaryTarget].compactMap { $0 }
        let plan = automaticAIPlan ?? SendTargetPlanner.automaticAIRecipientPlan(
            in: conversation,
            providers: providers,
            answerTargets: answerTargets,
            memoryStore: store
        )
        let useOnDevice = OnDeviceAssistantService.shouldUseForUtilityTasks
        let streamFn = stream
        for subject in subjects {
            let rec = store.record(for: subject)
            guard rec.isEnabled && rec.autoExtractEnabled else { continue }
            let authorizedRecipient: AutomaticAIRecipientPlan.Entry? = {
                guard let recipient = plan.recipient(for: .friendMemory, friendKey: subject.friendKey, in: conversation.id),
                      let target = SendTargetPlanner.resolveFriendTarget(for: subject, in: conversation, providers: providers),
                      let provider = providers.first(where: { $0.id == target.providerID }),
                      recipient.authorizes(target, provider: provider) else {
                    return nil
                }
                return recipient
            }()
            guard useOnDevice || authorizedRecipient != nil else { continue }
            let relevant = FriendMemoryWorker.relevantMessages(subject: subject, in: conversation)
            let hasAssistantTurn = relevant.contains { $0.role == .assistant }
            let hasUserTurn = relevant.contains { $0.role == .user }
            guard hasUserTurn && hasAssistantTurn, let lastMsg = relevant.last else { continue }

            let checkpoint = rec.conversationCheckpoints[conversation.id]
            let newCount: Int
            if let checkpoint,
               let prevIdx = relevant.firstIndex(where: { $0.id == checkpoint.lastProcessedMessageID }) {
                newCount = relevant.count - (prevIdx + 1)
            } else {
                newCount = relevant.count
            }
            guard newCount >= interval else { continue }

            let taskKey = "\(conversation.id.uuidString):\(subject.friendKey)"
            guard activeFriendMemoryTasks[taskKey] == nil else { continue }

            let token = UUID()
            activeFriendMemoryTokens[taskKey] = token
            extractingFriendKeys.insert(subject.friendKey)
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeFriendMemoryTokens[taskKey] == token {
                        self.activeFriendMemoryTokens.removeValue(forKey: taskKey)
                        self.activeFriendMemoryTasks.removeValue(forKey: taskKey)
                        self.refreshExtractingFriendKey(subject.friendKey)
                        self.refreshBackgroundLease()
                    }
                }
                _ = try? await FriendMemoryWorker.performExtraction(
                    for: subject,
                    in: conversation,
                    relevantMessages: relevant,
                    lastMessageID: lastMsg.id,
                    force: false,
                    providers: providers,
                    context: context,
                    store: store,
                    stream: streamFn,
                    automaticRecipient: authorizedRecipient
                )
            }
            activeFriendMemoryTasks[taskKey] = task
            refreshBackgroundLease()
        }
    }

    @discardableResult
    func extractFriendMemoryNow(
        for subject: FriendMemorySubject,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext?,
        store: FriendMemoryStore? = nil,
        manualRecipient: AutomaticAIRecipientPlan.Entry? = nil
    ) async throws -> Bool {
        let store = store ?? friendMemoryStore
        let relevant = FriendMemoryWorker.relevantMessages(subject: subject, in: conversation)
        guard let lastMsg = relevant.last,
              relevant.contains(where: { $0.role == .user }) else {
            return false
        }
        let taskKey = "\(conversation.id.uuidString):\(subject.friendKey)"
        activeFriendMemoryTokens.removeValue(forKey: taskKey)
        activeFriendMemoryTasks.removeValue(forKey: taskKey)?.cancel()
        let manualToken = UUID()
        activeFriendMemoryTokens[taskKey] = manualToken
        extractingFriendKeys.insert(subject.friendKey)
        let task = Task<Bool, Error> { @MainActor in
            try await FriendMemoryWorker.performExtraction(
                for: subject,
                in: conversation,
                relevantMessages: relevant,
                lastMessageID: lastMsg.id,
                force: true,
                providers: providers,
                context: context,
                store: store,
                stream: stream,
                manualRecipient: manualRecipient
            )
        }
        activeFriendMemoryTasks[taskKey] = Task { @MainActor in
            await withTaskCancellationHandler {
                _ = try? await task.value
            } onCancel: {
                task.cancel()
            }
        }
        refreshBackgroundLease()
        defer {
            if activeFriendMemoryTokens[taskKey] == manualToken {
                activeFriendMemoryTokens.removeValue(forKey: taskKey)
                activeFriendMemoryTasks.removeValue(forKey: taskKey)
            }
            refreshExtractingFriendKey(subject.friendKey)
            refreshBackgroundLease()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Private Lease & Tracking

    private func refreshExtractingFriendKey(_ friendKey: String) {
        let suffix = ":\(friendKey)"
        if activeFriendMemoryTokens.keys.contains(where: { $0.hasSuffix(suffix) }) {
            extractingFriendKeys.insert(friendKey)
        } else {
            extractingFriendKeys.remove(friendKey)
        }
    }

    private func refreshBackgroundLease() {
        let hasWork = !activeTitleTasks.isEmpty || !activeSummaryTasks.isEmpty || !activeFriendMemoryTokens.isEmpty || !personalMemoryTasks.isEmpty
        if hasWork && leaseID == nil {
            leaseID = backgroundLease.acquire { [weak self] in
                self?.handleBackgroundExpiration()
            }
        } else if !hasWork, let current = leaseID {
            leaseID = nil
            backgroundLease.release(current)
        }
    }

    private func handleBackgroundExpiration() {
        activeTitleTokens.removeAll()
        for task in activeTitleTasks.values {
            task.cancel()
        }
        activeTitleTasks.removeAll()

        activeSummaryJobs.removeAll()
        for task in activeSummaryTasks.values {
            task.cancel()
        }
        activeSummaryTasks.removeAll()

        for job in personalMemoryTasks.values { job.task.cancel() }
        personalMemoryTasks.removeAll()

        activeFriendMemoryTokens.removeAll()
        for task in activeFriendMemoryTasks.values {
            task.cancel()
        }
        activeFriendMemoryTasks.removeAll()
        extractingFriendKeys.removeAll()

        if let current = leaseID {
            leaseID = nil
            backgroundLease.release(current)
        }
    }
}
