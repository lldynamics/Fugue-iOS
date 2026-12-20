import Foundation
import FugueCore
import SwiftData

/// Pure helper assembling prompt history windows, memory prompts, quoted excerpts,
/// media downgrades, book questions, and default chat titles.
@MainActor
enum PromptAssembler {
    nonisolated static let mediaTurnsToKeep = 2
    private struct MemoryAuthorizationStamp: Equatable {
        let snapshot: PersonalMemory.Snapshot
        let epoch: UInt64
    }

    nonisolated static func promptContent(_ content: String, quotedExcerpt: String?, separator: String = "\n\n") -> String {
        guard let quote = quotedExcerpt, !quote.isEmpty else { return content }
        let quotedBlock = "> " + quote.replacingOccurrences(of: "\n", with: "\n> ")
        return content.isEmpty ? quotedBlock : quotedBlock + separator + content
    }

    /// Resolve before filtering history. Old linear conversations have no stored parent,
    /// so only the adjacent user turn is a safe source for their replies.
    static func originalQuestion(for reply: ChatMessage, in active: [ChatMessage]) -> ChatMessage? {
        guard reply.role == .assistant, let index = active.firstIndex(where: { $0.id == reply.id }),
              let question = active[..<index].last, question.role == .user,
              !question.assistanceMetadata.isExcludedFromContext, !question.assistanceMetadata.isContextDivider,
              reply.assistanceMetadata.originalQuestionID.map({ $0 == question.id }) ?? true,
              reply.parentMessageID.map({ $0 == question.id }) ?? true else { return nil }
        return question
    }

    static func bookQuestion(in messages: [ChatMessage]) -> String {
        guard let question = messages.last(where: { $0.role == .user && !$0.assistanceMetadata.isExcludedFromContext }) else {
            return ""
        }
        return promptContent(question.content, quotedExcerpt: question.assistanceMetadata.quotedExcerpt)
    }

    static func eligiblePromptContext(_ messages: [ChatMessage]) -> [ChatMessage] {
        eligiblePromptContext(messages, lastDividerIndex: messages.lastIndex(where: { $0.assistanceMetadata.isContextDivider }))
    }

    private static func eligiblePromptContext(_ messages: [ChatMessage], lastDividerIndex: Int?) -> [ChatMessage] {
        let afterDivider = lastDividerIndex.map { messages[messages.index(after: $0)...] } ?? messages[...]
        var groups: [UUID: [ChatMessage]] = [:]
        for msg in afterDivider {
            if let gid = msg.comparisonGroupID { groups[gid, default: []].append(msg) }
        }
        var lazyAllGroups: [UUID: [ChatMessage]]?
        func synthesisCandidates(for gid: UUID) -> [ChatMessage] {
            guard lastDividerIndex != nil else { return groups[gid] ?? [] }
            if lazyAllGroups == nil {
                var map: [UUID: [ChatMessage]] = [:]
                for msg in messages {
                    if let id = msg.comparisonGroupID { map[id, default: []].append(msg) }
                }
                lazyAllGroups = map
            }
            return lazyAllGroups?[gid] ?? []
        }

        var collapsed: [ChatMessage] = []
        var processedGroups = Set<UUID>()
        for msg in afterDivider {
            if msg.role == .system || msg.assistanceMetadata.isExcludedFromContext { continue }
            if let gid = msg.comparisonGroupID {
                guard processedGroups.insert(gid).inserted else { continue }
                let candidates = (groups[gid] ?? []).filter { candidate in
                    guard candidate.role != .system,
                          !candidate.assistanceMetadata.isExcludedFromContext,
                          (!candidate.content.isEmpty || !candidate.attachments.isEmpty) else { return false }
                    return candidate.isSynthesis ? ArenaSynthesis.isCurrent(candidate, in: synthesisCandidates(for: gid)) : true
                }
                if let winner = candidates.first(where: \.isSelectedInGroup) ?? candidates.first {
                    collapsed.append(winner)
                }
            } else if msg.role != .assistant || !msg.content.isEmpty || !msg.attachments.isEmpty {
                collapsed.append(msg)
            }
        }
        return collapsed
    }

    static let continuationCue = "Continue writing directly from the exact point where your previous message stopped. Do not repeat any text already written or add introductory remarks."

    static func buildPromptHistory(
        messages: [ChatMessage], limit: Int, conversation: Conversation? = nil, loadBinaryPayloads: Bool = true,
        draftCost: Int? = nil
    ) -> [LLMPromptMessage] {
        let rows = promptWindow(messages: messages, limit: limit, conversation: conversation, draftCost: draftCost)
        return renderHistory(rows, limit: limit, loadBinaryPayloads: loadBinaryPayloads)
    }

    static func promptWindow(messages: [ChatMessage], limit: Int, conversation: Conversation?, draftCost: Int? = nil) -> ArraySlice<ChatMessage> {
        let dividerIndex = messages.lastIndex(where: { $0.assistanceMetadata.isContextDivider })
        let collapsed = eligiblePromptContext(messages, lastDividerIndex: dividerIndex)
        let selection = collapsed.last(where: { $0.role == .user })?.assistanceMetadata.historySelection
        let candidates = selection.map { $0.apply(to: collapsed[...]) } ?? collapsed
        return PromptHistoryWindow.messages(
            candidates, limit: limit, conversation: conversation,
            dividerID: dividerIndex.map { messages[$0].id }, draftCost: draftCost,
            allowRollingBatch: selection == nil
        )
    }

    static func renderHistory(_ sliced: ArraySlice<ChatMessage>, limit: Int, loadBinaryPayloads: Bool) -> [LLMPromptMessage] {
        var attachmentWindow = PromptHistoryAttachments(contextLimit: limit, loadBinaryPayloads: loadBinaryPayloads)
        var history: [LLMPromptMessage] = []
        history.reserveCapacity(sliced.count)
        for msg in sliced.reversed() {
            let attachments = attachmentWindow.attachments(for: msg)
            let effectiveContent = promptContent(msg.content, quotedExcerpt: msg.role == .user ? msg.assistanceMetadata.quotedExcerpt : nil)
            history.append(LLMPromptMessage(role: msg.role, content: effectiveContent, attachments: attachments))
        }
        return history.reversed()
    }

    static func prepareMemory(
        conversation: Conversation, omitMemory: Bool, selectedIDs: Set<UUID>? = nil, topic: String = "", context: ModelContext
    ) -> (systemPrompt: String, count: Int) {
        let settings = conversation.assistanceSettings
        let base = settings.studyCheckpoint?.tutoringPrompt(base: conversation.systemPrompt) ?? conversation.systemPrompt
        guard settings.usePersonalMemory, !omitMemory else { return (base, 0) }
        let allowed = PersonalMemory.allowedIDs(in: settings.scopedMemoryIDs, selecting: selectedIDs)
        guard let prompt = try? PersonalMemory.prompt(in: context, allowedIDs: allowed, topic: topic), prompt.count > 0 else {
            return (base, 0)
        }
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmedBase.isEmpty ? prompt.text : (trimmedBase + "\n\n" + prompt.text), prompt.count)
    }

    static func memoryValidator(
        conversation: Conversation, omitMemory: Bool, selectedIDs: Set<UUID>?, topic: String,
        expected: (systemPrompt: String, count: Int), context: ModelContext
    ) -> @MainActor @Sendable () throws -> Void {
        let epoch = conversation.memoryAuthorizationEpoch
        let usesMemory = !omitMemory && conversation.assistanceSettings.usePersonalMemory
        let allowed = PersonalMemory.allowedIDs(in: conversation.assistanceSettings.scopedMemoryIDs, selecting: selectedIDs)
        let versions = usesMemory ? (try? PersonalMemory.entries(in: context, allowedIDs: allowed, topic: topic)
            .map { MemoryAuthorizationStamp(snapshot: $0.snapshot, epoch: $0.authorizationEpoch) }) : []
        return { [weak conversation] in
            guard let conversation, ChatExecutionUtilities.isAlive(conversation),
                  conversation.memoryAuthorizationEpoch == epoch, let versions else { throw AppCompliance.RequestChanged() }
            let current = prepareMemory(conversation: conversation, omitMemory: omitMemory, selectedIDs: selectedIDs,
                                        topic: topic, context: context)
            let currentVersions = usesMemory ? try PersonalMemory.entries(in: context, allowedIDs: allowed, topic: topic)
                .map { MemoryAuthorizationStamp(snapshot: $0.snapshot, epoch: $0.authorizationEpoch) } : []
            guard current.systemPrompt == expected.systemPrompt, current.count == expected.count,
                  currentVersions == versions else {
                throw AppCompliance.RequestChanged()
            }
        }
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
        var downgradeToText = false
        if attachments.contains(where: \.hasBinaryPayload) {
            let limit = AppPreferences.shared.mediaMessageLimit
            let keepOriginal = limit == 0 ? (message.role == .user && laterUserMessages == 0) : mediaTurnsKept < limit
            if keepOriginal { mediaTurnsKept += 1 } else { downgradeToText = true }
        }
        attachments = downgradeToText
            ? attachments.map { PromptAssembler.textOnlyVersion(of: $0, from: store) }
            : attachments.map(prepare)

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
