import Foundation
import FugueCore
import SwiftData

/// Pure helper assembling prompt history windows, memory prompts, quoted excerpts,
/// media downgrades, book questions, and default chat titles.
@MainActor
enum PromptAssembler {
    nonisolated static let mediaTurnsToKeep = 2

    nonisolated static func promptContent(_ content: String, quotedExcerpt: String?, separator: String = "\n\n") -> String {
        guard let quote = quotedExcerpt, !quote.isEmpty else { return content }
        let quotedBlock = "> " + quote.replacingOccurrences(of: "\n", with: "\n> ")
        return content.isEmpty ? quotedBlock : quotedBlock + separator + content
    }

    static func bookQuestion(in messages: [ChatMessage]) -> String {
        guard let question = messages.last(where: { $0.role == .user && !$0.assistanceMetadata.isExcludedFromContext }) else {
            return ""
        }
        return promptContent(question.content, quotedExcerpt: question.assistanceMetadata.quotedExcerpt)
    }

    static func eligiblePromptContext(_ messages: [ChatMessage]) -> [ChatMessage] {
        let afterDivider: ArraySlice<ChatMessage>
        if let lastDividerIdx = messages.lastIndex(where: { $0.assistanceMetadata.isContextDivider }) {
            afterDivider = messages[messages.index(after: lastDividerIdx)...]
        } else {
            afterDivider = messages[...]
        }

        var collapsed: [ChatMessage] = []
        var processedGroups = Set<UUID>()
        let groups = Dictionary(grouping: afterDivider.filter { $0.comparisonGroupID != nil }, by: \.comparisonGroupID)
        let synthesisSources = Dictionary(grouping: messages.filter { $0.comparisonGroupID != nil }, by: \.comparisonGroupID)

        for msg in afterDivider {
            if msg.role == .system || msg.assistanceMetadata.isExcludedFromContext {
                continue
            }
            if let gid = msg.comparisonGroupID {
                guard !processedGroups.contains(gid) else { continue }
                processedGroups.insert(gid)
                let candidates = (groups[gid] ?? []).filter { candidate in
                    guard candidate.role != .system,
                          !candidate.assistanceMetadata.isExcludedFromContext,
                          (!candidate.content.isEmpty || !candidate.attachments.isEmpty) else { return false }
                    if candidate.isSynthesis {
                        return ArenaSynthesis.isCurrent(candidate, in: synthesisSources[gid] ?? [])
                    }
                    return true
                }
                if let winner = candidates.first(where: \.isSelectedInGroup) ?? candidates.first {
                    collapsed.append(winner)
                }
            } else {
                if msg.role == .assistant && msg.content.isEmpty && msg.attachments.isEmpty {
                    continue
                }
                collapsed.append(msg)
            }
        }
        return collapsed
    }

    static func buildPromptHistory(
        messages: [ChatMessage],
        limit: Int,
        conversation: Conversation? = nil,
        loadBinaryPayloads: Bool = true
    ) -> [LLMPromptMessage] {
        let collapsed = eligiblePromptContext(messages)
        let sliced = PromptHistoryWindow.messages(
            collapsed,
            limit: limit,
            conversation: conversation,
            dividerID: messages.last(where: { $0.assistanceMetadata.isContextDivider })?.id
        )

        var attachmentWindow = PromptHistoryAttachments(contextLimit: limit, loadBinaryPayloads: loadBinaryPayloads)
        var history: [LLMPromptMessage] = []
        for msg in sliced.reversed() {
            let attachments = attachmentWindow.attachments(for: msg)
            let effectiveContent = promptContent(
                msg.content,
                quotedExcerpt: msg.role == .user ? msg.assistanceMetadata.quotedExcerpt : nil
            )
            history.append(LLMPromptMessage(role: msg.role, content: effectiveContent, attachments: attachments))
        }
        return history.reversed()
    }

    static func prepareMemory(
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

    static func textOnlyVersion(of attachment: MessageAttachment, from store: CASBlobStore = .shared) -> MessageAttachment {
        var copy = attachment
        copy.dataBase64 = nil
        copy.blobDigest = nil
        copy.thumbnailDigest = nil
        if attachment.kind == .image {
            copy.kind = .document
            copy.extractedText = nil
            copy.extractedTextDigest = nil
        } else if copy.extractedText == nil, let digest = copy.extractedTextDigest {
            copy.extractedText = store.loadText(forDigest: digest)
            copy.extractedTextDigest = nil
        }
        return copy
    }

    static func makeConversationTitle(from text: String, attachments: [MessageAttachment]) -> String {
        let oneLine = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !oneLine.isEmpty {
            return oneLine.count > 22 ? String(oneLine.prefix(22)) + "…" : oneLine
        }
        if let first = attachments.first {
            return first.kind == .image ? String(localized: "识图：\(first.fileName)") : String(localized: "文档：\(first.fileName)")
        }
        return Conversation.defaultTitle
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
