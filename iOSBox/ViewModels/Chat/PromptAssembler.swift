import Foundation
import FugueCore

/// Pure helper assembling prompt history windows, quoted excerpts, media downgrades, and default chat titles.
@MainActor
enum PromptAssembler {
    nonisolated static func promptContent(_ content: String, quotedExcerpt: String?, separator: String = "\n\n") -> String {
        guard let quote = quotedExcerpt, !quote.isEmpty else { return content }
        let quotedBlock = "> " + quote.replacingOccurrences(of: "\n", with: "\n> ")
        return content.isEmpty ? quotedBlock : quotedBlock + separator + content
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

    static func buildPromptHistory(messages: [ChatMessage], limit: Int, conversation: Conversation? = nil,
                                   loadBinaryPayloads: Bool = true) -> [LLMPromptMessage] {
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
