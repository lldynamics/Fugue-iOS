import Foundation

/// Only the composed, bounded text goes to the selected model. Origins stay local.
struct ChatMaterial: Codable, Equatable, Hashable, Sendable {
    static let maximum = 8
    let text: String
    let origin: QuoteOrigin?

    init(text: String, origin: QuoteOrigin?) {
        self.text = ChatQuote.excerpt(text)
        self.origin = origin
    }

    static func composed(_ items: [Self]) -> String? {
        guard !items.isEmpty, items.count <= maximum,
              items.allSatisfy({ !$0.text.isEmpty && $0.text.count <= ChatQuote.limit }) else { return nil }
        if items.count == 1 { return items[0].text }
        return items.enumerated().map { index, item in
            "[\(index + 1)] " + item.text
        }.joined(separator: "\n\n")
    }

    static func validated(_ items: [Self]?, text: String?) -> [Self]? {
        guard let items, items.count > 1, let text, composed(items)?.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return items
    }

    static func excerpt(_ text: String, items: [Self]?) -> String {
        validated(items, text: text) == nil ? ChatQuote.excerpt(text) : text
    }

    enum Failure: LocalizedError {
        case limit, changed
        var errorDescription: String? {
            switch self {
            case .limit: String(localized: "一次最多组合 8 条资料，请先移除部分引用。")
            case .changed: String(localized: "内容已变更，请重新选择资料。")
            }
        }
    }
}

extension ChatDraftState {
    var materials: [ChatMaterial] {
        if let quotedMaterials { return quotedMaterials }
        return quotedText.map { [.init(text: $0, origin: quoteOrigin)] } ?? []
    }

    func replaceMaterials(_ items: [ChatMaterial], previewRange: NSRange? = nil) throws {
        guard isLoaded, !isDeleted else { throw ChatMaterial.Failure.changed }
        let text = ChatMaterial.composed(items)
        guard items.isEmpty || text != nil else { throw ChatMaterial.Failure.limit }
        let before = (quotedText, quoteOrigin, quotedMaterials, quotePreviewRange)
        quotedText = text
        quoteOrigin = items.count == 1 ? items.first?.origin : nil
        if items.count == 1 {
            quotePreviewRange = previewRange ?? (text == before.0 && quoteOrigin == before.1 ? before.3 : nil)
        }
        quotedMaterials = items.count > 1 ? items : nil
        save()
        if let persistenceError {
            (quotedText, quoteOrigin, quotedMaterials, quotePreviewRange) = before
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                          userInfo: [NSLocalizedDescriptionKey: persistenceError])
        }
    }

    func addReplyQuote(_ text: String, origin: QuoteOrigin?) {
        do {
            try appendMaterial(.init(text: text, origin: origin))
            if text.trimmingCharacters(in: .whitespacesAndNewlines).count > ChatQuote.limit {
                attachmentError = String(localized: "引用已截取前 1600 个字符。完整内容请查看原消息。")
            }
        } catch { attachmentError = error.localizedDescription }
    }

    func appendMaterial(_ item: ChatMaterial) throws {
        guard !materials.contains(item) else { return }
        try replaceMaterials(materials + [item])
    }
}

/// A failed preflight is retained as an alternate branch when its draft is sent
/// again. Never replace a later turn or an answer that has since been generated.
@MainActor
enum TurnRetry {
    static func question(in active: [ChatMessage], replyID: UUID?) -> ChatMessage? {
        guard let replyID, let last = active.last, last.id == replyID, last.role == .assistant,
              !last.isStreaming, last.errorMessage != nil, last.content.isEmpty, last.attachments.isEmpty,
              let question = PromptAssembler.originalQuestion(for: last, in: active) else { return nil }
        return question
    }

    static func prior(in chat: Conversation, replyID: UUID?) -> [ChatMessage] {
        let active = ConversationTree.activeMessages(in: chat)
        guard question(in: active, replyID: replyID) != nil else { return active }
        return Array(active.dropLast(2))
    }
}

/// A per-turn choice. Later questions use the conversation defaults again.
enum TurnHistorySelection: Codable, Equatable, Sendable {
    case recent
    case question
    case selected(Set<UUID>)

    // Preserve the synthesized Codable shape, including the unlabeled associated
    // value, while giving identical selections stable archive bytes.
    private enum SelectionKey: String, CodingKey { case recent, question, selected, _0 }

    func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: SelectionKey.self)
        switch self {
        case .recent: _ = root.nestedContainer(keyedBy: SelectionKey.self, forKey: .recent)
        case .question: _ = root.nestedContainer(keyedBy: SelectionKey.self, forKey: .question)
        case .selected(let ids):
            var payload = root.nestedContainer(keyedBy: SelectionKey.self, forKey: .selected)
            try payload.encode(ids.sorted(), forKey: ._0)
        }
    }

    @MainActor
    func apply(to available: ArraySlice<ChatMessage>) -> [ChatMessage] {
        guard let index = available.lastIndex(where: { $0.role == .user }) else { return [] }
        let earlier = available[..<index]
        let tail = available[index...]
        switch self {
        case .question: return Array(tail)
        case .recent: return Array(earlier.suffix(6)) + tail
        case .selected(let ids): return earlier.filter { ids.contains($0.id) } + tail
        }
    }
}
