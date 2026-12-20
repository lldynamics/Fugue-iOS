import Foundation
import Observation
import SwiftData
import UIKit
import XCTest
@testable import iOSBox
import FugueCore

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set(_ newValue: Bool = true) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class BackgroundLeaseSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var nextRawValue = 100
    private(set) var beginCount = 0
    private(set) var endCount = 0
    private(set) var activeSystemTaskIDs: [Int] = []
    private(set) var expirationHandlers: [@Sendable () -> Void] = []

    func begin(name _: String, expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        lock.lock()
        defer { lock.unlock() }
        beginCount += 1
        nextRawValue += 1
        let raw = nextRawValue
        activeSystemTaskIDs.append(raw)
        expirationHandlers.append(expirationHandler)
        return UIBackgroundTaskIdentifier(rawValue: raw)
    }

    func end(_ taskID: UIBackgroundTaskIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        endCount += 1
        activeSystemTaskIDs.removeAll { $0 == taskID.rawValue }
    }

    var latestExpirationHandler: (@Sendable () -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return expirationHandlers.last
    }
}

private final class StreamGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var releasedIDs: Set<UUID> = []
    private(set) var callCount = 0

    func waitForRelease() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                callCount += 1
                if releasedIDs.remove(id) != nil || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                continuations[id] = continuation
                lock.unlock()
            }
        } onCancel: {
            release(id: id)
        }
    }

    private func release(id: UUID) {
        lock.lock()
        let continuation = continuations.removeValue(forKey: id)
        if continuation == nil {
            releasedIDs.insert(id)
        }
        lock.unlock()
        continuation?.resume()
    }

    func waitUntilStarted(expectedCalls: Int) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let current = lock.withLock { callCount }
            if current >= expectedCalls { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func releaseAll() {
        lock.lock()
        let pending = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for continuation in pending {
            continuation.resume()
        }
    }
}

@MainActor
final class ChatArchitectureTests: XCTestCase {
    private func waitForState(_ ready: @MainActor () -> Bool) async throws {
        struct StateTimeout: Error {}
        let limit = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < limit else { throw StateTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = container.mainContext
    }

    override func tearDown() async throws {
        context = nil
        container = nil
    }

    private func makeLocalProvider() -> ProviderConfig {
        let provider = ProviderConfig(
            name: "Local",
            protocolType: .openAICompatible,
            baseURL: "http://127.0.0.1:11434/v1",
            models: [ModelSpec(id: "llama3")]
        )
        context.insert(provider)
        return provider
    }

    private func makeConversationWithExchange(title: String = "新对话", provider: ProviderConfig) -> Conversation {
        let target = provider.makeTarget(for: provider.models[0])
        let conversation = Conversation(title: title, primaryTarget: target)
        conversation.assistanceSettings.autoGenerateTitle = true
        context.insert(conversation)

        let userMessage = ChatMessage(role: .user, content: "请解释 Swift Concurrency 的隔离域。")
        let assistantMessage = ChatMessage(role: .assistant, content: "Swift Concurrency 通过 actor 和 @MainActor 维护数据竞争安全。")
        userMessage.conversation = conversation
        assistantMessage.conversation = conversation
        assistantMessage.parentMessageID = userMessage.id
        conversation.messages.append(userMessage)
        conversation.messages.append(assistantMessage)
        context.insert(userMessage)
        context.insert(assistantMessage)
        try? context.save()
        return conversation
    }

    // MARK: - 1. ConversationSession Lifecycle & Observation Isolation

    func testConversationSessionLifecycleAndObservationIsolation() async throws {
        let spy = BackgroundLeaseSpy()
        let lease = BackgroundExecutionLease(
            beginSystemTask: { name, handler in spy.begin(name: name, expirationHandler: handler) },
            endSystemTask: { id in spy.end(id) }
        )
        let store = ConversationSessionStore(backgroundLease: lease)

        let convA = UUID()
        let convB = UUID()
        let sessionA = store.session(for: convA)
        let sessionB = store.session(for: convB)

        XCTAssertEqual(sessionA.phase, .idle)
        XCTAssertFalse(sessionA.isGenerating)
        XCTAssertNil(sessionA.activeGenerationToken)

        let gateA = StreamGate()
        let gateB = StreamGate()

        let tokenA = store.startGeneration(for: convA, context: context) { [weak store] token in
            await gateA.waitForRelease()
            store?.finishGeneration(conversationID: convA, token: token, statuses: [.succeeded], stopped: Task.isCancelled)
        }

        XCTAssertEqual(sessionA.phase, .running(token: tokenA))
        XCTAssertTrue(sessionA.isGenerating)
        XCTAssertEqual(sessionA.activeGenerationToken, tokenA)
        XCTAssertEqual(store.activeConversationIDs, [convA])
        XCTAssertEqual(sessionB.phase, .idle)

        // Track only sessionA.isGenerating (which reads sessionA.phase).
        let phaseInvalidated = LockedFlag()
        withObservationTracking {
            _ = sessionA.isGenerating
        } onChange: {
            phaseInvalidated.set(true)
        }

        // Unrelated sessionA properties and sessionB generation must NOT invalidate sessionA.phase tracker.
        store.setActiveGroupSpeaker("Analyst", for: convA)
        store.setPendingApproval(
            PendingToolApproval(
                id: UUID(),
                conversationID: convA,
                url: URL(string: "https://example.com")!,
                kind: .webpage
            ),
            for: convA
        )
        let tokenB = store.startGeneration(for: convB, context: context) { [weak store] token in
            await gateB.waitForRelease()
            store?.finishGeneration(conversationID: convB, token: token, statuses: [.succeeded], stopped: Task.isCancelled)
        }

        XCTAssertEqual(sessionB.phase, .running(token: tokenB))
        XCTAssertFalse(phaseInvalidated.get(), "Mutating orthogonal sessionA properties or sessionB must not invalidate phase tracker")

        // Transition sessionA: .running -> .stopping
        store.stopGeneration(for: convA)
        XCTAssertEqual(sessionA.phase, .stopping(token: tokenA))
        XCTAssertTrue(sessionA.isGenerating)
        XCTAssertTrue(phaseInvalidated.get(), "Transitioning phase from .running to .stopping must notify tracker")

        // Re-arm tracker and finish convA -> .idle
        let finishedInvalidated = LockedFlag()
        withObservationTracking {
            _ = sessionA.isGenerating
        } onChange: {
            finishedInvalidated.set(true)
        }

        gateA.releaseAll()
        await store.stopGenerationAndWait(for: convA)

        XCTAssertEqual(sessionA.phase, .idle)
        XCTAssertFalse(sessionA.isGenerating)
        XCTAssertNil(sessionA.activeGenerationToken)
        XCTAssertTrue(finishedInvalidated.get())
        XCTAssertEqual(store.activeConversationIDs, [convB])

        gateB.releaseAll()
        await store.stopGenerationAndWait(for: convB)
        XCTAssertTrue(store.activeConversationIDs.isEmpty)
        XCTAssertEqual(spy.endCount, 1)
    }

    // MARK: - 2. BackgroundExecutionLease Reference Counting & Expiration

    func testBackgroundExecutionLeaseReferenceCountingAndExpiration() async throws {
        let spy = BackgroundLeaseSpy()
        let lease = BackgroundExecutionLease(
            beginSystemTask: { name, handler in spy.begin(name: name, expirationHandler: handler) },
            endSystemTask: { id in spy.end(id) }
        )

        var expireCalls: [String] = []
        let lease1 = lease.acquire { expireCalls.append("one") }
        XCTAssertEqual(spy.beginCount, 1)
        XCTAssertEqual(lease.activeLeaseCount, 1)
        XCTAssertTrue(lease.isHoldingBackgroundTask)

        let lease2 = lease.acquire { expireCalls.append("two") }
        XCTAssertEqual(spy.beginCount, 1, "Second concurrent lease must reuse the existing system background task")
        XCTAssertEqual(lease.activeLeaseCount, 2)

        lease.release(lease1)
        XCTAssertEqual(spy.endCount, 0)
        XCTAssertEqual(lease.activeLeaseCount, 1)
        XCTAssertTrue(lease.isHoldingBackgroundTask)

        lease.release(lease2)
        XCTAssertEqual(spy.endCount, 1)
        XCTAssertEqual(lease.activeLeaseCount, 0)
        XCTAssertFalse(lease.isHoldingBackgroundTask)

        // Expiration invokes every active lease callback and ends the system task.
        _ = lease.acquire { expireCalls.append("alpha") }
        _ = lease.acquire { expireCalls.append("beta") }
        XCTAssertEqual(spy.beginCount, 2)
        XCTAssertEqual(lease.activeLeaseCount, 2)

        spy.latestExpirationHandler?()
        try await waitForState { expireCalls.count == 2 }

        XCTAssertEqual(Set(expireCalls), ["alpha", "beta"])
        XCTAssertEqual(lease.activeLeaseCount, 0)
        XCTAssertFalse(lease.isHoldingBackgroundTask)
        XCTAssertEqual(spy.endCount, 2)
    }

    func testImmediateAndStaleBackgroundExpirationEndOnlyTheirOwnTasks() throws {
        let spy = BackgroundLeaseSpy()
        let lease = BackgroundExecutionLease(
            beginSystemTask: { name, handler in
                let id = spy.begin(name: name, expirationHandler: handler)
                if spy.beginCount == 1 { handler() }
                return id
            },
            endSystemTask: { spy.end($0) }
        )

        var expired: [Int] = []
        _ = lease.acquire { expired.append(1) }
        XCTAssertEqual(expired, [1])
        XCTAssertTrue(spy.activeSystemTaskIDs.isEmpty)

        let stale = try XCTUnwrap(spy.latestExpirationHandler)
        _ = lease.acquire {
            expired.append(2)
            _ = lease.acquire { expired.append(3) }
        }
        stale()
        XCTAssertEqual(expired, [1])
        spy.latestExpirationHandler?()
        XCTAssertEqual(expired, [1, 2])
        XCTAssertEqual(spy.activeSystemTaskIDs.count, 1)
        spy.latestExpirationHandler?()
        XCTAssertEqual(expired, [1, 2, 3])
        XCTAssertEqual(spy.endCount, 3)
        XCTAssertTrue(spy.activeSystemTaskIDs.isEmpty)
    }

    // MARK: - 3. ToolExecutionCoordinator FIFO, Cancellation & rememberHost

    func testToolExecutionCoordinatorFIFOAndCancellationAcrossConversations() async throws {
        let spy = BackgroundLeaseSpy()
        let lease = BackgroundExecutionLease(
            beginSystemTask: { name, handler in spy.begin(name: name, expirationHandler: handler) },
            endSystemTask: { id in spy.end(id) }
        )
        let store = ConversationSessionStore(backgroundLease: lease)
        let tools = ToolExecutionCoordinator(
            sessionStore: store,
            searchHandler: { query in SearchEvidence(query: query, searchedAt: Date(), sources: []) }
        )

        let convA = UUID()
        let convB = UUID()
        let urlA1 = URL(string: "https://example.com/a1")!
        let urlA2 = URL(string: "https://example.com/a2")!
        let urlB1 = URL(string: "https://example.com/b1")!

        let taskA1 = Task { @MainActor in
            await tools.requestWebpageApproval(for: urlA1, conversationID: convA)
        }
        try await waitForState { tools.pendingApprovals(in: convA).count == 1 }
        let taskA2 = Task { @MainActor in
            await tools.requestWebpageApproval(for: urlA2, conversationID: convA)
        }
        let taskB1 = Task { @MainActor in
            await tools.requestWebpageApproval(for: urlB1, conversationID: convB)
        }
        try await waitForState { tools.pendingApprovals(in: convA).count == 2 && tools.pendingApproval(in: convB) != nil }

        XCTAssertEqual(tools.pendingApprovals(in: convA).map(\.url), [urlA1, urlA2])
        XCTAssertEqual(store.session(for: convA).pendingApproval?.url, urlA1)
        XCTAssertEqual(store.session(for: convB).pendingApproval?.url, urlB1)

        // Resolve head of convA -> promotes urlA2 onto sessionA.pendingApproval without affecting convB.
        let headA = try XCTUnwrap(tools.pendingApproval(in: convA))
        tools.resolveApproval(id: headA.id, decision: .allow, rememberHost: false)
        let resA1 = await taskA1.value
        XCTAssertEqual(resA1, .allow)
        XCTAssertEqual(store.session(for: convA).pendingApproval?.url, urlA2)
        XCTAssertEqual(store.session(for: convB).pendingApproval?.url, urlB1)

        // Cancel remaining approvals in convA -> returns .deny, clears sessionA, preserves convB.
        tools.cancelApprovals(in: convA)
        let resA2 = await taskA2.value
        XCTAssertEqual(resA2, .deny)
        XCTAssertNil(store.session(for: convA).pendingApproval)
        XCTAssertTrue(tools.pendingApprovals(in: convA).isEmpty)
        XCTAssertEqual(store.session(for: convB).pendingApproval?.url, urlB1)

        let headB = try XCTUnwrap(tools.pendingApproval(in: convB))
        tools.resolveApproval(id: headB.id, decision: .deny, rememberHost: false)
        let resB1 = await taskB1.value
        XCTAssertEqual(resB1, .deny)
        XCTAssertNil(store.session(for: convB).pendingApproval)
    }

    func testToolExecutionCoordinatorRememberHostRules() async throws {
        let store = ConversationSessionStore(
            backgroundLease: BackgroundExecutionLease(
                beginSystemTask: { _, _ in .invalid },
                endSystemTask: { _ in }
            )
        )
        let tools = ToolExecutionCoordinator(
            sessionStore: store,
            searchHandler: { query in SearchEvidence(query: query, searchedAt: Date(), sources: []) }
        )

        let convA = UUID()
        let convB = UUID()

        // 1. Webpage rule: remembered per conversation using exact URLReader.requestIdentity
        let pageURL = URL(string: "https://docs.example.com/guide?tab=swift#top")!
        let otherPageURL = URL(string: "https://docs.example.com/other")!

        let webTask = Task { @MainActor in
            await tools.requestWebpageApproval(for: pageURL, conversationID: convA)
        }
        try await waitForState { tools.pendingApproval(in: convA) != nil }
        let webPrompt = try XCTUnwrap(tools.pendingApproval(in: convA))
        tools.resolveApproval(id: webPrompt.id, decision: .allow, rememberHost: true)
        let webRes = await webTask.value
        XCTAssertEqual(webRes, .allow)
        XCTAssertTrue(tools.hasRememberedWebpageApproval(for: pageURL, in: convA))
        XCTAssertFalse(tools.hasRememberedWebpageApproval(for: otherPageURL, in: convA))
        XCTAssertFalse(tools.hasRememberedWebpageApproval(for: pageURL, in: convB))

        let repeatedWeb = await tools.requestWebpageApproval(for: pageURL, conversationID: convA)
        XCTAssertEqual(repeatedWeb, .allow)

        // 2. MCP grants bind the tool name and server endpoint to this conversation.
        let server1 = UUID()
        let server2 = UUID()
        let endpoint1 = URL(string: "https://mcp.example.com/v1/sse")!
        let endpoint2 = URL(string: "https://mcp.example.com/v2/sse")!
        let mcpReq1 = MCPToolApprovalRequest(
            serverID: server1,
            serverName: "Docs",
            endpointURL: endpoint1,
            toolName: "search",
            argumentsJSON: "{}",
            requiresApproval: true
        )

        let mcpTask1 = Task { @MainActor in
            await tools.requestMCPToolApproval(for: mcpReq1, conversationID: convA)
        }
        try await waitForState { tools.pendingApproval(in: convA) != nil }
        let mcpPrompt1 = try XCTUnwrap(tools.pendingApproval(in: convA))
        tools.resolveApproval(id: mcpPrompt1.id, decision: .allow, rememberHost: true)
        let mcpRes1 = await mcpTask1.value
        XCTAssertEqual(mcpRes1, .allow)

        // Same serverID + endpointURL in convA is auto-approved.
        let mcpAuto = await tools.requestMCPToolApproval(for: mcpReq1, conversationID: convA)
        XCTAssertEqual(mcpAuto, .allow)

        let otherTool = MCPToolApprovalRequest(serverID: server1, serverName: "Docs", endpointURL: endpoint1,
                                              toolName: "write", argumentsJSON: "{}", requiresApproval: true)
        let otherToolTask = Task { @MainActor in await tools.requestMCPToolApproval(for: otherTool, conversationID: convA) }
        try await waitForState { tools.pendingApproval(in: convA) != nil }
        XCTAssertNotNil(tools.pendingApproval(in: convA))
        NotificationCenter.default.post(name: .iosBoxMCPAuthorizationChanged, object: nil)
        let denied = await otherToolTask.value
        XCTAssertEqual(denied, .deny)
        let afterChange = Task { @MainActor in await tools.requestMCPToolApproval(for: mcpReq1, conversationID: convA) }
        try await waitForState { tools.pendingApproval(in: convA) != nil }
        XCTAssertNotNil(tools.pendingApproval(in: convA))
        tools.cancelApprovals(in: convA)
        _ = await afterChange.value

        // Changed endpointURL for same serverID must still prompt.
        let changedEndpointReq = MCPToolApprovalRequest(
            serverID: server1,
            serverName: "Docs",
            endpointURL: endpoint2,
            toolName: "search",
            argumentsJSON: "{}",
            requiresApproval: true
        )
        let mcpTaskChangedEndpoint = Task { @MainActor in
            await tools.requestMCPToolApproval(for: changedEndpointReq, conversationID: convA)
        }
        try await waitForState { tools.pendingApproval(in: convA) != nil }
        XCTAssertNotNil(tools.pendingApproval(in: convA), "Changed MCP endpointURL must invalidate remembered server approval")
        tools.cancelApprovals(in: convA)
        let changedEndpointRes = await mcpTaskChangedEndpoint.value
        XCTAssertEqual(changedEndpointRes, .deny)

        // Different serverID must prompt.
        let otherServerReq = MCPToolApprovalRequest(
            serverID: server2,
            serverName: "Repo",
            endpointURL: endpoint1,
            toolName: "read",
            argumentsJSON: "{}",
            requiresApproval: true
        )
        let mcpTaskOtherServer = Task { @MainActor in
            await tools.requestMCPToolApproval(for: otherServerReq, conversationID: convA)
        }
        try await waitForState { tools.pendingApproval(in: convA) != nil }
        XCTAssertNotNil(tools.pendingApproval(in: convA))
        tools.cancelApprovals(in: convA)
        _ = await mcpTaskOtherServer.value

        // 3. Web search rule: NEVER remembered even when rememberHost is true
        let searchTask1 = Task { @MainActor in
            await tools.requestWebpageApproval(for: otherPageURL, conversationID: convB, searchQuery: "swift 6")
        }
        try await waitForState { tools.pendingApproval(in: convB) != nil }
        let searchPrompt1 = try XCTUnwrap(tools.pendingApproval(in: convB))
        tools.resolveApproval(id: searchPrompt1.id, decision: .allow, rememberHost: true)
        let searchRes1 = await searchTask1.value
        XCTAssertEqual(searchRes1, .allow)
        XCTAssertFalse(tools.hasAnyRememberedWebpageApproval(in: convB))

        let searchTask2 = Task { @MainActor in
            await tools.requestWebpageApproval(for: otherPageURL, conversationID: convB, searchQuery: "swift 6")
        }
        try await waitForState { tools.pendingApproval(in: convB) != nil }
        XCTAssertNotNil(tools.pendingApproval(in: convB), ".webSearch approvals must never be remembered across calls")
        tools.cancelApprovals(in: convB)
        let searchRes2 = await searchTask2.value
        XCTAssertEqual(searchRes2, .deny)
    }

    // MARK: - 4. PostTurnJobCoordinator Replacement Token & Cancellation Isolation

    func testPostTurnJobCoordinatorReplacementTokenAndPerConversationCancel() async throws {
        let spy = BackgroundLeaseSpy()
        let lease = BackgroundExecutionLease(
            beginSystemTask: { name, handler in spy.begin(name: name, expirationHandler: handler) },
            endSystemTask: { id in spy.end(id) }
        )
        let gate = StreamGate()
        let jobs = PostTurnJobCoordinator(
            backgroundLease: lease,
            stream: { _ in
                AsyncThrowingStream { continuation in
                    let worker = Task {
                        await gate.waitForRelease()
                        if !Task.isCancelled {
                            continuation.yield(.contentDelta("架构重构"))
                            continuation.yield(.done)
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in
                        worker.cancel()
                    }
                }
            }
        )

        let provider = makeLocalProvider()
        let convA = makeConversationWithExchange(title: "旧标题A", provider: provider)
        let convB = makeConversationWithExchange(title: "旧标题B", provider: provider)

        let target = provider.makeTarget(for: provider.models[0])
        let approvalA = AutoTitleApproval(
            previousTitle: convA.title,
            target: target,
            validate: provider.transmissionCheck(for: target.modelID),
            usesOnDevice: false,
            allowCloudFallback: true
        )
        let approvalB = AutoTitleApproval(
            previousTitle: convB.title,
            target: target,
            validate: provider.transmissionCheck(for: target.modelID),
            usesOnDevice: false,
            allowCloudFallback: true
        )

        // Rapid replacement on convA: job1 is cancelled and must not clear job2's slot or token.
        jobs.scheduleAutoTitleGeneration(for: convA, providers: [provider], context: context, expectedUnchangedTitle: approvalA)
        let task1 = try XCTUnwrap(jobs.activeTitleTask(for: convA.id))
        await gate.waitUntilStarted(expectedCalls: 1)

        jobs.scheduleAutoTitleGeneration(for: convA, providers: [provider], context: context, expectedUnchangedTitle: approvalA)
        let task2 = try XCTUnwrap(jobs.activeTitleTask(for: convA.id))
        XCTAssertTrue(task1.isCancelled)
        await task1.value

        await gate.waitUntilStarted(expectedCalls: 2)
        XCTAssertTrue(jobs.hasActiveJobs(for: convA.id), "Replaced auto-title task1 finishing must not clear task2")
        XCTAssertTrue(lease.isHoldingBackgroundTask)

        // Start independent job on convB.
        jobs.scheduleAutoTitleGeneration(for: convB, providers: [provider], context: context, expectedUnchangedTitle: approvalB)
        await gate.waitUntilStarted(expectedCalls: 3)
        XCTAssertTrue(jobs.hasActiveJobs(for: convB.id))

        // Cancel convA only -> convA clears, convB continues holding lease.
        await jobs.cancelJobsAndWait(for: convA.id)
        _ = await task2.value
        XCTAssertFalse(jobs.hasActiveJobs(for: convA.id))
        XCTAssertTrue(jobs.hasActiveJobs(for: convB.id))
        XCTAssertTrue(lease.isHoldingBackgroundTask)

        // Release convB -> lease is released completely.
        gate.releaseAll()
        await jobs.cancelAllJobsAndWait()
        XCTAssertFalse(jobs.hasActiveJobs(for: convB.id))
        XCTAssertFalse(lease.isHoldingBackgroundTask)
        XCTAssertEqual(spy.endCount, 1)
    }

    // MARK: - 5. ChatRuntime Multi-Instance Isolation

    func testChatRuntimeInstancesAreCompletelyIsolated() async throws {
        let runtime1 = ChatRuntime()
        let runtime2 = ChatRuntime()

        XCTAssertFalse(runtime1.sessions === runtime2.sessions)
        XCTAssertFalse(runtime1.sessions === ConversationSessionStore.shared)
        XCTAssertFalse(runtime1.backgroundLease === runtime2.backgroundLease)

        let convID = UUID()
        let gate = StreamGate()
        _ = runtime1.sessions.startGeneration(for: convID, context: context) { token in
            await gate.waitForRelease()
            runtime1.sessions.finishGeneration(conversationID: convID, token: token, statuses: [.succeeded], stopped: Task.isCancelled)
        }
        let approvalTask = Task { @MainActor in
            await runtime1.tools.requestWebpageApproval(
                for: URL(string: "https://isolated.example.com")!,
                conversationID: convID
            )
        }
        try await waitForState { runtime1.tools.pendingApproval(in: convID) != nil }

        XCTAssertTrue(runtime1.sessions.isGenerating(in: convID))
        XCTAssertNotNil(runtime1.tools.pendingApproval(in: convID))

        XCTAssertFalse(runtime2.sessions.isGenerating(in: convID))
        XCTAssertTrue(runtime2.sessions.activeConversationIDs.isEmpty)
        XCTAssertTrue(runtime2.tools.pendingApprovals(in: convID).isEmpty)
        XCTAssertFalse(runtime2.jobs.hasActiveJobs(for: convID))
        XCTAssertFalse(ConversationSessionStore.shared.activeConversationIDs.contains(convID))

        gate.releaseAll()
        await runtime1.stopAllAndWait()
        let approvalOutcome = await approvalTask.value
        XCTAssertEqual(approvalOutcome, .deny)
        XCTAssertTrue(runtime1.sessions.activeConversationIDs.isEmpty)
    }

    func testForkConversationRecomputesSummaryImmediately() throws {
        let source = Conversation(title: "Source Chat")
        let u = ChatMessage(role: .user, content: "Hello world", sortIndex: 0)
        let a = ChatMessage(role: .assistant, content: "Fork reply preview", sortIndex: 1)
        u.conversation = source
        a.conversation = source
        source.messages.append(contentsOf: [u, a])
        context.insert(source)
        context.insert(u)
        context.insert(a)
        try context.save()

        let mutator = ConversationMutator(sessionStore: ConversationSessionStore())
        let forked = try mutator.forkConversation(upTo: a, in: source, context: context)
        XCTAssertEqual(forked.messageCount, 2)
        XCTAssertEqual(forked.lastMessagePreview, "Fork reply preview")
    }
}
