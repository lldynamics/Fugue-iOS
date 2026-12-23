import Foundation
import FugueCore
import FugueLLM
import SwiftData
import XCTest
@testable import iOSBox

private final class ToolTimelineMockURLProtocol: URLProtocol {
    private static let handlerBox = LockedBox<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(nil)

    static func setHandler(_ block: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        handlerBox.withLock { $0 = block }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.handlerBox.withLock { $0 }
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try current(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

@MainActor
final class ToolTimelineAndInspectorTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    // The runtime checks the destination even with an injected search handler. The settings UI
    // can leave a valid preference for SearXNG with no server, which has no approval destination.
    private func useMockSearchDestination() {
        let key = WebSearchClient.activeEngineDefaultsKey
        let previous = UserDefaults.standard.string(forKey: key)
        addTeardownBlock { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(WebSearchEngine.tavily.rawValue, forKey: key)
        XCTAssertEqual(WebSearchClient.destination()?.engine, .tavily)
    }

    private func makeLocalProvider(
        name: String = "Local",
        models: [ModelSpec] = [ModelSpec(id: "local-chat", displayName: "Local Chat", supportsVision: false)]
    ) -> ProviderConfig {
        ProviderConfig(
            name: name,
            protocolType: .openAICompatible,
            baseURL: "http://127.0.0.1:11434/v1",
            isEnabled: true,
            models: models
        )
    }

    private func waitUntilIdle(_ engine: ChatRuntime, conversationID: UUID, timeoutMs: Int = 5_000) async {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while engine.sessions.isGenerating(in: conversationID) && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    // MARK: - 1. Persistence, Backward Compatibility, Revisions & Backup Sanitization

    func testToolCallRecordLegacyDecodingRevisionPreservationAndBackupSanitization() throws {
        // Legacy 5-field payload decodes cleanly with sensible defaults.
        let legacyJSON = Data("""
        {
          "id": "call-legacy-1",
          "name": "web_search",
          "argumentsSummary": "swift 6 concurrency",
          "resultSummary": "3 个来源",
          "succeeded": true
        }
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(ToolCallRecord.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.id, "call-legacy-1")
        XCTAssertEqual(decodedLegacy.effectiveStatus, .succeeded)
        XCTAssertEqual(decodedLegacy.effectiveRound, 1)
        XCTAssertEqual(decodedLegacy.effectiveKind, .webSearch)
        XCTAssertNil(decodedLegacy.argumentsPreview)

        // Extended payload round-trips cleanly.
        let reqID = UUID()
        let extended = ToolCallRecord(
            id: "call-ext-1",
            name: "Notes · fetch",
            argumentsSummary: "{\"id\":42}",
            resultSummary: "ok",
            succeeded: true,
            rawToolName: "mcp__abcd1234__fetch_0000",
            kind: .mcp,
            serverName: "Notes",
            round: 2,
            status: .succeeded,
            durationMs: 340,
            argumentsPreview: "{\n  \"id\" : 42\n}",
            argumentsTruncated: false,
            outputPreview: "{\"title\":\"Hello\"}",
            outputTruncated: false,
            errorDetail: nil,
            httpStatus: 200,
            requestRecordID: reqID,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let roundTripped = try JSONDecoder().decode(ToolCallRecord.self, from: JSONEncoder().encode(extended))
        XCTAssertEqual(roundTripped, extended)

        // MessageRevision snapshot + applyRevision restores toolCalls per revision.
        let container = try makeContainer()
        let context = container.mainContext
        let chat = Conversation()
        context.insert(chat)
        let provider = makeLocalProvider(models: [ModelSpec(id: "m1", displayName: "M1")])
        let message = ChatMessage(role: .assistant, content: "Answer v1", target: provider.makeTarget(for: provider.models[0]))
        message.conversation = chat
        var meta = AssistanceMetadata()
        meta.toolCalls = [extended]
        message.assistanceMetadata = meta
        context.insert(message)

        let rev1 = ConversationMutator.snapshotRevision(of: message)
        XCTAssertEqual(rev1.toolCalls, [extended])

        // Legacy revision with nil toolCalls still matches same content during dedup.
        let legacyRev1 = MessageRevision(
            content: "Answer v1",
            reasoningContent: "",
            providerName: "Local",
            modelID: "m1",
            modelDisplayName: "M1",
            accentHex: message.accentHex,
            toolCalls: nil,
            createdAt: rev1.createdAt
        )
        XCTAssertTrue(rev1.representsSameReply(as: legacyRev1))

        // Switching to a revision with no tool calls clears meta.toolCalls; switching back restores it.
        var appliedMeta = message.assistanceMetadata
        message.applyRevision(legacyRev1, metadata: &appliedMeta)
        XCTAssertTrue(appliedMeta.toolCalls.isEmpty)
        message.applyRevision(rev1, metadata: &appliedMeta)
        XCTAssertEqual(appliedMeta.toolCalls, [extended])

        // Backup restoration coerces active statuses to .cancelled, redacts secrets, and caps payload size.
        var dirtyMeta = AssistanceMetadata()
        let oversizedArgs = #"{"api_key":"sk-supersecret1234567890","note":""# + String(repeating: "你", count: 2_000) + #""}"#
        dirtyMeta.toolCalls = [
            ToolCallRecord(
                id: "active-in-backup",
                name: "web_search",
                argumentsSummary: "Bearer abcdefgh12345678",
                resultSummary: "",
                succeeded: false,
                round: 0,
                status: .running,
                durationMs: -50,
                argumentsPreview: oversizedArgs,
                outputPreview: String(repeating: "🎉", count: 3_000)
            )
        ]
        dirtyMeta.revisions = [
            MessageRevision(
                content: "Old",
                reasoningContent: "",
                providerName: "Local",
                modelID: "m1",
                modelDisplayName: "M1",
                accentHex: "#3F6EF6",
                toolCalls: dirtyMeta.toolCalls,
                createdAt: Date()
            )
        ]
        let cleaned = BackupEntityMergers.sanitizedRestoredMetadata(dirtyMeta)
        let cleanedCall = try XCTUnwrap(cleaned.toolCalls.first)
        XCTAssertEqual(cleanedCall.effectiveStatus, .cancelled)
        XCTAssertFalse(cleanedCall.succeeded)
        XCTAssertEqual(cleanedCall.round, 1)
        XCTAssertEqual(cleanedCall.durationMs, 0)
        XCTAssertEqual(cleanedCall.argumentsTruncated, true)
        XCTAssertEqual(cleanedCall.outputTruncated, true)
        XCTAssertLessThanOrEqual(cleanedCall.argumentsPreview?.utf8.count ?? 0, ToolCallPayloadSanitizer.maxPersistedArgumentsBytes)
        XCTAssertLessThanOrEqual(cleanedCall.outputPreview?.utf8.count ?? 0, ToolCallPayloadSanitizer.maxPersistedOutputBytes)
        XCTAssertFalse(cleanedCall.argumentsPreview?.contains("sk-supersecret") ?? false)
        XCTAssertFalse(cleanedCall.argumentsSummary.contains("abcdefgh12345678"))
        XCTAssertEqual(cleaned.revisions.first?.toolCalls?.first?.effectiveStatus, .cancelled)
    }

    // MARK: - 2. Secret Redaction & UTF-8 Boundary Truncation

    func testPayloadSanitizerRedactsNestedJSONKeysPlainTextAndPreservesUTF8Boundaries() {
        let rawJSON = """
        {
          "query": "weather in Tokyo",
          "api_key": "raw-secret-value",
          "nested": {
            "accessToken": "tok-12345678",
            "password": "hunter2",
            "safe": "Bearer mySecretBearerToken12345"
          },
          "items": [
            {"authorization": "Basic dXNlcjpwYXNz", "label": "ok"}
          ]
        }
        """
        let sanitized = ToolCallPayloadSanitizer.sanitizeArguments(rawJSON)
        XCTAssertFalse(sanitized.truncated)
        XCTAssertFalse(sanitized.text.contains("raw-secret-value"))
        XCTAssertFalse(sanitized.text.contains("tok-12345678"))
        XCTAssertFalse(sanitized.text.contains("hunter2"))
        XCTAssertFalse(sanitized.text.contains("mySecretBearerToken12345"))
        XCTAssertFalse(sanitized.text.contains("dXNlcjpwYXNz"))
        XCTAssertTrue(sanitized.text.contains("weather in Tokyo"))
        XCTAssertTrue(sanitized.text.contains("[REDACTED]"))

        let plainText = "Authorization: Bearer supersecretvalue1234\nCookie: session=abc\nResult: sk-1234567890abcdef1234"
        let sanitizedPlain = ToolCallPayloadSanitizer.sanitizeOutput(plainText)
        XCTAssertFalse(sanitizedPlain.text.contains("supersecretvalue1234"))
        XCTAssertFalse(sanitizedPlain.text.contains("session=abc"))
        XCTAssertFalse(sanitizedPlain.text.contains("sk-1234567890abcdef1234"))
        XCTAssertTrue(sanitizedPlain.text.contains("[REDACTED]"))

        // Multi-byte CJK and emoji truncation never exceeds maxBytes and produces valid UTF-8.
        let emojiBlob = String(repeating: "👨‍👩‍👧‍👦中文", count: 600)
        let boundedArgs = ToolCallPayloadSanitizer.sanitizeArguments(emojiBlob)
        XCTAssertTrue(boundedArgs.truncated)
        XCTAssertLessThanOrEqual(boundedArgs.text.utf8.count, ToolCallPayloadSanitizer.maxPersistedArgumentsBytes)
        XCTAssertTrue(boundedArgs.text.unicodeScalars.allSatisfy { $0.value > 0 })

        let boundedOut = ToolCallPayloadSanitizer.sanitizeOutput(String(repeating: "汉字🚀", count: 2_000))
        XCTAssertTrue(boundedOut.truncated)
        XCTAssertLessThanOrEqual(boundedOut.text.utf8.count, ToolCallPayloadSanitizer.maxPersistedOutputBytes)
    }

    // MARK: - 3. StreamingSlotState Live Tool Lifecycle

    func testStreamingSlotStateToolLifecycleAndContinuationInitialCalls() {
        let initial = ToolCallRecord(
            id: "prev-1",
            name: "search_documents",
            argumentsSummary: "chapter 1",
            resultSummary: "2 处片段",
            succeeded: true,
            round: 1,
            status: .succeeded,
            durationMs: 42
        )
        let slot = StreamingSlotState(
            messageID: UUID(),
            conversationID: UUID(),
            initialContent: "Part 1",
            initialToolCalls: [initial]
        )
        XCTAssertEqual(slot.liveToolCalls, [initial])

        let queued = ToolCallRecord(id: "new-1", name: "web_search", argumentsSummary: "q", resultSummary: "", succeeded: false, round: 2, status: .queued)
        slot.beginToolRound(entries: [queued])
        XCTAssertEqual(slot.liveToolCalls.count, 2)
        XCTAssertEqual(slot.liveToolCalls[1].effectiveStatus, .queued)

        slot.updateToolCall(id: "new-1") { $0.status = .awaitingApproval }
        XCTAssertEqual(slot.liveToolCalls[1].effectiveStatus, .awaitingApproval)

        slot.updateToolCall(id: "new-1") { $0.status = .running }
        XCTAssertEqual(slot.liveToolCalls[1].effectiveStatus, .running)

        slot.resetForRetry(initialContent: "Part 1", initialToolCalls: [initial])
        XCTAssertEqual(slot.liveToolCalls, [initial])
    }

    // MARK: - 4. Live Per-Step Skip (Running Tool) Continues Turn Cleanly

    func testSkippingRunningToolCallCancelsOnlyThatStepAndContinuesTurn() async throws {
        useMockSearchDestination()
        let container = try makeContainer()
        let context = container.mainContext
        let provider = makeLocalProvider()
        let chat = Conversation()
        chat.assistanceSettings.enableAgentTools = true
        context.insert(provider)
        context.insert(chat)
        try context.save()

        let recordedRequests = LockedBox<[LLMChatRequest]>([])
        let roundCounter = LockedBox<Int>(0)
        let searchStarted = LockedBox<Bool>(false)

        let engine = ChatRuntime(
            search: { _ in
                searchStarted.withLock { $0 = true }
                // Wait long enough to be cancelled by per-step skip.
                try await Task.sleep(for: .seconds(10))
                return SearchEvidence(query: "slow", searchedAt: Date(), sources: [], credits: nil, tavilyQueries: ["slow"])
            },
            stream: { request in
                recordedRequests.withLock { $0.append(request) }
                let turn = roundCounter.withLock { value -> Int in
                    value += 1
                    return value
                }
                return AsyncThrowingStream { continuation in
                    if turn == 1 {
                        continuation.yield(.toolCall(LLMToolCall(
                            id: "call-slow-1",
                            name: "web_search",
                            argumentsJSON: #"{"query":"slow query"}"#
                        )))
                        continuation.yield(.done)
                        continuation.finish()
                    } else {
                        continuation.yield(.contentDelta("Recovered without search."))
                        continuation.yield(.done)
                        continuation.finish()
                    }
                }
            }
        )

        let target = provider.makeTarget(for: provider.models[0])
        let userMsg = ChatMessage(role: .user, content: "Find latest info")
        userMsg.conversation = chat
        let reply = ChatMessage(role: .assistant, content: "", target: target, isStreaming: true)
        reply.parentMessageID = userMsg.id
        reply.conversation = chat
        context.insert(userMsg)
        context.insert(reply)
        try context.save()

        let slot = StreamSlot(
            message: reply,
            candidates: [provider.makeTarget(for: provider.models[0])],
            kind: .answer,
            tools: AgentToolRunner.definitions(hasTavilyKey: true)
        )
        engine.slotRunner.launchStreamingTasks(
            slots: [slot],
            historySnapshot: [LLMPromptMessage(role: .user, content: "Find latest info")],
            searchQuery: nil,
            conversation: chat,
            providers: [provider],
            context: context
        )

        // Wait for web_search approval prompt, approve it so the search starts running.
        let approvalDeadline = ContinuousClock.now + .seconds(3)
        while engine.tools.pendingApproval(in: chat.id) == nil && ContinuousClock.now < approvalDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        let approval = try XCTUnwrap(engine.tools.pendingApproval(in: chat.id))
        XCTAssertEqual(approval.toolCallID, "call-slow-1")
        XCTAssertEqual(engine.sessions.slotState(for: reply.id)?.liveToolCalls.first?.effectiveStatus, .awaitingApproval)
        engine.tools.resolveApproval(id: approval.id, decision: .allow, rememberHost: false)

        // Wait until search handler actually begins running, then skip ONLY this step.
        let runDeadline = ContinuousClock.now + .seconds(3)
        while !searchStarted.withLock({ $0 }) && ContinuousClock.now < runDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(searchStarted.withLock { $0 })
        engine.tools.cancelOrSkipToolCall(id: "call-slow-1", in: chat.id)

        await waitUntilIdle(engine, conversationID: chat.id)

        // The turn MUST finish with round 2's recovered content rather than aborting.
        XCTAssertEqual(reply.content, "Recovered without search.")
        XCTAssertNil(reply.errorMessage)
        XCTAssertFalse(reply.isStreaming)

        let savedCall = try XCTUnwrap(reply.assistanceMetadata.toolCalls.first)
        XCTAssertEqual(savedCall.id, "call-slow-1")
        XCTAssertEqual(savedCall.effectiveStatus, .cancelled)
        XCTAssertFalse(savedCall.succeeded)
        XCTAssertNotNil(savedCall.requestRecordID)

        // Round 2 request must have received the skipped tool result.
        let requests = recordedRequests.withLock { $0 }
        XCTAssertEqual(requests.count, 2)
        let toolMessage = requests[1].messages.first(where: { $0.role == .tool && $0.toolCallID == "call-slow-1" })
        XCTAssertEqual(toolMessage?.content, #"{"error":"Skipped by user"}"#)

        // Ledger record for web_search should be .cancelled.
        let records = try context.fetch(FetchDescriptor<RequestRecord>())
        let searchRecord = try XCTUnwrap(records.first(where: { $0.id == savedCall.requestRecordID }))
        XCTAssertEqual(searchRecord.kind, .webSearch)
        XCTAssertEqual(searchRecord.status, .cancelled)
    }

    // MARK: - 5. Pre-Skipping a Queued Tool Call in Multi-Call Round

    func testPreSkippingQueuedToolCallExecutesFirstAndSkipsSecondCleanly() async throws {
        useMockSearchDestination()
        let container = try makeContainer()
        let context = container.mainContext
        let provider = makeLocalProvider()
        let chat = Conversation()
        chat.assistanceSettings.enableAgentTools = true
        context.insert(provider)
        context.insert(chat)
        try context.save()

        let executedQueries = LockedBox<[String]>([])
        let roundCounter = LockedBox<Int>(0)

        let engine = ChatRuntime(
            search: { query in
                executedQueries.withLock { $0.append(query) }
                try await Task.sleep(for: .milliseconds(80))
                return SearchEvidence(query: query, searchedAt: Date(), sources: [], credits: nil, tavilyQueries: [query])
            },
            stream: { _ in
                let turn = roundCounter.withLock { v -> Int in v += 1; return v }
                return AsyncThrowingStream { continuation in
                    if turn == 1 {
                        continuation.yield(.toolCall(LLMToolCall(id: "call-1", name: "web_search", argumentsJSON: #"{"query":"first"}"#)))
                        continuation.yield(.toolCall(LLMToolCall(id: "call-2", name: "web_search", argumentsJSON: #"{"query":"second"}"#)))
                        continuation.yield(.done)
                        continuation.finish()
                    } else {
                        continuation.yield(.contentDelta("Finished with first only."))
                        continuation.yield(.done)
                        continuation.finish()
                    }
                }
            }
        )

        let target = provider.makeTarget(for: provider.models[0])
        let userMsg = ChatMessage(role: .user, content: "Two searches")
        userMsg.conversation = chat
        let reply = ChatMessage(role: .assistant, content: "", target: target, isStreaming: true)
        reply.parentMessageID = userMsg.id
        reply.conversation = chat
        context.insert(userMsg)
        context.insert(reply)
        try context.save()

        let slot = StreamSlot(
            message: reply,
            candidates: [provider.makeTarget(for: provider.models[0])],
            kind: .answer,
            tools: AgentToolRunner.definitions(hasTavilyKey: true)
        )
        engine.slotRunner.launchStreamingTasks(
            slots: [slot],
            historySnapshot: [LLMPromptMessage(role: .user, content: "Two searches")],
            searchQuery: nil,
            conversation: chat,
            providers: [provider],
            context: context
        )

        let deadline = ContinuousClock.now + .seconds(3)
        while engine.tools.pendingApproval(in: chat.id) == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        let approval1 = try XCTUnwrap(engine.tools.pendingApproval(in: chat.id))
        XCTAssertEqual(approval1.toolCallID, "call-1")

        // Pre-populate should already show call-2 as .queued; skip call-2 before approving call-1.
        let liveCalls = engine.sessions.slotState(for: reply.id)?.liveToolCalls ?? []
        XCTAssertEqual(liveCalls.map(\.id), ["call-1", "call-2"])
        XCTAssertEqual(liveCalls[1].effectiveStatus, .queued)

        engine.tools.cancelOrSkipToolCall(id: "call-2", in: chat.id)
        XCTAssertEqual(engine.sessions.slotState(for: reply.id)?.liveToolCalls[1].effectiveStatus, .cancelled)

        engine.tools.resolveApproval(id: approval1.id, decision: .allow, rememberHost: false)
        await waitUntilIdle(engine, conversationID: chat.id)

        XCTAssertEqual(reply.content, "Finished with first only.")
        XCTAssertEqual(executedQueries.withLock { $0 }, ["first"])
        let persisted = reply.assistanceMetadata.toolCalls
        XCTAssertEqual(persisted.count, 2)
        XCTAssertEqual(persisted[0].effectiveStatus, .succeeded)
        XCTAssertEqual(persisted[1].effectiveStatus, .cancelled)
        XCTAssertEqual(persisted[1].durationMs, 0)
    }

    // MARK: - 6. Approval Denial vs. Skip Distinction

    func testSearchApprovalCannotSurviveToolPermissionRevocation() async throws {
        useMockSearchDestination()
        let container = try makeContainer()
        let context = container.mainContext
        let chat = Conversation()
        chat.assistanceSettings.enableAgentTools = true
        let message = ChatMessage(role: .assistant, content: "")
        message.conversation = chat
        context.insert(chat)
        context.insert(message)
        try context.save()

        let sessions = ConversationSessionStore()
        let coordinator = ToolExecutionCoordinator(
            sessionStore: sessions,
            searchHandler: { query in
                XCTFail("Revoked search reached the transport")
                return SearchEvidence(query: query, searchedAt: Date(), sources: [], credits: nil, tavilyQueries: [query])
            }
        )

        let denyCall = LLMToolCall(id: "deny-call", name: "web_search", argumentsJSON: #"{"query":"denied q"}"#)
        let denyTask = Task { @MainActor in
            await coordinator.execute(
                call: denyCall, conversation: chat, message: message,
                context: context, userProvidedURLs: [], approvedKnowledgeIDs: []
            )
        }
        let d1 = ContinuousClock.now + .seconds(2)
        while coordinator.pendingApproval(in: chat.id) == nil && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pending1 = try XCTUnwrap(coordinator.pendingApproval(in: chat.id))
        chat.assistanceSettings.enableAgentTools = false
        chat.assistanceSettings.enableAgentTools = true
        coordinator.resolveApproval(id: pending1.id, decision: .allow, rememberHost: false)
        let output = await denyTask.value
        XCTAssertFalse(output.record.succeeded)
    }

    func testApprovalDenialRecordsDeniedAndBlockedWhileSkipRecordsCancelled() async throws {
        useMockSearchDestination()
        let container = try makeContainer()
        let context = container.mainContext
        let chat = Conversation()
        chat.assistanceSettings.enableAgentTools = true
        let message = ChatMessage(role: .assistant, content: "")
        message.conversation = chat
        context.insert(chat)
        context.insert(message)
        try context.save()

        let sessions = ConversationSessionStore()
        let coordinator = ToolExecutionCoordinator(
            sessionStore: sessions,
            searchHandler: { query in
                SearchEvidence(query: query, searchedAt: Date(), sources: [], credits: nil, tavilyQueries: [query])
            }
        )

        // Case A: Explicit approval denial -> .denied + RequestRecord.status == .blocked.
        let denyCall = LLMToolCall(id: "deny-call", name: "web_search", argumentsJSON: #"{"query":"denied q"}"#)
        let denyTask = Task { @MainActor in
            await coordinator.execute(
                call: denyCall, conversation: chat, message: message,
                context: context, userProvidedURLs: [], approvedKnowledgeIDs: []
            )
        }
        let d1 = ContinuousClock.now + .seconds(2)
        while coordinator.pendingApproval(in: chat.id) == nil && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pending1 = try XCTUnwrap(coordinator.pendingApproval(in: chat.id))
        coordinator.resolveApproval(id: pending1.id, decision: .deny, rememberHost: false)
        let denyOut = await denyTask.value
        XCTAssertEqual(denyOut.record.effectiveStatus, .denied)
        let denyLedgerID = try XCTUnwrap(denyOut.record.requestRecordID)

        // Case B: Skip while awaiting approval -> .cancelled + RequestRecord.status == .cancelled.
        let skipCall = LLMToolCall(id: "skip-call", name: "web_search", argumentsJSON: #"{"query":"skipped q"}"#)
        let skipTask = Task { @MainActor in
            await coordinator.execute(
                call: skipCall, conversation: chat, message: message,
                context: context, userProvidedURLs: [], approvedKnowledgeIDs: []
            )
        }
        let d2 = ContinuousClock.now + .seconds(2)
        while coordinator.pendingApproval(in: chat.id) == nil && ContinuousClock.now < d2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        coordinator.cancelOrSkipToolCall(id: "skip-call", in: chat.id)
        let skipOut = await skipTask.value
        XCTAssertEqual(skipOut.record.effectiveStatus, .cancelled)
        let skipLedgerID = try XCTUnwrap(skipOut.record.requestRecordID)

        let records = try context.fetch(FetchDescriptor<RequestRecord>())
        XCTAssertEqual(records.first(where: { $0.id == denyLedgerID })?.status, .blocked)
        XCTAssertEqual(records.first(where: { $0.id == skipLedgerID })?.status, .cancelled)
    }

    // MARK: - 7. MCP Request Ledger Tracking & Pricing/Budget/Speed Exclusion

    func testMCPToolLedgerTrackingCapturesHTTPStatusAndExcludesFromPricingAndBudgets() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previousConsent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        defer { AppCompliance.setAcceptedAIDisclosure(previousConsent) }

        let serverID = UUID()
        let tool = MCPDiscoveredTool(name: "lookup_doc", description: "Lookup", inputSchemaJSON: #"{"type":"object","properties":{"id":{"type":"string"}}}"#, isEnabled: true)
        let server = MCPServerConfig(
            id: serverID,
            name: "LocalMCP",
            endpointURL: "http://127.0.0.1:18080/mcp",
            isEnabled: true,
            requireApprovalPerCall: false,
            discoveredTools: [tool]
        )
        try MCPServerStore.shared.upsert(server)
        defer { MCPServerStore.shared.delete(id: serverID) }

        let namespaced = server.namespacedToolName(for: tool.name)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ToolTimelineMockURLProtocol.self]
        let mockSession = URLSession(configuration: config)

        let mode = LockedBox<String>("ok")
        ToolTimelineMockURLProtocol.setHandler { request in
            let url = request.url ?? URL(string: "http://127.0.0.1:18080/mcp")!
            if request.httpMethod == "DELETE" {
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            var bodyData = request.httpBody ?? Data()
            if bodyData.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4_096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read > 0 { bodyData.append(buffer, count: read) } else { break }
                }
                stream.close()
            }
            let json = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let method = json["method"] as? String ?? ""
            let reqID = json["id"] as? String ?? ""
            if method == "initialize" {
                let payload = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "id": reqID,
                    "result": ["protocolVersion": RemoteMCPClient.protocolVersion, "serverInfo": ["name": "LocalMCP"]]
                ])
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json", "Mcp-Session-Id": "sess-1"])!, payload)
            }
            if method == "notifications/initialized" {
                return (HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: nil)!, Data())
            }
            if mode.withLock({ $0 }) == "http502" {
                return (HTTPURLResponse(url: url, statusCode: 502, httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!, Data("Bad Gateway".utf8))
            }
            let payload = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": reqID,
                "result": ["content": [["type": "text", "text": #"{"doc":"ok","token":"secret-mcp-token-12345"}"#]], "isError": false]
            ])
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, payload)
        }
        defer { ToolTimelineMockURLProtocol.setHandler(nil) }

        let project = ChatProject(name: "MCPProj", spendingLimit: 10, currency: "USD")
        let chat = Conversation()
        chat.assistanceSettings.enableAgentTools = true
        chat.assistanceSettings.project = project
        let message = ChatMessage(role: .assistant, content: "")
        message.conversation = chat
        context.insert(chat)
        context.insert(message)
        try context.save()

        let sessions = ConversationSessionStore()
        let coordinator = ToolExecutionCoordinator(
            sessionStore: sessions,
            searchHandler: { query in SearchEvidence(query: query, searchedAt: Date(), sources: [], credits: nil, tavilyQueries: [query]) },
            mcpSession: mockSession
        )
        let sharedOperationID = UUID()

        // 1. Successful MCP tool call records .mcpTool ledger entry + redacted preview.
        let okCall = LLMToolCall(id: "mcp-ok", name: namespaced, argumentsJSON: #"{"id":"doc-1","api_key":"sk-secretkey1234567890"}"#)
        let okOut = await coordinator.execute(
            call: okCall, conversation: chat, message: message, context: context,
            userProvidedURLs: [], approvedKnowledgeIDs: [], round: 1, operationID: sharedOperationID
        )
        XCTAssertEqual(okOut.record.effectiveStatus, .succeeded)
        XCTAssertEqual(okOut.record.effectiveKind, .mcp)
        XCTAssertEqual(okOut.record.serverName, "LocalMCP")
        XCTAssertFalse(okOut.record.argumentsPreview?.contains("sk-secretkey") ?? false)
        XCTAssertFalse(okOut.record.outputPreview?.contains("secret-mcp-token-12345") ?? false)
        let okRecordID = try XCTUnwrap(okOut.record.requestRecordID)

        // 2. Failed HTTP 502 MCP tool call captures httpStatus on both RequestRecord and ToolCallRecord.
        mode.withLock { $0 = "http502" }
        let failCall = LLMToolCall(id: "mcp-fail", name: namespaced, argumentsJSON: #"{"id":"doc-2"}"#)
        let failOut = await coordinator.execute(
            call: failCall, conversation: chat, message: message, context: context,
            userProvidedURLs: [], approvedKnowledgeIDs: [], round: 2, operationID: sharedOperationID
        )
        XCTAssertEqual(failOut.record.effectiveStatus, .failed)
        XCTAssertEqual(failOut.record.httpStatus, 502)
        let failRecordID = try XCTUnwrap(failOut.record.requestRecordID)

        // Add one real billed model record ($2) to verify .mcpTool records are excluded from pricing/budgets/speed.
        var spec = ModelSpec(id: "priced-model", displayName: "Priced Model")
        spec.priceCurrency = "USD"
        spec.inputPricePerMillion = 2
        spec.outputPricePerMillion = 0
        let llmProvider = ProviderConfig(name: "Priced", protocolType: .openAICompatible, baseURL: "https://example.test", models: [spec])
        context.insert(llmProvider)
        let llmRecord = RequestRecord(target: llmProvider.makeTarget(for: spec), spec: spec, conversationID: chat.id, messageID: message.id, kind: .answer, operationID: sharedOperationID)
        llmRecord.promptTokens = 1_000_000
        llmRecord.completionTokens = 10
        llmRecord.outputChunkCount = 2
        llmRecord.firstContentMs = 100
        llmRecord.lastOutputMs = 1_100
        llmRecord.finish(.succeeded, elapsedMs: 1_150)
        context.insert(llmRecord)
        try context.save()

        let allRecords = try context.fetch(FetchDescriptor<RequestRecord>())
        let okLedger = try XCTUnwrap(allRecords.first(where: { $0.id == okRecordID }))
        let failLedger = try XCTUnwrap(allRecords.first(where: { $0.id == failRecordID }))
        XCTAssertEqual(okLedger.kind, .mcpTool)
        XCTAssertEqual(okLedger.operationID, sharedOperationID)
        XCTAssertEqual(okLedger.status, .succeeded)
        XCTAssertEqual(failLedger.kind, .mcpTool)
        XCTAssertEqual(failLedger.operationID, sharedOperationID)
        XCTAssertEqual(failLedger.status, .failed)
        XCTAssertEqual(failLedger.httpStatus, 502)

        // LedgerReport counts all 3 requests, but charges/groups/pricing/monthlyCosts exclude .mcpTool.
        let now = Date()
        let report = try await LedgerReport.load(scope: LedgerScope(period: .month, referenceDate: now, monthAnchor: now), container: container)
        XCTAssertEqual(report.count, 3)
        XCTAssertEqual(report.charges.count, 1)
        XCTAssertEqual(report.charges.totals, ["USD": 2])
        XCTAssertEqual(report.monthlyCosts, ["USD": 2])
        XCTAssertEqual(report.pricingItems.count, 0)
        XCTAssertEqual(report.groups.count, 1)
        XCTAssertEqual(report.speedSummary?.count, 1)

        // MonthlySpendProjection excludes .mcpTool (does not report missing prices from MCP rows).
        let projection = MonthlySpendProjection()
        let spendText = try await projection.text(in: container, now: now)
        XCTAssertNotNil(spendText)
        XCTAssertFalse(spendText?.contains("未定价") ?? true)

        // MonthlyBudgetEvaluator excludes .mcpTool.
        let suiteName = "ToolTimelineBudget-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = AppPreferences(defaults: defaults)
        prefs.monthlyBudgetLimit = 10
        prefs.monthlyBudgetCurrency = "USD"
        let budgetEval = MonthlyBudgetEvaluator.evaluateCurrentMonth(in: context, preferences: prefs, now: now)
        XCTAssertEqual(budgetEval.spent, 2, accuracy: 0.0001)

        // TurnCostReview project & monthly spending exclude .mcpTool (known $2 spent, not unknown nil).
        let review = TurnCostReview(
            targets: [llmProvider.makeTarget(for: spec)],
            providers: [llmProvider],
            conversation: chat,
            turnBudget: nil,
            context: context,
            monthly: TurnCostReview.Monthly(limit: 10, currency: "USD", alertRatio: 0.8, context: context, now: now)
        )
        let estimate = TokenEstimator.Estimate(
            inputTokens: 1_000,
            cost: .init(amount: 0.01, currency: "USD")
        )
        let evaluated = review.evaluate([estimate])
        XCTAssertEqual(review.limits.first?.spent, 2)
        XCTAssertEqual(review.monthly?.spent, 2)
        XCTAssertNil(evaluated.spendingNotice)
        XCTAssertTrue(evaluated.budgetNotice?.contains("8") == true)
    }
}
