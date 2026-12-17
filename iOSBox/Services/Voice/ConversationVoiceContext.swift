import Foundation
import SwiftData
import FugueCore

struct ConversationVoiceContext: Equatable {
    struct Turn: Equatable {
        let role: MessageRole
        let text: String

        var event: [String: Any] {
            ["type": "conversation.item.create", "item": [
                "type": "message", "role": role.rawValue,
                "content": [["type": role == .assistant ? "output_text" : "input_text", "text": text]]
            ]]
        }
    }

    let instructions: String
    let history: [Turn]
    let friendMemoryText: String?
    let personalMemoryCount: Int

    /// Presentation-only resume hint. Use the active branch and the same divider/exclusion rules as a new call.
    @MainActor
    static func lastSavedTranscript(in chat: Conversation) -> ChatMessage? {
        PromptAssembler.eligiblePromptContext(ConversationTree.activeMessages(in: chat)).last {
            $0.assistanceMetadata.isLiveVoiceTranscript == true &&
                ($0.role == .user || $0.role == .assistant) && !$0.isStreaming &&
                !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    @MainActor
    init(chat: Conversation, target: ResolvedModelTarget, omitMemory: Bool,
         selectedIDs: Set<UUID>?, context: ModelContext, includeFriendMemory: Bool = true,
         friendMemoryStore: FriendMemoryStore? = nil, now: Date = .now) {
        let active = ConversationTree.activeMessages(in: chat)
        let eligible = PromptAssembler.eligiblePromptContext(active)
        let memory = PromptAssembler.prepareMemory(conversation: chat, omitMemory: omitMemory,
                                                   selectedIDs: selectedIDs, topic: PromptAssembler.bookQuestion(in: eligible), context: context)
        personalMemoryCount = memory.count
        var blocks = [memory.systemPrompt]
        if AppPreferences.shared.autoRollingSummaryEnabled, chat.contextMessageLimit > 0,
           let summary = RollingContextSummaryStore.shared.summary(for: chat.id),
           RollingContextSummaryStore.isSummaryValid(summary, dropped: RollingContextSummaryStore.droppedMessages(
            from: eligible, limit: chat.contextMessageLimit),
            latestContextDividerID: active.last(where: { $0.assistanceMetadata.isContextDivider })?.id) {
            blocks.append(RollingContextSummaryStore.promptBlock(for: summary))
        }
        let english = PromptLanguageDetector.prefersEnglish(in: active)
        let subject: FriendMemorySubject?
        if let friend = chat.activeBookFriend {
            blocks.append(friend.systemInstruction(preferEnglish: english))
            subject = .bookFriend(friend)
        } else if let persona = chat.assistanceSettings.privatePersona {
            blocks.append(persona.rolePrompt)
            subject = FriendMemorySubject.from(member: persona)
        } else {
            subject = nil
        }
        let store = friendMemoryStore ?? AppEnvironment.shared.chat.jobs.friendMemoryStore
        let friendText = !omitMemory && includeFriendMemory ? subject.flatMap { store.promptBlock(for: $0, preferEnglish: english)?.text } : nil
        friendMemoryText = friendText
        if let friendText { blocks.append(friendText) }
        instructions = PromptTemplateEngine.renderChatSystemPrompt(blocks.filter { !$0.isEmpty }.joined(separator: "\n\n"), target: target, now: now)

        // Bound the recent text sent when opening the socket. Never forward attachment payloads.
        var remaining = 24_000
        var turns: [Turn] = []
        let window = PromptHistoryWindow.messages(eligible, limit: chat.contextMessageLimit, conversation: chat,
                                                  dividerID: active.last(where: { $0.assistanceMetadata.isContextDivider })?.id)
        for msg in window.reversed() where remaining > 0 {
            let content = PromptAssembler.promptContent(msg.content, quotedExcerpt: msg.role == .user ? msg.assistanceMetadata.quotedExcerpt : nil)
            guard !content.isEmpty else { continue }
            let text = String(content.suffix(remaining))
            turns.append(Turn(role: msg.role, text: text))
            remaining -= text.count
        }
        if let friend = chat.activeBookFriend {
            let metadata = BookReplyEvidence.roleMetadata(name: friend.name, title: friend.bookTitle)
            turns.append(Turn(role: .user, text: metadata))
        }
        history = turns.reversed()
    }
}

/// Keeps the original branch and item IDs even when input transcription arrives after the reply.
@MainActor
final class ConversationVoiceWriter {
    private let chat: Conversation
    private let context: ModelContext
    private let target: ResolvedModelTarget
    private let anchor: UUID
    private let selectedMemoryIDs: Set<UUID>?
    private let omitMemory: Bool
    private let firstIndex: Int
    private let searchIndexer: SearchIndexer
    private var owned: [UUID: ChatMessage] = [:]

    init(chat: Conversation, target: ResolvedModelTarget, context: ModelContext,
         selectedMemoryIDs: Set<UUID>? = nil, omitMemory: Bool = false, searchIndexer: SearchIndexer = .shared) {
        self.selectedMemoryIDs = selectedMemoryIDs
        self.omitMemory = omitMemory
        self.chat = chat
        self.target = target
        self.searchIndexer = searchIndexer
        self.context = context
        anchor = ConversationTree.currentAnchorID(in: chat) ?? ConversationTree.virtualRootID
        firstIndex = chat.nextMessageSortIndex()
    }

    func save(_ lines: [LiveVoiceLine], ending: Bool = false, changedFrom: Int = 0) throws {
        guard chat.modelContext != nil, !chat.isDeleted else { throw AppCompliance.RequestChanged() }
        // A late transcript can insert before the last checkpoint. Only reuse a
        // prefix if its immediate predecessor is already linked in this branch.
        var start = min(changedFrom, lines.count)
        while start > 0 && owned[lines[start - 1].id] == nil { start -= 1 }
        let ready = lines[start...].filter { !$0.text.isEmpty && ($0.isFinal || $0.interrupted || ending) }
        guard !ready.isEmpty else { return }
        let current = ConversationTree.currentAnchorID(in: chat)
        guard current == anchor || current.map({ owned[$0] != nil }) == true else { throw AppCompliance.RequestChanged() }
        if owned.isEmpty { ConversationTree.ensureExplicitParentLinks(in: chat) }
        let predecessor = start > 0 ? owned[lines[start - 1].id] : nil
        var parent = predecessor?.id ?? anchor
        let baseIndex = predecessor.map { $0.sortIndex + 1 } ?? firstIndex
        for (index, line) in ready.enumerated() {
            let message: ChatMessage
            if let existing = owned[line.id] {
                message = existing
            } else {
                message = ChatMessage(id: line.id, role: line.role, target: line.role == .assistant ? target : nil,
                                      createdAt: line.startedAt)
                message.assistanceMetadata.selectedMemoryIDs = selectedMemoryIDs
                message.assistanceMetadata.omittedMemory = omitMemory
                message.assistanceMetadata.isLiveVoiceTranscript = true
                message.conversation = chat
                context.insert(message)
                if !chat.messages.contains(where: { $0.id == message.id }) { chat.messages.append(message) }
                owned[line.id] = message
            }
            if message.sortIndex != baseIndex + index { message.sortIndex = baseIndex + index }
            if message.parentMessageID != parent { message.parentMessageID = parent }
            parent = message.id
            let partial = line.interrupted || !line.isFinal
            var text = line.text
            if partial {
                let marker = line.interrupted ? String(localized: "已打断") : String(localized: "转写未完成")
                text += "\n\n（" + marker + "）"
            }
            if message.content != text { message.content = text }
            if message.assistanceMetadata.isExcludedFromContext != partial {
                message.assistanceMetadata.isExcludedFromContext = partial
            }
            if line.role == .user, Conversation.isDefaultTitle(chat.title) {
                chat.title = PromptAssembler.makeConversationTitle(from: line.text, attachments: [])
            }
        }
        if chat.activeLeafMessageID != parent { chat.activeLeafMessageID = parent }
        guard context.hasChanges else { return }
        try AppEnvironment.shared.chat.mutations.saveConversationChanges(chat, context: context, searchIndexer: searchIndexer)
    }
}
