import Foundation
import FugueCore
import SwiftData
import FuguePersistence

/// Unified pre-flight knowledge retrieval and Tavily web search loader shared by
/// single-chat/Arena turns and group relay sessions.
@MainActor
enum TurnEvidenceLoader {
    enum PreFlightSearchResult {
        case succeeded(SearchEvidence)
        case failed(errorText: String, status: RequestStatus)
    }

    static func loadKnowledgeForSlots(
        slots: [StreamSlot],
        history: inout [LLMPromptMessage],
        conversation: Conversation,
        approvedIDs: Set<UUID>,
        limits: [UUID: Int],
        context: ModelContext
    ) async throws {
        guard !approvedIDs.isEmpty, !slots.contains(where: { $0.message.assistanceMetadata.omittedKnowledge }),
              !slots.allSatisfy({ $0.kind == .synthesis || $0.message.isSynthesis }) else { return }

        let continuing = slots.allSatisfy { $0.kind == .continuation || $0.appendToExisting }
        let target = continuing ? history.dropLast().lastIndex(where: { $0.role == .user })
            : history.lastIndex(where: { $0.role == .user })
        let evidence: KnowledgeEvidence
        if continuing, let saved = slots.compactMap({ $0.message.assistanceMetadata.knowledgeEvidence }).first {
            var existing = saved.forAutomaticPrompt
            existing.passages = try existing.passages.filter { passage in
                guard approvedIDs.contains(passage.volumeID), let index = passage.chapterIndex, index >= 0,
                      index <= (limits[passage.volumeID] ?? Int.max) else { return false }
                guard let book = try? BookLibrary.find(passage.volumeID, in: context),
                      let original = book.chapterText(at: index) else {
                    throw UnreadableSource(title: passage.documentTitle, reason: BookImportError.unavailable.localizedDescription)
                }
                return original.contains(passage.excerpt)
            }
            evidence = existing
        } else {
            let query: String
            if continuing, let reply = slots.first?.message {
                let active = ConversationTree.activeMessages(in: conversation)
                query = PromptAssembler.bookQuestion(in: Array(active.prefix { $0.id != reply.id }))
            } else {
                query = target.map { history[$0].content } ?? ""
            }
            let runtime = KnowledgeRuntime.shared
            let ids = conversation.assistanceSettings.knowledgeVolumeIDs.filter(approvedIDs.contains)
            let docs = KnowledgeRuntime.snapshots(for: ids, in: context, skipCachedIn: runtime)
            guard Set(docs.map(\.id)) == approvedIDs else {
                throw UnreadableSource(title: String(localized: "知识库"), reason: BookImportError.unavailable.localizedDescription)
            }
            do {
                evidence = try await runtime.retrieveWithCacheRetry(
                    initialSnapshots: docs, query: query,
                    maxPassages: AppPreferences.shared.automaticPassageLimit, chapterLimits: limits,
                    requireAllVolumes: true
                ) { @MainActor missing in
                    KnowledgeRuntime.snapshots(for: missing, in: context)
                }
            } catch let failure as KnowledgeRuntime.DocumentReadFailure {
                throw UnreadableSource(title: failure.title, reason: failure.reason)
            } catch {
                if ChatExecutionUtilities.isCancellation(error) { throw error }
                throw UnreadableSource(title: docs.map(\.title).joined(separator: "、"), reason: error.localizedDescription)
            }
            try Task.checkCancellation()
            for slot in slots where ChatExecutionUtilities.isAlive(slot.message) {
                slot.message.assistanceMetadata.knowledgeEvidence = evidence
            }
        }
        guard !evidence.passages.isEmpty, let index = target ?? history.indices.last else { return }
        let original = history[index]
        history[index] = LLMPromptMessage(
            role: original.role,
            content: (original.content.isEmpty ? "" : original.content + "\n\n") + evidence.promptText(),
            attachments: original.attachments
        )
    }

    private struct UnreadableSource: LocalizedError {
        let title: String
        let reason: String
        var errorDescription: String? {
            String(localized: "无法读取资料「\(title)」：\(reason)。请恢复资料后重试，或选择“本次不使用知识库”后重新发送。")
        }
    }

    static func loadKnowledgeForGroup(
        volumeIDs: [UUID],
        limits: [UUID: Int],
        conversation: Conversation,
        context: ModelContext
    ) async -> KnowledgeEvidence? {
        guard !volumeIDs.isEmpty else { return nil }
        let query = PromptAssembler.bookQuestion(in: ConversationTree.activeMessages(in: conversation))
        return try? await KnowledgeRuntime.retrieve(
            volumeIDs: volumeIDs,
            in: context,
            query: query,
            maxPassages: AppPreferences.shared.automaticPassageLimit,
            chapterLimits: limits
        )
    }

    static func loadPreFlightWebSearch(
        query: String,
        conversationID: UUID,
        messageID: UUID,
        context: ModelContext,
        search: @escaping @Sendable (String) async throws -> SearchEvidence,
        destination: WebSearchDestination? = nil,
        currentDestination: (() -> WebSearchDestination?)? = nil
    ) async -> PreFlightSearchResult {
        let searchStart = ContinuousClock.now
        let searchRecord = RequestRecord(
            target: destination?.engine.ledgerTarget ?? WebSearchClient.ledgerTarget,
            spec: nil,
            conversationID: conversationID,
            messageID: messageID,
            kind: .webSearch
        )
        context.insert(searchRecord)

        do {
            let current = currentDestination.map { $0() } ?? WebSearchClient.manualDestination(query: query)
            guard current == destination else { throw AppCompliance.RequestChanged() }
            let evidence: SearchEvidence
            // This path receives the user-reviewed search field, not model-generated tool arguments.
            if let url = TavilySearchClient.explicitPageURL(query) {
                guard destination?.engine == .tavily, destination?.endpoint == TavilySearchClient.extractEndpoint
                else { throw SearchError.unsupportedPageReader }
                try AppCompliance.requireConsent()
                let key = KeychainService.shared.loadSecret(account: TavilySearchClient.keychainAccount)
                evidence = try await TavilySearchClient.extract(url: url, apiKey: key)
            } else {
                evidence = try await WebSearchClient.$approvedDestination.withValue(destination) {
                    try await search(query)
                }
            }
            try Task.checkCancellation()
            searchRecord.finish(.succeeded, elapsedMs: ChatExecutionUtilities.milliseconds(searchStart.duration(to: .now)))
            return .succeeded(evidence)
        } catch {
            let elapsed = ChatExecutionUtilities.milliseconds(searchStart.duration(to: .now))
            let errorText: String
            if ChatExecutionUtilities.isCancellation(error) {
                searchRecord.finish(.cancelled, elapsedMs: elapsed)
                errorText = String(localized: "已停止生成")
            } else {
                if let code = (error as? SearchError)?.httpStatusCode {
                    searchRecord.httpStatus = code
                }
                searchRecord.finish(.failed, elapsedMs: elapsed)
                errorText = error.localizedDescription
            }
            return .failed(errorText: errorText, status: searchRecord.status)
        }
    }
}
