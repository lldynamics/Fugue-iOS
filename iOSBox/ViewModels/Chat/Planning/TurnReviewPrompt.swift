import Foundation
import FugueCore
import SwiftData

/// The review uses the execution window with binary hydration disabled. Never
/// append a second copy of the original question when reviewing an older turn.
@MainActor
struct TurnReviewPrompt {
    enum Action { case send, edit, retry, continuation }

    let action: Action
    let options: GenerationOptions
    let topic: String
    let prior: [ChatMessage]
    let messages: [LLMPromptMessage]
    let tools: [LLMToolDefinition]
    let quoteCount: Int
    let knowledgeIDs: Set<UUID>

    var messageCount: Int { messages.count - (action == .continuation ? 1 : 0) }
    var attachmentCount: Int { messages.reduce(0) { $0 + $1.attachments.count } }

    static func draft(text: String, attachments: [MessageAttachment], options: GenerationOptions,
                      in chat: Conversation, replacing original: ChatMessage? = nil) throws -> Self {
        var options = options
        let prior: [ChatMessage]
        if let original {
            let active = ConversationTree.activeMessages(in: chat)
            guard let index = active.firstIndex(where: { $0.id == original.id }), original.role == .user else {
                throw AppCompliance.RequestChanged()
            }
            prior = Array(active[..<index])
            options = SendTargetPlanner.editOptions(question: original, active: active, index: index)
        } else {
            prior = TurnRetry.prior(in: chat, replyID: options.retryReplyID)
        }
        let question = ChatMessage(role: .user, content: text.trimmingCharacters(in: .whitespacesAndNewlines))
        // A preview must not import files into the attachment store or change a draft.
        if !attachments.isEmpty {
            question.attachmentsData = try JSONEncoder().encode(attachments)
            question.attachmentCount = attachments.count
        }
        var meta = AssistanceMetadata()
        meta.historySelection = options.historySelection
        if let quote = options.quotedExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty {
            meta.quotedMaterials = ChatMaterial.validated(options.quotedMaterials, text: quote)
            meta.quotedExcerpt = ChatMaterial.excerpt(quote, items: meta.quotedMaterials)
        }
        question.assistanceMetadata = meta
        return Self(action: original == nil ? .send : .edit, options: options, topic: question.content,
                    prior: prior, through: prior + [question], chat: chat)
    }

    static func reply(_ reply: ChatMessage, continuing: Bool, in chat: Conversation) throws -> Self {
        let active = ConversationTree.activeMessages(in: chat)
        guard let index = active.firstIndex(where: { $0.id == reply.id }),
              let question = PromptAssembler.originalQuestion(for: reply, in: active),
              !continuing || (!reply.assistanceMetadata.isExcludedFromContext && !reply.content.isEmpty) else {
            throw AppCompliance.RequestChanged()
        }
        let through = Array(active.prefix(index + (continuing ? 1 : 0)))
        let metadata = SendTargetPlanner.replyMetadata(for: reply, prior: through)
        let options = GenerationOptions(selectedMemoryIDs: metadata.selectedMemoryIDs,
            omitMemory: metadata.omittedMemory, omitKnowledge: metadata.omittedKnowledge,
            historySelection: question.assistanceMetadata.historySelection)
        return Self(action: continuing ? .continuation : .retry, options: options,
                    topic: PromptAssembler.bookQuestion(in: through), prior: Array(active.prefix(index - 1)),
                    through: through, chat: chat)
    }

    private init(action: Action, options: GenerationOptions, topic: String, prior: [ChatMessage],
                 through: [ChatMessage], chat: Conversation) {
        self.action = action
        self.options = options
        self.topic = topic
        self.prior = prior
        let window = PromptAssembler.promptWindow(messages: through, limit: chat.contextMessageLimit, conversation: chat)
        let history = PromptAssembler.renderHistory(window, limit: chat.contextMessageLimit, loadBinaryPayloads: false)
        messages = action == .continuation
            ? history + [LLMPromptMessage(role: .user, content: PromptAssembler.continuationCue, attachments: [])]
            : history
        quoteCount = window.reduce(0) { count, message in
            guard message.role == .user, message.assistanceMetadata.quotedExcerpt?.isEmpty == false else { return count }
            return count + (message.assistanceMetadata.quotedMaterials?.count ?? 1)
        }
        tools = TurnExecutionCoordinator.agentTools(for: chat, omitKnowledge: options.omitKnowledge,
            enabled: action != .continuation && !chat.isGroupMode && chat.assistanceSettings.enableAgentTools)
        var ids = Set(options.omitKnowledge ? [] : chat.assistanceSettings.knowledgeVolumeIDs)
        if let friend = chat.activeBookFriend { ids.insert(friend.bookID) }
        knowledgeIDs = ids
    }

    func reviewedMemories(in chat: Conversation, context: ModelContext) throws -> [ChatSendReview.MemoryItem] {
        guard !options.omitMemory, chat.assistanceSettings.usePersonalMemory else { return [] }
        let scope = PersonalMemory.allowedIDs(in: chat.assistanceSettings.scopedMemoryIDs, selecting: options.selectedMemoryIDs)
        let memories = try PersonalMemory.entries(in: context, allowedIDs: scope)
        let selected = Set(PersonalMemory.suggested(memories, allowedIDs: scope, topic: topic).map(\.id))
        return memories.map { .init(id: $0.id, content: $0.content, included: selected.contains($0.id)) }
    }
}
