import Foundation
import FugueCore
import SwiftData
import UIKit

extension ChatEngine {
    // MARK: - Lifecycle & Helpers

    static func outcomeStatus(of message: ChatMessage) -> RequestStatus {
        guard isAlive(message) else { return .interrupted }
        if let status = message.latestRequest?.status, status != .succeeded { return status }
        guard message.errorMessage == nil else { return .failed }
        return message.latestRequest?.status == .succeeded || !message.content.isEmpty || !message.attachments.isEmpty ? .succeeded : .failed
    }

    func finishGeneration(conversationID: UUID, token: UUID, statuses: [RequestStatus]) {
        guard activeGenerations[conversationID]?.token == token else { return }
        activeGenerations.removeValue(forKey: conversationID)
        activeConversationIDs.remove(conversationID)
        activeGroupSpeakers.removeValue(forKey: conversationID)
        sessionStore.finishAllSlots(in: conversationID)
        if let session = sessionStore.existingSession(for: conversationID) {
            session.isGenerating = false
            session.activeGroupSpeaker = nil
        }
        LiveActivityCoordinator.shared.end(conversationID: conversationID, outcome: GenerationOutcome(statuses: statuses, stopped: Task.isCancelled))
        updateBackgroundExecution()
    }

    func invalidateStaleRollingSummaryIfNeeded(
        in conversation: Conversation,
        branchMessages: [ChatMessage]? = nil
    ) {
        guard let summary = RollingContextSummaryStore.shared.summary(for: conversation.id) else { return }
        let active = branchMessages ?? ConversationTree.activeMessages(in: conversation)
        let latestDividerID = active.last(where: { $0.assistanceMetadata.isContextDivider })?.id
        let collapsed = eligiblePromptContext(active)
        let dropped = RollingContextSummaryStore.droppedMessages(from: collapsed, limit: conversation.contextMessageLimit)
        if !RollingContextSummaryStore.isSummaryValid(summary, dropped: dropped, latestContextDividerID: latestDividerID) {
            activeSummaryJobs.removeValue(forKey: conversation.id)
            activeSummaryTasks.removeValue(forKey: conversation.id)?.cancel()
            RollingContextSummaryStore.shared.clear(for: conversation.id)
            updateBackgroundExecution()
        }
    }

    func updateBackgroundExecution() {
        if activeGenerations.isEmpty && activeTitleTasks.isEmpty && activeSummaryTasks.isEmpty && activeFriendMemoryTasks.isEmpty {
            endBackgroundTaskIfNeeded()
        } else if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "iOSBox.LLMStreaming") { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleBackgroundTimeExpired()
                }
            }
        }
    }

    func handleBackgroundTimeExpired() {
        for generation in activeGenerations.values {
            try? generation.context.save()
            generation.task.cancel()
        }
        for titleTask in activeTitleTasks.values {
            titleTask.cancel()
        }
        activeSummaryJobs.removeAll()
        for summaryTask in activeSummaryTasks.values {
            summaryTask.cancel()
        }
        activeSummaryTasks.removeAll()
        activeFriendMemoryTokens.removeAll()
        for friendTask in activeFriendMemoryTasks.values {
            friendTask.cancel()
        }
        activeFriendMemoryTasks.removeAll()
        extractingFriendKeys.removeAll()
        endBackgroundTaskIfNeeded()
    }

    func endBackgroundTaskIfNeeded() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    static func snapshotRevision(of message: ChatMessage) -> MessageRevision {
        MessageRevision(
            content: message.content,
            reasoningContent: message.reasoningContent,
            attachments: message.attachments,
            providerID: message.providerID,
            providerName: message.providerName,
            modelID: message.modelID,
            modelDisplayName: message.modelDisplayName,
            accentHex: message.accentHex,
            promptTokens: message.promptTokens,
            completionTokens: message.completionTokens,
            cachedTokens: message.cachedTokens,
            latencyMs: message.latencyMs,
            thinkingDurationMs: message.thinkingDurationMs,
            finishReason: message.finishReason,
            isPersonaSimulation: message.assistanceMetadata.isPersonaSimulation,
            bookReply: message.assistanceMetadata.bookReply,
            personaExcerpts: message.assistanceMetadata.personaExcerpts,
            privateSpeaker: message.assistanceMetadata.privateSpeaker,
            knowledgeEvidence: message.assistanceMetadata.knowledgeEvidence,
            claimChecks: message.assistanceMetadata.claimChecks,
            createdAt: Date()
        )
    }

    func prepareMemory(
        conversation: Conversation,
        omitMemory: Bool,
        selectedIDs: Set<UUID>? = nil,
        topic: String = "",
        context: ModelContext
    ) -> (systemPrompt: String, count: Int) {
        let base = conversation.assistanceSettings.studyCheckpoint?.tutoringPrompt(base: conversation.systemPrompt)
            ?? conversation.systemPrompt
        guard conversation.assistanceSettings.usePersonalMemory, !omitMemory else {
            return (base, 0)
        }
        let scope = conversation.assistanceSettings.scopedMemoryIDs
        let allowed = PersonalMemory.allowedIDs(in: scope, selecting: selectedIDs)
        guard let prompt = try? PersonalMemory.prompt(in: context, allowedIDs: allowed, topic: topic), prompt.count > 0 else {
            return (base, 0)
        }
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let combined = trimmedBase.isEmpty ? prompt.text : (trimmedBase + "\n\n" + prompt.text)
        return (combined, prompt.count)
    }

    static func isAlive(_ model: some PersistentModel) -> Bool {
        model.modelContext != nil && !model.isDeleted
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000) + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    static let mediaTurnsToKeep = 2

    nonisolated static func promptContent(_ content: String, quotedExcerpt: String?, separator: String = "\n\n") -> String {
        PromptAssembler.promptContent(content, quotedExcerpt: quotedExcerpt, separator: separator)
    }

    func eligiblePromptContext(_ messages: [ChatMessage]) -> [ChatMessage] {
        PromptAssembler.eligiblePromptContext(messages)
    }

    func buildPromptHistory(messages: [ChatMessage], limit: Int, conversation: Conversation? = nil) -> [LLMPromptMessage] {
        PromptAssembler.buildPromptHistory(messages: messages, limit: limit, conversation: conversation)
    }

    static func textOnlyVersion(of attachment: MessageAttachment) -> MessageAttachment {
        PromptAssembler.textOnlyVersion(of: attachment)
    }

    static func makeConversationTitle(from text: String, attachments: [MessageAttachment]) -> String {
        PromptAssembler.makeConversationTitle(from: text, attachments: attachments)
    }
}

/// Used newest-first, after branch selection, exclusions and the history limit have been applied.
@MainActor
struct PromptHistoryAttachments {
    let contextLimit: Int
    let loadBinaryPayloads: Bool
    private let store: CASBlobStore
    private var laterUserMessages = 0
    private var mediaTurnsKept = 0

    init(contextLimit: Int, loadBinaryPayloads: Bool = true, store: CASBlobStore = .shared) {
        self.contextLimit = contextLimit
        self.loadBinaryPayloads = loadBinaryPayloads
        self.store = store
    }

    mutating func attachments(for message: ChatMessage) -> [MessageAttachment] {
        var attachments = message.attachments
        guard MessageAttachment.encodedPayloadSize(attachments, in: store) != nil else { return attachments }
        if attachments.contains(where: \.hasBinaryPayload) {
            let limit = AppPreferences.shared.mediaMessageLimit
            let keepOriginal = limit == 0 ? (message.role == .user && laterUserMessages == 0) : mediaTurnsKept < limit
            if keepOriginal {
                mediaTurnsKept += 1
                attachments = attachments.map(prepare)
            } else {
                attachments = attachments.map { PromptAssembler.textOnlyVersion(of: $0, from: store) }
            }
        } else {
            attachments = attachments.map(prepare)
        }

        guard message.role == .user else { return attachments }
        defer { laterUserMessages += 1 }
        guard AppPreferences.shared.excerptHistoricalDocuments, contextLimit > 0, laterUserMessages >= 2 else { return attachments }
        return attachments.map { attachment in
            guard attachment.kind == .document,
                  let text = attachment.hydratedExtractedText(from: store),
                  text.utf8.count > 8_000, text.count > 8_000 else { return attachment }
            var excerpt = attachment
            excerpt.extractedText = text.prefix(3_000) + "\n\n[… historical attachment excerpt; middle omitted …]\n\n" + text.suffix(1_000)
            excerpt.extractedTextDigest = nil
            return excerpt
        }
    }

    private func prepare(_ attachment: MessageAttachment) -> MessageAttachment {
        if loadBinaryPayloads { return attachment.hydratedForRequest(from: store) }
        var metadata = attachment
        metadata.extractedText = attachment.hydratedExtractedText(from: store)
        return metadata
    }
}
