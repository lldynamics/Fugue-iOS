import Foundation
import FugueCore
import FugueLLM
import SwiftData

/// Coordinates tool approval prompts (FIFO queue per conversation, private continuations,
/// host/MCP authorization memory) and `AgentToolRunner` / MCP tool execution.
@MainActor
final class ToolExecutionCoordinator {

    private struct ToolApprovalDeniedError: LocalizedError {
        var errorDescription: String? {
            String(localized: "用户已拒绝执行该工具。")
        }
    }

    private struct MCPGrant: Hashable {
        let serverID: UUID
        let url: URL
        let tool: String
        let authorizationGeneration: UInt64
        let lockGeneration: UInt64
    }

    private struct QueuedApproval {
        let mcpGrant: MCPGrant?
        let snapshot: PendingToolApproval
        let continuation: CheckedContinuation<WebpageApprovalDecision, Never>
    }

    private let sessionStore: ConversationSessionStore
    private let searchHandler: @Sendable (String) async throws -> SearchEvidence
    private let webpageReader: (@Sendable (URL) async throws -> ReadablePage)?
    private let customWebpageApprovalHandler: (@MainActor (URL, UUID) async -> WebpageApprovalDecision)?
    private let mcpSession: URLSession?

    private var approvalQueues: [UUID: [QueuedApproval]] = [:]
    private var approvedWebpageIdentities: [UUID: Set<String>] = [:]
    private var approvedMCPTools: [UUID: Set<MCPGrant>] = [:]
    private var activeToolTasks: [UUID: [String: Task<AgentToolRunner.ExecutionOutput, Never>]] = [:]
    private var skippedToolCallIDs: [UUID: Set<String>] = [:]
    private var authorizationObserver: NotificationObserverToken?

    init(
        sessionStore: ConversationSessionStore = .shared,
        searchHandler: @escaping @Sendable (String) async throws -> SearchEvidence,
        webpageReader: (@Sendable (URL) async throws -> ReadablePage)? = nil,
        customWebpageApprovalHandler: (@MainActor (URL, UUID) async -> WebpageApprovalDecision)? = nil,
        mcpSession: URLSession? = nil
    ) {
        self.sessionStore = sessionStore
        self.searchHandler = searchHandler
        self.webpageReader = webpageReader
        self.customWebpageApprovalHandler = customWebpageApprovalHandler
        self.mcpSession = mcpSession
        authorizationObserver = NotificationObserverToken(name: .iosBoxMCPAuthorizationChanged, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.approvedMCPTools.removeAll()
                let prompts = self.approvalQueues.values.flatMap { $0 }.filter { $0.mcpGrant != nil }
                for prompt in prompts { self.resolveApproval(id: prompt.snapshot.id, decision: .deny, rememberHost: false) }
            }
        }
    }

    var pendingApprovals: [PendingToolApproval] {
        approvalQueues.values.flatMap { $0.map(\.snapshot) }
    }

    func pendingApprovals(in conversationID: UUID) -> [PendingToolApproval] {
        approvalQueues[conversationID]?.map(\.snapshot) ?? []
    }

    func pendingApproval(in conversationID: UUID) -> PendingToolApproval? {
        approvalQueues[conversationID]?.first?.snapshot
    }

    func hasRememberedWebpageApproval(for url: URL, in conversationID: UUID) -> Bool {
        approvedWebpageIdentities[conversationID]?.contains(URLReader.requestIdentity(url)) == true
    }

    func hasAnyRememberedWebpageApproval(in conversationID: UUID) -> Bool {
        approvedWebpageIdentities[conversationID]?.isEmpty == false
    }

    func cancelApprovals(in conversationID: UUID) {
        clearToolCallControlState(in: conversationID)
        let entries = approvalQueues.removeValue(forKey: conversationID) ?? []
        sessionStore.setPendingApproval(nil, for: conversationID)
        for entry in entries { entry.continuation.resume(returning: .deny) }
    }

    func cancelAllApprovals() {
        approvedMCPTools.removeAll()
        for id in Set(approvalQueues.keys).union(activeToolTasks.keys).union(skippedToolCallIDs.keys) {
            cancelApprovals(in: id)
        }
    }

    func cancelOrSkipToolCall(id callID: String, in conversationID: UUID) {
        skippedToolCallIDs[conversationID, default: []].insert(callID)
        if let slots = sessionStore.existingSession(for: conversationID)?.streamingSlots.values {
            for slot in slots {
                slot.updateToolCall(id: callID) { record in
                    guard record.effectiveStatus.isActive else { return }
                    record.status = .cancelled
                    record.succeeded = false
                    record.resultSummary = String(localized: "已跳过")
                    record.errorDetail = String(localized: "用户已跳过此工具调用")
                }
            }
        }
        if let queue = approvalQueues[conversationID],
           let matching = queue.first(where: { $0.snapshot.toolCallID == callID }) {
            resolveApproval(id: matching.snapshot.id, decision: .deny, rememberHost: false)
        }
        if let runningTask = activeToolTasks[conversationID]?[callID] {
            runningTask.cancel()
        }
    }

    func consumeSkippedToolCall(id callID: String, in conversationID: UUID) -> Bool {
        guard var ids = skippedToolCallIDs[conversationID], ids.remove(callID) != nil else { return false }
        skippedToolCallIDs[conversationID] = ids.isEmpty ? nil : ids
        return true
    }

    func clearToolCallControlState(in conversationID: UUID) {
        if let tasks = activeToolTasks.removeValue(forKey: conversationID) {
            for task in tasks.values {
                task.cancel()
            }
        }
        skippedToolCallIDs.removeValue(forKey: conversationID)
    }

    static func makeInitialQueuedRecord(for call: LLMToolCall, round: Int) -> ToolCallRecord {
        let sanitizedArgs = ToolCallPayloadSanitizer.sanitizeArguments(call.argumentsJSON)
        let args = call.argumentsDictionary
        if MCPServerStore.isMCPToolName(call.name) {
            if let resolved = MCPServerStore.shared.resolveTool(named: call.name) {
                return ToolCallRecord(
                    id: call.id,
                    name: "\(resolved.server.name) · \(resolved.tool.name)",
                    argumentsSummary: String(sanitizedArgs.text.prefix(120)),
                    resultSummary: "",
                    succeeded: false,
                    rawToolName: call.name,
                    kind: .mcp,
                    serverName: resolved.server.name,
                    round: max(1, round),
                    status: .queued,
                    argumentsPreview: sanitizedArgs.text.isEmpty ? nil : sanitizedArgs.text,
                    argumentsTruncated: sanitizedArgs.truncated
                )
            }
            return ToolCallRecord(
                id: call.id,
                name: call.name,
                argumentsSummary: String(sanitizedArgs.text.prefix(120)),
                resultSummary: "",
                succeeded: false,
                rawToolName: call.name,
                kind: .mcp,
                round: max(1, round),
                status: .queued,
                argumentsPreview: sanitizedArgs.text.isEmpty ? nil : sanitizedArgs.text,
                argumentsTruncated: sanitizedArgs.truncated
            )
        }
        let kind = AgentToolRunner.inferredKind(for: call.name)
        let summary: String = {
            switch kind {
            case .webSearch, .searchDocuments:
                return (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            case .proposeMemory:
                return String((args["fact"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            case .mcp, .other:
                return String(sanitizedArgs.text.prefix(120))
            }
        }()
        return ToolCallRecord(
            id: call.id,
            name: call.name,
            argumentsSummary: summary,
            resultSummary: "",
            succeeded: false,
            rawToolName: call.name,
            kind: kind,
            round: max(1, round),
            status: .queued,
            argumentsPreview: sanitizedArgs.text.isEmpty ? nil : sanitizedArgs.text,
            argumentsTruncated: sanitizedArgs.truncated
        )
    }

    static func makeSkippedRecord(
        for call: LLMToolCall,
        round: Int,
        startedAt: Date? = nil,
        durationMs: Int = 0,
        requestRecordID: UUID? = nil
    ) -> ToolCallRecord {
        var record = makeInitialQueuedRecord(for: call, round: round)
        record.status = .cancelled
        record.succeeded = false
        record.resultSummary = String(localized: "已跳过")
        record.errorDetail = String(localized: "用户已跳过此工具调用")
        record.durationMs = max(0, durationMs)
        record.requestRecordID = requestRecordID
        record.startedAt = startedAt
        return record.sanitizedForPersistence()
    }

    func resolveApproval(id: UUID, decision: WebpageApprovalDecision, rememberHost: Bool) {
        for (conversationID, var queue) in approvalQueues {
            guard let index = queue.firstIndex(where: { $0.snapshot.id == id }) else { continue }
            let entry = queue.remove(at: index)
            approvalQueues[conversationID] = queue.isEmpty ? nil : queue
            if rememberHost, decision == .allow {
                switch entry.snapshot.kind {
                case .mcpTool:
                    if let grant = entry.mcpGrant { approvedMCPTools[conversationID, default: []].insert(grant) }
                case .webpage:
                    approvedWebpageIdentities[conversationID, default: []].insert(URLReader.requestIdentity(entry.snapshot.url))
                case .webSearch: break
                }
            }
            sessionStore.setPendingApproval(approvalQueues[conversationID]?.first?.snapshot, for: conversationID)
            entry.continuation.resume(returning: decision)
            return
        }
    }

    func requestMCPToolApproval(for request: MCPToolApprovalRequest, conversationID: UUID, toolCallID: String? = nil) async -> WebpageApprovalDecision {
        guard !AppLockController.shared.effectiveIsLocked() else { return .deny }
        let grant = MCPGrant(serverID: request.serverID, url: request.endpointURL, tool: request.toolName,
                             authorizationGeneration: MCPServerStore.shared.authorizationGeneration,
                             lockGeneration: AppLockController.shared.lockGeneration)
        if approvedMCPTools[conversationID]?.contains(grant) == true { return .allow }
        return await enqueueApproval(PendingToolApproval(
            id: UUID(), conversationID: conversationID, url: request.endpointURL,
            kind: .mcpTool(serverID: request.serverID, title: "\(request.serverName) · \(request.toolName)", detail: request.argumentsJSON),
            toolCallID: toolCallID
        ), mcpGrant: grant)
    }

    func requestWebpageApproval(for url: URL, conversationID: UUID, searchQuery: String? = nil, toolCallID: String? = nil) async -> WebpageApprovalDecision {
        if searchQuery == nil, let customWebpageApprovalHandler {
            return await customWebpageApprovalHandler(url, conversationID)
        }
        if searchQuery == nil, approvedWebpageIdentities[conversationID]?.contains(URLReader.requestIdentity(url)) == true {
            return .allow
        }
        return await enqueueApproval(PendingToolApproval(
            id: UUID(), conversationID: conversationID, url: url,
            kind: searchQuery.map { .webSearch(query: $0) } ?? .webpage,
            toolCallID: toolCallID
        ))
    }

    private func enqueueApproval(_ snapshot: PendingToolApproval, mcpGrant: MCPGrant? = nil) async -> WebpageApprovalDecision {
        let conversationID = snapshot.conversationID
        let promptID = snapshot.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: .deny); return }
                var queue = approvalQueues[conversationID] ?? []
                queue.append(QueuedApproval(mcpGrant: mcpGrant, snapshot: snapshot, continuation: continuation))
                approvalQueues[conversationID] = queue
                sessionStore.setPendingApproval(queue.first?.snapshot, for: conversationID)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolveApproval(id: promptID, decision: .deny, rememberHost: false) }
        }
    }

    private func updateMetadata(on message: ChatMessage, _ mutate: (inout AssistanceMetadata) -> Void) {
        guard ChatExecutionUtilities.isAlive(message) else { return }
        var meta = message.assistanceMetadata
        mutate(&meta)
        message.assistanceMetadata = meta
    }

    func execute(
        call: LLMToolCall, conversation: Conversation, message: ChatMessage,
        context: ModelContext, userProvidedURLs: Set<String>, approvedKnowledgeIDs: Set<UUID>,
        round: Int = 1,
        operationID: UUID = UUID(),
        slotState: StreamingSlotState? = nil,
        liveActivity: LiveActivityCoordinator = .shared
    ) async -> AgentToolRunner.ExecutionOutput {
        let conversationID = conversation.id
        let start = ContinuousClock.now
        let startedAt = Date()
        let activeSlot = slotState ?? sessionStore.slotState(for: message.id)
        let effectiveRound = max(1, round)

        if let activeSlot {
            if !activeSlot.liveToolCalls.contains(where: { $0.id == call.id }) {
                activeSlot.upsertToolCall(Self.makeInitialQueuedRecord(for: call, round: effectiveRound))
            }
            activeSlot.updateToolCall(id: call.id) { record in
                record.status = .running
                record.startedAt = startedAt
                record.round = effectiveRound
            }
        }

        let authorizationEpoch = conversation.toolAuthorizationEpoch
        let lockGeneration = AppLockController.shared.lockGeneration
        if MCPServerStore.isMCPToolName(call.name) {
            let resolvedMCP = MCPServerStore.shared.resolveTool(named: call.name)
            var mcpRecord: RequestRecord?
            if let resolvedMCP {
                let record = RequestRecord(
                    target: MCPServerStore.ledgerTarget(for: resolvedMCP.server, tool: resolvedMCP.tool),
                    spec: nil,
                    conversationID: conversationID,
                    messageID: message.id,
                    kind: .mcpTool,
                    operationID: operationID
                )
                context.insert(record)
                mcpRecord = record
            }

            let session = self.mcpSession
            let childTask = Task { @MainActor [weak self, weak conversation, weak message, weak activeSlot] () -> AgentToolRunner.ExecutionOutput in
                await MCPServerStore.shared.executeToolCall(call, session: session, isAuthorized: { [weak conversation, weak message] in
                    guard let conversation, let message else { return false }
                    return ChatExecutionUtilities.isAlive(conversation) && ChatExecutionUtilities.isAlive(message)
                        && conversation.assistanceSettings.enableAgentTools && conversation.toolAuthorizationEpoch == authorizationEpoch
                        && !AppLockController.shared.effectiveIsLocked() && AppLockController.shared.lockGeneration == lockGeneration
                        && !conversation.isGroupMode
                }) { @MainActor [weak self, weak activeSlot] req in
                    guard let self else { return .deny }
                    activeSlot?.updateToolCall(id: call.id) { $0.status = .awaitingApproval }
                    liveActivity.update(
                        conversationID: conversationID,
                        phaseText: String(localized: "等待确认工具调用…"),
                        phase: .generating,
                        previewSnippet: nil
                    )
                    let decision = await self.requestMCPToolApproval(for: req, conversationID: conversationID, toolCallID: call.id)
                    if decision == .allow {
                        activeSlot?.updateToolCall(id: call.id) { $0.status = .running }
                        liveActivity.update(
                            conversationID: conversationID,
                            phaseText: String(localized: "正在调用工具…"),
                            phase: .generating,
                            previewSnippet: nil
                        )
                    }
                    return decision
                }
            }
            activeToolTasks[conversationID, default: [:]][call.id] = childTask
            let rawOutput = await withTaskCancellationHandler {
                await childTask.value
            } onCancel: {
                childTask.cancel()
            }
            if activeToolTasks[conversationID]?[call.id] == childTask {
                activeToolTasks[conversationID]?.removeValue(forKey: call.id)
                if activeToolTasks[conversationID]?.isEmpty == true {
                    activeToolTasks.removeValue(forKey: conversationID)
                }
            }

            let elapsed = ChatExecutionUtilities.milliseconds(start.duration(to: .now))
            let wasSkipped = consumeSkippedToolCall(id: call.id, in: conversationID)
            if wasSkipped && !Task.isCancelled {
                mcpRecord?.finish(.cancelled, elapsedMs: elapsed)
                let skipped = Self.makeSkippedRecord(
                    for: call, round: effectiveRound, startedAt: startedAt, durationMs: elapsed, requestRecordID: mcpRecord?.id
                )
                activeSlot?.upsertToolCall(skipped)
                updateMetadata(on: message) { $0.toolCalls.append(skipped) }
                return AgentToolRunner.ExecutionOutput(toolOutputJSON: #"{"error":"Skipped by user"}"#, record: skipped)
            }

            var finalRecord = rawOutput.record
            finalRecord.round = effectiveRound
            finalRecord.durationMs = elapsed
            finalRecord.startedAt = startedAt
            finalRecord.requestRecordID = mcpRecord?.id
            if Task.isCancelled || rawOutput.error.map(ChatExecutionUtilities.isCancellation) == true {
                finalRecord.status = .cancelled
                finalRecord.succeeded = false
                mcpRecord?.finish(.cancelled, elapsedMs: elapsed)
            } else if (rawOutput.error as? RemoteMCPError) == .userDeclined {
                finalRecord.status = .denied
                finalRecord.succeeded = false
                mcpRecord?.finish(.blocked, elapsedMs: elapsed)
            } else if rawOutput.record.succeeded {
                finalRecord.status = .succeeded
                mcpRecord?.finish(.succeeded, elapsedMs: elapsed)
            } else {
                finalRecord.status = .failed
                if case .httpError(let code, _) = rawOutput.error as? RemoteMCPError {
                    mcpRecord?.httpStatus = code
                    finalRecord.httpStatus = code
                }
                mcpRecord?.finish(.failed, elapsedMs: elapsed)
            }
            finalRecord = finalRecord.sanitizedForPersistence()
            activeSlot?.upsertToolCall(finalRecord)
            updateMetadata(on: message) { $0.toolCalls.append(finalRecord) }
            return AgentToolRunner.ExecutionOutput(
                toolOutputJSON: rawOutput.toolOutputJSON,
                record: finalRecord,
                searchEvidence: rawOutput.searchEvidence,
                knowledgeEvidence: rawOutput.knowledgeEvidence,
                proposedMemory: rawOutput.proposedMemory,
                error: rawOutput.error
            )
        }

        var searchRecord: RequestRecord?
        if call.name == "web_search" {
            let record = RequestRecord(
                target: WebSearchClient.ledgerTarget,
                spec: nil,
                conversationID: conversationID,
                messageID: message.id,
                kind: .webSearch,
                operationID: operationID
            )
            context.insert(record)
            searchRecord = record
        }

        let knowledgeHandler: (@Sendable (String) async throws -> KnowledgeEvidence)?
        if call.name == "search_documents" && !message.assistanceMetadata.omittedKnowledge {
            let kbVolumeIDs = conversation.assistanceSettings.knowledgeVolumeIDs.filter(approvedKnowledgeIDs.contains)
            if kbVolumeIDs.isEmpty {
                knowledgeHandler = nil
            } else {
                let snapshots = KnowledgeRuntime.snapshots(for: kbVolumeIDs, in: context, skipCachedIn: .shared)
                if snapshots.isEmpty {
                    knowledgeHandler = { KnowledgeEvidence(query: $0, passages: []) }
                } else {
                    let passageLimit = AppPreferences.shared.toolPassageLimit
                    let limits = conversation.readingChapterLimits
                    knowledgeHandler = { [weak self] query in
                        try await KnowledgeRuntime.shared.retrieveWithCacheRetry(
                            initialSnapshots: snapshots, query: query, maxPassages: passageLimit, chapterLimits: limits
                        ) { [weak self] missingIDs in
                            await MainActor.run {
                                guard let ctx = self?.sessionStore.activeContext(for: conversationID) else { return [] }
                                return KnowledgeRuntime.snapshots(for: missingIDs, in: ctx, skipCachedIn: nil)
                            }
                        }
                    }
                }
            }
        } else {
            knowledgeHandler = nil
        }

        let scopedSearchHandler: @Sendable (String) async throws -> SearchEvidence = { @MainActor [weak self, weak message, weak conversation, weak activeSlot] query in
            @MainActor func canExecute() -> Bool {
                guard let message, let conversation else { return false }
                return ChatExecutionUtilities.isAlive(message) && ChatExecutionUtilities.isAlive(conversation)
                    && !conversation.isGroupMode && conversation.assistanceSettings.enableAgentTools
                    && conversation.toolAuthorizationEpoch == authorizationEpoch
                    && !AppLockController.shared.effectiveIsLocked() && AppLockController.shared.lockGeneration == lockGeneration
            }
            guard let self, canExecute(), let destination = WebSearchClient.destination() else {
                throw LLMError.unavailableTool
            }
            activeSlot?.updateToolCall(id: call.id) { $0.status = .awaitingApproval }
            liveActivity.update(
                conversationID: conversationID,
                phaseText: String(localized: "等待确认工具调用…"),
                phase: .generating,
                previewSnippet: nil
            )
            let decision = await self.requestWebpageApproval(for: destination.endpoint, conversationID: conversationID, searchQuery: query, toolCallID: call.id)
            try Task.checkCancellation()
            guard canExecute(), WebSearchClient.destination() == destination else { throw LLMError.unavailableTool }
            guard decision == .allow else {
                throw ToolApprovalDeniedError()
            }
            activeSlot?.updateToolCall(id: call.id) { $0.status = .running }
            liveActivity.update(
                conversationID: conversationID,
                phaseText: String(localized: "正在调用工具…"),
                phase: .generating,
                previewSnippet: nil
            )
            guard canExecute(), WebSearchClient.destination() == destination else { throw LLMError.unavailableTool }
            return try await WebSearchClient.$approvedDestination.withValue(destination) {
                let result = try await self.searchHandler(query)
                try Task.checkCancellation()
                guard canExecute(), WebSearchClient.destination() == destination else { throw LLMError.unavailableTool }
                return result
            }
        }

        let childTask = Task { @MainActor () -> AgentToolRunner.ExecutionOutput in
            await AgentToolRunner.execute(
                call, searchHandler: scopedSearchHandler, knowledgeHandler: knowledgeHandler
            )
        }
        activeToolTasks[conversationID, default: [:]][call.id] = childTask
        let rawOutput = await withTaskCancellationHandler {
            await childTask.value
        } onCancel: {
            childTask.cancel()
        }
        if activeToolTasks[conversationID]?[call.id] == childTask {
            activeToolTasks[conversationID]?.removeValue(forKey: call.id)
            if activeToolTasks[conversationID]?.isEmpty == true {
                activeToolTasks.removeValue(forKey: conversationID)
            }
        }

        let elapsed = ChatExecutionUtilities.milliseconds(start.duration(to: .now))
        let wasSkipped = consumeSkippedToolCall(id: call.id, in: conversationID)
        if wasSkipped && !Task.isCancelled {
            searchRecord?.finish(.cancelled, elapsedMs: elapsed)
            let skipped = Self.makeSkippedRecord(
                for: call, round: effectiveRound, startedAt: startedAt, durationMs: elapsed, requestRecordID: searchRecord?.id
            )
            activeSlot?.upsertToolCall(skipped)
            updateMetadata(on: message) { $0.toolCalls.append(skipped) }
            return AgentToolRunner.ExecutionOutput(toolOutputJSON: #"{"error":"Skipped by user"}"#, record: skipped)
        }

        var finalRecord = rawOutput.record
        finalRecord.round = effectiveRound
        finalRecord.durationMs = elapsed
        finalRecord.startedAt = startedAt
        finalRecord.requestRecordID = searchRecord?.id

        var finalToolOutputJSON = rawOutput.toolOutputJSON
        if rawOutput.error is ToolApprovalDeniedError {
            finalRecord.status = .denied
            finalRecord.succeeded = false
            finalRecord.resultSummary = String(localized: "用户已拒绝")
            finalRecord.errorDetail = String(localized: "用户已拒绝联网搜索请求。")
            finalToolOutputJSON = #"{"error":"User denied web search"}"#
            searchRecord?.finish(.blocked, elapsedMs: elapsed)
        } else if Task.isCancelled || rawOutput.error.map(ChatExecutionUtilities.isCancellation) == true {
            finalRecord.status = .cancelled
            finalRecord.succeeded = false
            searchRecord?.finish(.cancelled, elapsedMs: elapsed)
        } else {
            if let code = (rawOutput.error as? SearchError)?.httpStatusCode {
                searchRecord?.httpStatus = code
                finalRecord.httpStatus = code
            }
            finalRecord.status = rawOutput.record.succeeded ? .succeeded : .failed
            searchRecord?.finish(rawOutput.record.succeeded ? .succeeded : .failed, elapsedMs: elapsed)
        }

        finalRecord = finalRecord.sanitizedForPersistence()
        activeSlot?.upsertToolCall(finalRecord)

        updateMetadata(on: message) { meta in
            meta.toolCalls.append(finalRecord)
            if let evidence = rawOutput.searchEvidence {
                if var existing = meta.search { existing.appendSearch(evidence); meta.search = existing }
                else { meta.search = evidence }
            }
            if let kbEv = rawOutput.knowledgeEvidence {
                meta.knowledgeEvidence = meta.knowledgeEvidence?.merged(with: kbEv) ?? kbEv
            }
            if let memory = rawOutput.proposedMemory, !meta.proposedMemories.contains(memory), !meta.handledMemories.contains(memory) {
                meta.proposedMemories.append(memory)
            }
        }
        return AgentToolRunner.ExecutionOutput(
            toolOutputJSON: finalToolOutputJSON,
            record: finalRecord,
            searchEvidence: rawOutput.searchEvidence,
            knowledgeEvidence: rawOutput.knowledgeEvidence,
            proposedMemory: rawOutput.proposedMemory,
            error: rawOutput.error
        )
    }
}
