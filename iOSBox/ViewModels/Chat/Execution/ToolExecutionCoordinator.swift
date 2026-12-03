import Foundation
import FugueCore
import SwiftData

/// Coordinates tool approval prompts (FIFO queue per conversation, private continuations,
/// host/MCP authorization memory) and `AgentToolRunner` / MCP tool execution.
@MainActor
final class ToolExecutionCoordinator {
    private struct QueuedApproval {
        let snapshot: PendingToolApproval
        let continuation: CheckedContinuation<WebpageApprovalDecision, Never>
    }

    private let sessionStore: ConversationSessionStore
    private let searchHandler: @Sendable (String) async throws -> SearchEvidence
    private let webpageReader: (@Sendable (URL) async throws -> ReadablePage)?
    private let customWebpageApprovalHandler: (@MainActor (URL, UUID) async -> WebpageApprovalDecision)?

    private var approvalQueues: [UUID: [QueuedApproval]] = [:]
    private var approvedWebpageIdentities: [UUID: Set<String>] = [:]
    private var approvedMCPServers: [UUID: [UUID: URL]] = [:]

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
        guard let entries = approvalQueues.removeValue(forKey: conversationID) else {
            sessionStore.setPendingApproval(nil, for: conversationID)
            return
        }
        sessionStore.setPendingApproval(nil, for: conversationID)
        for entry in entries {
            entry.continuation.resume(returning: .deny)
        }
    }

    func cancelAllApprovals() {
        let conversationIDs = Array(approvalQueues.keys)
        for id in conversationIDs {
            cancelApprovals(in: id)
        }
    }

    func resolveApproval(id: UUID, decision: WebpageApprovalDecision, rememberHost: Bool) {
        for (conversationID, var queue) in approvalQueues {
            guard let index = queue.firstIndex(where: { $0.snapshot.id == id }) else { continue }
            let entry = queue.remove(at: index)
            if queue.isEmpty {
                approvalQueues.removeValue(forKey: conversationID)
            } else {
                approvalQueues[conversationID] = queue
            }

            if rememberHost, decision == .allow {
                switch entry.snapshot.kind {
                case .mcpTool(let serverID, _, _):
                    approvedMCPServers[conversationID, default: [:]][serverID] = entry.snapshot.url
                case .webpage:
                    approvedWebpageIdentities[conversationID, default: []].insert(
                        URLReader.requestIdentity(entry.snapshot.url)
                    )
                case .webSearch:
                    break
                }
            }

            sessionStore.setPendingApproval(approvalQueues[conversationID]?.first?.snapshot, for: conversationID)
            entry.continuation.resume(returning: decision)
            return
        }
    }

    func requestMCPToolApproval(for request: MCPToolApprovalRequest, conversationID: UUID) async -> WebpageApprovalDecision {
        if approvedMCPServers[conversationID]?[request.serverID] == request.endpointURL {
            return .allow
        }
        let promptID = UUID()
        let snapshot = PendingToolApproval(
            id: promptID,
            conversationID: conversationID,
            url: request.endpointURL,
            kind: .mcpTool(
                serverID: request.serverID,
                title: "\(request.serverName) · \(request.toolName)",
                detail: request.argumentsPreview
            )
        )
        return await enqueueApproval(snapshot)
    }

    func requestWebpageApproval(
        for url: URL,
        conversationID: UUID,
        searchQuery: String? = nil
    ) async -> WebpageApprovalDecision {
        if searchQuery == nil, let customWebpageApprovalHandler {
            return await customWebpageApprovalHandler(url, conversationID)
        }
        if searchQuery == nil,
           approvedWebpageIdentities[conversationID]?.contains(URLReader.requestIdentity(url)) == true {
            return .allow
        }
        let promptID = UUID()
        let snapshot = PendingToolApproval(
            id: promptID,
            conversationID: conversationID,
            url: url,
            kind: searchQuery.map { .webSearch(query: $0) } ?? .webpage
        )
        return await enqueueApproval(snapshot)
    }

    private func enqueueApproval(_ snapshot: PendingToolApproval) async -> WebpageApprovalDecision {
        let conversationID = snapshot.conversationID
        let promptID = snapshot.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .deny)
                    return
                }
                var queue = approvalQueues[conversationID] ?? []
                queue.append(QueuedApproval(snapshot: snapshot, continuation: continuation))
                approvalQueues[conversationID] = queue
                sessionStore.setPendingApproval(queue.first?.snapshot, for: conversationID)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveApproval(id: promptID, decision: .deny, rememberHost: false)
            }
        }
    }

    func execute(
        call: LLMToolCall,
        conversation: Conversation,
        message: ChatMessage,
        context: ModelContext,
        userProvidedURLs: Set<String>,
        approvedKnowledgeIDs: Set<UUID>
    ) async -> AgentToolRunner.ExecutionOutput {
        let conversationID = conversation.id
        let start = ContinuousClock.now
        if MCPServerStore.isMCPToolName(call.name) {
            let output = await MCPServerStore.shared.executeToolCall(call) { @MainActor [weak self] req in
                guard let self else { return .deny }
                return await self.requestMCPToolApproval(for: req, conversationID: conversationID)
            }
            if ChatExecutionUtilities.isAlive(message) {
                var meta = message.assistanceMetadata
                meta.toolCalls.append(output.record)
                message.assistanceMetadata = meta
            }
            return output
        }

        var searchRecord: RequestRecord?
        if call.name == "web_search" {
            let r = RequestRecord(
                target: WebSearchClient.ledgerTarget,
                spec: nil,
                conversationID: conversationID,
                messageID: message.id,
                kind: .webSearch
            )
            context.insert(r)
            searchRecord = r
        }

        let knowledgeHandler: (@Sendable (String) async throws -> KnowledgeEvidence)?
        if call.name == "search_documents" && !message.assistanceMetadata.omittedKnowledge {
            let passageLimit = AppPreferences.shared.toolPassageLimit
            let kbVolumeIDs = conversation.assistanceSettings.knowledgeVolumeIDs.filter(approvedKnowledgeIDs.contains)
            let limits = conversation.readingChapterLimits
            if kbVolumeIDs.isEmpty {
                knowledgeHandler = nil
            } else {
                let snapshots = ProjectKnowledgeSearch.snapshots(for: kbVolumeIDs, in: context, skipCachedIn: .shared)
                if snapshots.isEmpty {
                    knowledgeHandler = { query in
                        KnowledgeEvidence(query: query, passages: [])
                    }
                } else {
                    knowledgeHandler = { [weak self] query in
                        let result = try await ProjectKnowledgeSearch.shared.retrieveCheckingCache(
                            from: snapshots,
                            query: query,
                            maxPassages: passageLimit,
                            chapterLimits: limits
                        )
                        guard !result.missingVolumeIDs.isEmpty else { return result.evidence }
                        let reloaded = await MainActor.run { [weak self] () -> [KnowledgeDocumentSnapshot] in
                            guard let ctx = self?.sessionStore.activeContext(for: conversationID) else { return [] }
                            return ProjectKnowledgeSearch.snapshots(for: result.missingVolumeIDs, in: ctx, skipCachedIn: nil)
                        }
                        guard !reloaded.isEmpty else { return result.evidence }
                        let missedSet = Set(result.missingVolumeIDs)
                        let byID = Dictionary(uniqueKeysWithValues: reloaded.map { ($0.id, $0) })
                        let mergedSnapshots = snapshots.map { doc in
                            missedSet.contains(doc.id) ? (byID[doc.id] ?? doc) : doc
                        }
                        return try await ProjectKnowledgeSearch.shared.retrieve(
                            from: mergedSnapshots,
                            query: query,
                            maxPassages: passageLimit,
                            chapterLimits: limits
                        )
                    }
                }
            }
        } else {
            knowledgeHandler = nil
        }

        let gate: (@Sendable (URL) async -> WebpageApprovalDecision)?
        if call.name == "read_webpage" {
            gate = { @MainActor [weak self] url in
                if userProvidedURLs.contains(AgentToolRunner.canonicalURLKey(url)) {
                    return .allow
                }
                guard let self else { return .deny }
                return await self.requestWebpageApproval(for: url, conversationID: conversationID)
            }
        } else {
            gate = nil
        }

        let scopedSearchHandler: @Sendable (String) async throws -> SearchEvidence = { @MainActor [weak self, weak message, weak conversation] query in
            guard let self, let message, let conversation,
                  ChatExecutionUtilities.isAlive(message), ChatExecutionUtilities.isAlive(conversation),
                  conversation.assistanceSettings.enableAgentTools else {
                throw LLMError.unavailableTool
            }
            guard let recipient = URL(string: "https://api.tavily.com/search"),
                  await self.requestWebpageApproval(for: recipient, conversationID: conversationID, searchQuery: query) == .allow else {
                throw LLMError.unavailableTool
            }
            try Task.checkCancellation()
            guard ChatExecutionUtilities.isAlive(conversation), ChatExecutionUtilities.isAlive(message),
                  conversation.assistanceSettings.enableAgentTools else {
                throw LLMError.unavailableTool
            }
            return try await self.searchHandler(query)
        }

        let output = await AgentToolRunner.execute(
            call,
            searchHandler: scopedSearchHandler,
            webpageHandler: webpageReader,
            webpageApproval: gate,
            knowledgeHandler: knowledgeHandler
        )

        if let searchRecord {
            let elapsed = ChatExecutionUtilities.milliseconds(start.duration(to: .now))
            if let err = output.error, ChatExecutionUtilities.isCancellation(err) {
                searchRecord.finish(.cancelled, elapsedMs: elapsed)
            } else {
                if let code = (output.error as? SearchError)?.httpStatusCode {
                    searchRecord.httpStatus = code
                }
                searchRecord.finish(output.record.succeeded ? .succeeded : .failed, elapsedMs: elapsed)
            }
        }

        if ChatExecutionUtilities.isAlive(message) {
            var meta = message.assistanceMetadata
            meta.toolCalls.append(output.record)
            if let evidence = output.searchEvidence {
                if var existing = meta.search {
                    existing.appendSearch(evidence)
                    meta.search = existing
                } else {
                    meta.search = evidence
                }
            }
            if let kbEv = output.knowledgeEvidence {
                if let existingKB = meta.knowledgeEvidence {
                    meta.knowledgeEvidence = existingKB.merged(with: kbEv)
                } else {
                    meta.knowledgeEvidence = kbEv
                }
            }
            if let memory = output.proposedMemory,
               !meta.proposedMemories.contains(memory),
               !meta.handledMemories.contains(memory) {
                meta.proposedMemories.append(memory)
            }
            message.assistanceMetadata = meta
        }
        return output
    }
}
