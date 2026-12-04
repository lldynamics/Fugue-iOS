import Foundation
import FugueCore
import SwiftData

/// Composition root assembling the chat domain coordinators and session store.
/// No forwarding facade methods: callers address `turns`, `groups`, `arena`,
/// `mutations`, `tools`, `jobs`, or `sessions` directly, plus unified `stop` helpers.
@MainActor
final class ChatRuntime {
    let backgroundLease: BackgroundExecutionLease
    let sessions: ConversationSessionStore
    let mutations: ConversationMutator
    let tools: ToolExecutionCoordinator
    let jobs: PostTurnJobCoordinator
    let slotRunner: SlotStreamRunner
    let groups: GroupRelayCoordinator
    let arena: ArenaCoordinator
    let turns: TurnExecutionCoordinator

    convenience init(
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> = { LLMTransportRuntime.shared.streamChat($0) }
    ) {
        self.init(
            search: { try await ChatRuntime.defaultSearch($0) },
            persistNewTurn: { try $0.save() },
            stream: stream
        )
    }

    init(
        search: @escaping @Sendable (String) async throws -> SearchEvidence = { try await ChatRuntime.defaultSearch($0) },
        persistNewTurn: @escaping (ModelContext) throws -> Void = { try $0.save() },
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> = { LLMTransportRuntime.shared.streamChat($0) },
        webpageReader: (@Sendable (URL) async throws -> ReadablePage)? = nil,
        webpageApprovalHandler: (@MainActor (URL, UUID) async -> WebpageApprovalDecision)? = nil,
        sessionStore: ConversationSessionStore? = nil,
        backgroundLease: BackgroundExecutionLease? = nil,
        friendMemoryStore: FriendMemoryStore = .shared,
        rollingSummaryStore: RollingContextSummaryStore = .shared,
        searchIndexer: SearchIndexer = .shared,
        spotlightIndexer: SpotlightIndexService = .shared,
        cloudSync: CloudSyncRuntime = .shared,
        liveActivity: LiveActivityCoordinator = .shared
    ) {
        let resolvedSessions: ConversationSessionStore
        let resolvedLease: BackgroundExecutionLease
        if let sessionStore {
            resolvedSessions = sessionStore
            resolvedLease = sessionStore.backgroundLease
        } else {
            let freshLease = backgroundLease ?? BackgroundExecutionLease()
            resolvedLease = freshLease
            resolvedSessions = ConversationSessionStore(backgroundLease: freshLease)
        }

        let mutations = ConversationMutator(
            sessionStore: resolvedSessions,
            persistNewTurn: persistNewTurn,
            searchIndexer: searchIndexer,
            spotlightIndexer: spotlightIndexer,
            rollingSummaryStore: rollingSummaryStore,
            cloudSync: cloudSync
        )
        let tools = ToolExecutionCoordinator(
            sessionStore: resolvedSessions,
            searchHandler: search,
            webpageReader: webpageReader,
            customWebpageApprovalHandler: webpageApprovalHandler
        )
        let jobs = PostTurnJobCoordinator(
            backgroundLease: resolvedLease,
            stream: stream,
            friendMemoryStore: friendMemoryStore,
            rollingSummaryStore: rollingSummaryStore
        )
        let slotRunner = SlotStreamRunner(
            sessionStore: resolvedSessions,
            mutator: mutations,
            tools: tools,
            jobs: jobs,
            friendMemoryStore: friendMemoryStore,
            rollingSummaryStore: rollingSummaryStore,
            search: search,
            stream: stream,
            liveActivity: liveActivity
        )
        let groups = GroupRelayCoordinator(
            sessionStore: resolvedSessions,
            mutator: mutations,
            slotRunner: slotRunner,
            jobs: jobs,
            friendMemoryStore: friendMemoryStore,
            search: search,
            liveActivity: liveActivity
        )
        let arena = ArenaCoordinator(
            sessionStore: resolvedSessions,
            mutator: mutations,
            slotRunner: slotRunner
        )
        let turns = TurnExecutionCoordinator(
            sessionStore: resolvedSessions,
            mutator: mutations,
            slotRunner: slotRunner,
            groups: groups,
            arena: arena
        )

        self.backgroundLease = resolvedLease
        self.sessions = resolvedSessions
        self.mutations = mutations
        self.tools = tools
        self.jobs = jobs
        self.slotRunner = slotRunner
        self.groups = groups
        self.arena = arena
        self.turns = turns

        mutations.onCancelRollingSummary = { [weak jobs] convID in
            jobs?.cancelRollingSummary(for: convID)
        }
        mutations.onStopConversationIfActive = { [weak self] convID in
            guard let self else { return }
            if self.sessions.isGenerating(in: convID) || self.jobs.hasActiveJobs(for: convID) {
                await self.stopAndWait(for: convID)
            }
        }
        groups.onStopAndWait = { [weak self] convID in
            await self?.stopAndWait(for: convID)
        }
        turns.onStopAndWait = { [weak self] convID in
            await self?.stopAndWait(for: convID)
        }
    }

    nonisolated private static func defaultSearch(_ query: String) async throws -> SearchEvidence {
        try AppCompliance.requireConsent()
        return try await WebSearchClient.search(query: query)
    }

    func stop(for conversationID: UUID) {
        tools.cancelApprovals(in: conversationID)
        sessions.stopGeneration(for: conversationID)
        jobs.cancelJobs(for: conversationID)
    }

    func stopAndWait(for conversationID: UUID) async {
        let generationTask = sessions.activeGenerationTask(for: conversationID)
        let jobTasks = jobs.cancelJobsReturningTasks(for: conversationID)
        tools.cancelApprovals(in: conversationID)
        sessions.stopGeneration(for: conversationID)
        await generationTask?.value
        for task in jobTasks {
            await task.value
        }
    }

    func stopAllAndWait() async {
        tools.cancelAllApprovals()
        let jobTasks = jobs.cancelAllJobsReturningTasks()
        await sessions.stopAllGenerationsAndWait()
        for task in jobTasks {
            await task.value
        }
    }
}
