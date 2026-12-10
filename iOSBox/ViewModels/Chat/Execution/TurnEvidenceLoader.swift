import Foundation
import FugueCore
import SwiftData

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
    ) async {
        let usesKnowledge = !slots.contains { $0.message.assistanceMetadata.omittedKnowledge } && !approvedIDs.isEmpty
        let isSynthesisTurn = slots.allSatisfy { $0.kind == .synthesis || $0.message.isSynthesis }
        let isContinuationTurn = slots.allSatisfy { $0.kind == .continuation || $0.appendToExisting }
        guard !isSynthesisTurn && usesKnowledge else { return }

        if isContinuationTurn {
            if let saved = slots.compactMap({ $0.message.assistanceMetadata.knowledgeEvidence }).first {
                var existingKB = saved.forAutomaticPrompt
                existingKB.passages = existingKB.passages.filter { passage in
                    guard approvedIDs.contains(passage.volumeID), let index = passage.chapterIndex, index >= 0,
                          index <= (limits[passage.volumeID] ?? Int.max),
                          let book = try? BookLibrary.find(passage.volumeID, in: context),
                          let original = book.chapterText(at: index) else { return false }
                    return original.contains(passage.excerpt)
                }
                if !existingKB.passages.isEmpty {
                    let targetIdx = history.dropLast().lastIndex(where: { $0.role == .user })
                        ?? history.indices.last
                    if let targetIdx {
                        let targetMsg = history[targetIdx]
                        history[targetIdx] = LLMPromptMessage(
                            role: targetMsg.role,
                            content: (targetMsg.content.isEmpty ? "" : targetMsg.content + "\n\n") + existingKB.promptText(),
                            attachments: targetMsg.attachments
                        )
                    }
                }
            } else if let contMsg = slots.first?.message {
                let active = ConversationTree.activeMessages(in: conversation)
                let cutoff = active.firstIndex(where: { $0.id == contMsg.id }).map { Array(active[..<$0]) } ?? active
                let originalQuestion = PromptAssembler.bookQuestion(in: cutoff)
                if !originalQuestion.isEmpty,
                   let kbEv = try? await KnowledgeRuntime.retrieve(
                       volumeIDs: Array(approvedIDs),
                       in: context,
                       query: originalQuestion,
                       maxPassages: AppPreferences.shared.automaticPassageLimit,
                       chapterLimits: limits
                   ),
                   !kbEv.passages.isEmpty {
                    for slot in slots where ChatExecutionUtilities.isAlive(slot.message) && slot.message.assistanceMetadata.knowledgeEvidence == nil {
                        var meta = slot.message.assistanceMetadata
                        meta.knowledgeEvidence = kbEv
                        slot.message.assistanceMetadata = meta
                    }
                    let targetIdx = history.dropLast().lastIndex(where: { $0.role == .user })
                        ?? history.indices.last
                    if let targetIdx {
                        let targetMsg = history[targetIdx]
                        history[targetIdx] = LLMPromptMessage(
                            role: targetMsg.role,
                            content: (targetMsg.content.isEmpty ? "" : targetMsg.content + "\n\n") + kbEv.promptText(),
                            attachments: targetMsg.attachments
                        )
                    }
                }
            }
        } else {
            let question = history.last(where: { $0.role == .user })?.content ?? ""
            if let kbEv = try? await KnowledgeRuntime.retrieve(
                volumeIDs: Array(approvedIDs),
                in: context,
                query: question,
                maxPassages: AppPreferences.shared.automaticPassageLimit,
                chapterLimits: limits
            ) {
                for slot in slots where ChatExecutionUtilities.isAlive(slot.message) {
                    var meta = slot.message.assistanceMetadata
                    meta.knowledgeEvidence = kbEv
                    slot.message.assistanceMetadata = meta
                }
                if !kbEv.passages.isEmpty, let lastIdx = history.indices.last {
                    let oldLast = history[lastIdx]
                    history[lastIdx] = LLMPromptMessage(
                        role: oldLast.role,
                        content: (oldLast.content.isEmpty ? "" : oldLast.content + "\n\n") + kbEv.promptText(),
                        attachments: oldLast.attachments
                    )
                }
            }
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
