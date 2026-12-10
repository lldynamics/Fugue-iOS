import Foundation
import FugueCore
import SwiftData

/// Coordinates tool approval prompts (FIFO queue per conversation, private continuations,
/// host/MCP authorization memory) and `AgentToolRunner` / MCP tool execution.
@MainActor
final class ToolExecutionCoordinator {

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

    private var approvalQueues: [UUID: [QueuedApproval]] = [:]
    private var approvedWebpageIdentities: [UUID: Set<String>] = [:]
    private var approvedMCPTools: [UUID: Set<MCPGrant>] = [:]
    private var authorizationObserver: NotificationObserverToken?

    init(
        sessionStore: ConversationSessionStore = .shared,
        searchHandler: @escaping @Sendable (String) async throws -> SearchEvidence,
        webpageReader: (@Sendable (URL) async throws -> ReadablePage)? = nil,
        customWebpageApprovalHandler: (@MainActor (URL, UUID) async -> WebpageApprovalDecision)? = nil
    ) {
        self.sessionStore = sessionStore
        self.searchHandler = searchHandler
        self.webpageReader = webpageReader
        self.customWebpageApprovalHandler = customWebpageApprovalHandler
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
        let entries = approvalQueues.removeValue(forKey: conversationID) ?? []
        sessionStore.setPendingApproval(nil, for: conversationID)
        for entry in entries { entry.continuation.resume(returning: .deny) }
    }

    func cancelAllApprovals() {
        approvedMCPTools.removeAll()
        for id in Array(approvalQueues.keys) { cancelApprovals(in: id) }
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

    func requestMCPToolApproval(for request: MCPToolApprovalRequest, conversationID: UUID) async -> WebpageApprovalDecision {
        guard !AppLockController.shared.effectiveIsLocked() else { return .deny }
        let grant = MCPGrant(serverID: request.serverID, url: request.endpointURL, tool: request.toolName,
                             authorizationGeneration: MCPServerStore.shared.authorizationGeneration,
                             lockGeneration: AppLockController.shared.lockGeneration)
        if approvedMCPTools[conversationID]?.contains(grant) == true { return .allow }
        return await enqueueApproval(PendingToolApproval(
            id: UUID(), conversationID: conversationID, url: request.endpointURL,
            kind: .mcpTool(serverID: request.serverID, title: "\(request.serverName) · \(request.toolName)", detail: request.argumentsJSON)
        ), mcpGrant: grant)
    }

    func requestWebpageApproval(for url: URL, conversationID: UUID, searchQuery: String? = nil) async -> WebpageApprovalDecision {
        if searchQuery == nil, let customWebpageApprovalHandler {
            return await customWebpageApprovalHandler(url, conversationID)
        }
        if searchQuery == nil, approvedWebpageIdentities[conversationID]?.contains(URLReader.requestIdentity(url)) == true {
            return .allow
        }
        return await enqueueApproval(PendingToolApproval(
            id: UUID(), conversationID: conversationID, url: url,
            kind: searchQuery.map { .webSearch(query: $0) } ?? .webpage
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
        context: ModelContext, userProvidedURLs: Set<String>, approvedKnowledgeIDs: Set<UUID>
    ) async -> AgentToolRunner.ExecutionOutput {
        let conversationID = conversation.id
        let start = ContinuousClock.now
        if MCPServerStore.isMCPToolName(call.name) {
            let authorizationEpoch = conversation.toolAuthorizationEpoch
            let lockGeneration = AppLockController.shared.lockGeneration
            let output = await MCPServerStore.shared.executeToolCall(call, isAuthorized: { [weak conversation, weak message] in
                guard let conversation, let message else { return false }
                return ChatExecutionUtilities.isAlive(conversation) && ChatExecutionUtilities.isAlive(message)
                    && conversation.assistanceSettings.enableAgentTools && conversation.toolAuthorizationEpoch == authorizationEpoch
                    && !AppLockController.shared.effectiveIsLocked() && AppLockController.shared.lockGeneration == lockGeneration
                    && !conversation.isGroupMode && !conversation.isArenaMode
            }) { @MainActor [weak self] req in
                guard let self else { return .deny }
                return await self.requestMCPToolApproval(for: req, conversationID: conversationID)
            }
            updateMetadata(on: message) { $0.toolCalls.append(output.record) }
            return output
        }

        var searchRecord: RequestRecord?
        if call.name == "web_search" {
            let record = RequestRecord(target: WebSearchClient.ledgerTarget, spec: nil, conversationID: conversationID, messageID: message.id, kind: .webSearch)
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

        let scopedSearchHandler: @Sendable (String) async throws -> SearchEvidence = { @MainActor [weak self, weak message, weak conversation] query in
            @MainActor func canExecute() -> Bool {
                guard let message, let conversation else { return false }
                return ChatExecutionUtilities.isAlive(message) && ChatExecutionUtilities.isAlive(conversation) && conversation.assistanceSettings.enableAgentTools
            }
            guard let self, canExecute(), let destination = WebSearchClient.destination(),
                  await self.requestWebpageApproval(for: destination.endpoint, conversationID: conversationID, searchQuery: query) == .allow else {
                throw LLMError.unavailableTool
            }
            try Task.checkCancellation()
            guard canExecute(), WebSearchClient.destination() == destination else { throw LLMError.unavailableTool }
            return try await WebSearchClient.$approvedDestination.withValue(destination) {
                try await self.searchHandler(query)
            }
        }

        let output = await AgentToolRunner.execute(
            call, searchHandler: scopedSearchHandler, knowledgeHandler: knowledgeHandler
        )

        if let searchRecord {
            let elapsed = ChatExecutionUtilities.milliseconds(start.duration(to: .now))
            if let err = output.error, ChatExecutionUtilities.isCancellation(err) {
                searchRecord.finish(.cancelled, elapsedMs: elapsed)
            } else {
                if let code = (output.error as? SearchError)?.httpStatusCode { searchRecord.httpStatus = code }
                searchRecord.finish(output.record.succeeded ? .succeeded : .failed, elapsedMs: elapsed)
            }
        }

        updateMetadata(on: message) { meta in
            meta.toolCalls.append(output.record)
            if let evidence = output.searchEvidence {
                if var existing = meta.search { existing.appendSearch(evidence); meta.search = existing }
                else { meta.search = evidence }
            }
            if let kbEv = output.knowledgeEvidence {
                meta.knowledgeEvidence = meta.knowledgeEvidence?.merged(with: kbEv) ?? kbEv
            }
            if let memory = output.proposedMemory, !meta.proposedMemories.contains(memory), !meta.handledMemories.contains(memory) {
                meta.proposedMemories.append(memory)
            }
        }
        return output
    }
}
