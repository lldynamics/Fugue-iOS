import Foundation
import FugueCore
import SwiftData

/// Coordinates webpage approval prompts and `AgentToolRunner` execution outside `ChatEngine`.
@MainActor
final class ToolExecutionCoordinator {
    struct PendingWebpageApproval: Identifiable {
        let id: UUID
        let conversationID: UUID
        let url: URL
        let continuation: CheckedContinuation<WebpageApprovalDecision, Never>
        var host: String { url.host ?? url.absoluteString }
    }

    private(set) var approvedHostsByConversation: [UUID: Set<String>] = [:]

    func pendingApproval(
        in conversationID: UUID,
        from approvals: [ChatEngine.PendingWebpageApproval]
    ) -> ChatEngine.PendingWebpageApproval? {
        approvals.first { $0.conversationID == conversationID }
    }

    func execute(
        call: LLMToolCall,
        conversation: Conversation,
        message: ChatMessage,
        context: ModelContext,
        userProvidedURLs: Set<String>,
        approvedKnowledgeIDs: Set<UUID>,
        searchHandler: @escaping @Sendable (String) async throws -> SearchEvidence,
        webpageReader: (@Sendable (URL) async throws -> ReadablePage)?,
        reloadSnapshots: @escaping @MainActor ([UUID], UUID) -> [KnowledgeDocumentSnapshot],
        approvalGate: (@Sendable (URL) async -> WebpageApprovalDecision)?,
        mcpApprovalGate: (@Sendable (MCPToolApprovalRequest) async -> WebpageApprovalDecision)? = nil
    ) async -> AgentToolRunner.ExecutionOutput {
        let conversationID = conversation.id
        let start = ContinuousClock.now
        if MCPServerStore.isMCPToolName(call.name) {
            let output = await MCPServerStore.shared.executeToolCall(call, approval: mcpApprovalGate)
            if ChatEngine.isAlive(message) {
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
                    knowledgeHandler = { query in
                        let result = try await ProjectKnowledgeSearch.shared.retrieveCheckingCache(
                            from: snapshots,
                            query: query,
                            maxPassages: passageLimit,
                            chapterLimits: limits
                        )
                        guard !result.missingVolumeIDs.isEmpty else { return result.evidence }
                        let reloaded = await MainActor.run {
                            reloadSnapshots(result.missingVolumeIDs, conversationID)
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
            gate = { url in
                if userProvidedURLs.contains(AgentToolRunner.canonicalURLKey(url)) {
                    return .allow
                }
                if let approvalGate {
                    return await approvalGate(url)
                }
                return .deny
            }
        } else {
            gate = nil
        }

        let output = await AgentToolRunner.execute(
            call,
            searchHandler: searchHandler,
            webpageHandler: webpageReader,
            webpageApproval: gate,
            knowledgeHandler: knowledgeHandler
        )

        if let searchRecord {
            let elapsed = ChatEngine.milliseconds(start.duration(to: .now))
            if let err = output.error, ChatEngine.isCancellation(err) {
                searchRecord.finish(.cancelled, elapsedMs: elapsed)
            } else {
                if let code = (output.error as? SearchError)?.httpStatusCode {
                    searchRecord.httpStatus = code
                }
                searchRecord.finish(output.record.succeeded ? .succeeded : .failed, elapsedMs: elapsed)
            }
        }

        if ChatEngine.isAlive(message) {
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
