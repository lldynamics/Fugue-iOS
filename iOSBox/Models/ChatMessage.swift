import Foundation
import FugueCore
import SwiftData

@Model
final class ChatMessage {
    #Index<ChatMessage>([\.createdAt], [\.isBookmarked, \.isContextDivider, \.createdAt], [\.comparisonGroupID], [\.isStreaming],
                        [\.isBookmarked, \.isContextDivider, \.bookmarkSortDate, \.id],
                        [\.mayReferenceBook, \.createdAt])

    @Attribute(.unique) var id: UUID
    var roleRaw: String
    var content: String
    var reasoningContent: String
    /// Lightweight JSON-encoded `MessageAttachment` metadata (binary payloads & thumbnails live in `CASBlobStore`).
    @Attribute(.externalStorage) var attachmentsData: Data
    var attachmentCount: Int = 0
    var isBookmarked: Bool = false
    /// Local sort key only. The portable source of truth remains the message metadata.
    var bookmarkSortDate: Date?
    /// nil means a pre-V19 row that must still be examined for references.
    var mayReferenceBook: Bool?
    var isContextDivider: Bool = false
    var providerID: UUID?
    var providerName: String
    var modelID: String
    var modelDisplayName: String
    var accentHex: String
    var comparisonGroupID: UUID?
    var isSelectedInGroup: Bool
    var isStreaming: Bool
    var errorMessage: String?
    /// Raw `LLMFinishReason` when the reply ended abnormally (truncated / filtered). Added in schema V2.
    var finishReason: String?
    var promptTokens: Int?
    var completionTokens: Int?
    var cachedTokens: Int?
    var latencyMs: Int?
    var thinkingDurationMs: Int?
    var synthesisSourceDigest: String?
    @Attribute(.externalStorage) var assistanceMetadataData: Data?
    var parentMessageID: UUID?
    @Relationship(deleteRule: .nullify) var latestRequest: RequestRecord?
    var sortIndex: Int
    var createdAt: Date

    var conversation: Conversation?

    @Transient private var cachedAttachmentsSource: Data?
    @Transient private var cachedAttachmentsDecoded: [MessageAttachment]?
    @Transient private var cachedMetadataSource: Data?
    @Transient private var cachedMetadataDecoded: AssistanceMetadata?

    init(
        id: UUID = UUID(),
        role: MessageRole,
        content: String = "",
        reasoningContent: String = "",
        attachments: [MessageAttachment] = [],
        target: ResolvedModelTarget? = nil,
        comparisonGroupID: UUID? = nil,
        isSelectedInGroup: Bool = true,
        isStreaming: Bool = false,
        sortIndex: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.roleRaw = role.rawValue
        self.content = content
        self.reasoningContent = reasoningContent
        let externalized = attachments.map { (try? $0.externalized(into: CASBlobStore.shared)) ?? $0 }
        let encoded = externalized.isEmpty ? Data() : ((try? JSONEncoder().encode(externalized)) ?? Data())
        self.attachmentsData = encoded
        self.attachmentCount = externalized.count
        self.isBookmarked = false
        self.isContextDivider = false
        self.providerID = target?.providerID
        self.providerName = target?.providerName ?? ""
        self.modelID = target?.modelID ?? ""
        self.modelDisplayName = target?.modelDisplayName ?? ""
        self.accentHex = target?.accentHex ?? "#3F6EF6"
        self.comparisonGroupID = comparisonGroupID
        self.isSelectedInGroup = isSelectedInGroup
        self.isStreaming = isStreaming
        self.sortIndex = sortIndex
        self.createdAt = createdAt
        if !encoded.isEmpty {
            self.cachedAttachmentsSource = encoded
            self.cachedAttachmentsDecoded = externalized
        }
    }

    func applyRevision(_ chosen: MessageRevision, metadata meta: inout AssistanceMetadata) {
        meta.search = chosen.search
        meta.requestedSearchQuery = chosen.requestedSearchQuery
        meta.claimChecks = chosen.claimChecks
        meta.isPersonaSimulation = chosen.isPersonaSimulation
        meta.privateSpeaker = chosen.privateSpeaker
        meta.knowledgeEvidence = chosen.knowledgeEvidence
        meta.bookReply = chosen.bookReply
        meta.personaExcerpts = chosen.personaExcerpts
        meta.toolCalls = chosen.toolCalls ?? []
        self.content = chosen.content
        self.reasoningContent = chosen.reasoningContent
        self.attachments = chosen.attachments.map(\.withBoundedImagePayload)
        self.providerID = chosen.providerID
        self.providerName = chosen.providerName
        self.modelID = chosen.modelID
        self.modelDisplayName = chosen.modelDisplayName
        self.accentHex = chosen.accentHex
        self.promptTokens = LLMUsage.valid(chosen.promptTokens)
        self.completionTokens = LLMUsage.valid(chosen.completionTokens)
        self.cachedTokens = LLMUsage.valid(chosen.cachedTokens)
        self.latencyMs = LLMUsage.valid(chosen.latencyMs)
        self.thinkingDurationMs = LLMUsage.valid(chosen.thinkingDurationMs)
        self.finishReason = chosen.finishReason
        self.errorMessage = nil
    }

    var role: MessageRole {
        get { MessageRole(rawValue: roleRaw) ?? .user }
        set { roleRaw = newValue.rawValue }
    }

    var attachments: [MessageAttachment] {
        get {
            let raw = attachmentsData
            guard !raw.isEmpty else { return [] }
            if let cached = cachedAttachmentsDecoded, cachedAttachmentsSource == raw {
                return cached
            }
            guard let decoded = try? JSONDecoder().decode([MessageAttachment].self, from: raw) else { return [] }
            cachedAttachmentsSource = raw
            cachedAttachmentsDecoded = decoded
            return decoded
        }
        set {
            let externalized = newValue.map { (try? $0.externalized(into: CASBlobStore.shared)) ?? $0 }
            if !attachmentsData.isEmpty, cachedAttachmentsSource != attachmentsData,
               (try? JSONDecoder().decode([MessageAttachment].self, from: attachmentsData)) == nil { return }
            guard let encoded = externalized.isEmpty ? Data() : try? JSONEncoder().encode(externalized) else { return }
            attachmentsData = encoded
            attachmentCount = externalized.count
            cachedAttachmentsSource = encoded
            cachedAttachmentsDecoded = externalized
        }
    }

    var finishReasonValue: LLMFinishReason? {
        finishReason.flatMap(LLMFinishReason.init(rawValue:))
    }

    var isSynthesis: Bool {
        synthesisSourceDigest != nil
    }

    var effectiveBookmarkDate: Date {
        bookmarkSortDate ?? bookmarkDate(for: assistanceMetadata)
    }

    private func bookmarkDate(for metadata: AssistanceMetadata) -> Date {
        guard let stamp = metadata.bookmarkUpdatedTimestamp, stamp.isFinite, stamp > 0 else { return createdAt }
        return Date(timeIntervalSince1970: stamp)
    }

    func restoreMetadataBlob(_ data: Data?) {
        assistanceMetadataData = data
        updateMetadataColumns(assistanceMetadata)
    }

    private func updateMetadataColumns(_ meta: AssistanceMetadata) {
        isBookmarked = meta.isBookmarked
        isContextDivider = meta.isContextDivider
        bookmarkSortDate = meta.isBookmarked ? bookmarkDate(for: meta) : nil
        mayReferenceBook = meta.mayReferenceBook
    }

    var assistanceMetadata: AssistanceMetadata {
        get {
            guard let raw = assistanceMetadataData, !raw.isEmpty else {
                return AssistanceMetadata()
            }
            if let cached = cachedMetadataDecoded, cachedMetadataSource == raw {
                return cached
            }
            guard let decoded = try? JSONDecoder().decode(AssistanceMetadata.self, from: raw) else { return AssistanceMetadata() }
            cachedMetadataSource = raw
            cachedMetadataDecoded = decoded
            return decoded
        }
        set {
            if let raw = assistanceMetadataData, !raw.isEmpty, cachedMetadataSource != raw,
               (try? JSONDecoder().decode(AssistanceMetadata.self, from: raw)) == nil {
                FugueLog.persistence.error("Preserving unreadable message metadata")
                return
            }
            guard let encoded = try? JSONEncoder().encode(newValue) else {
                FugueLog.persistence.error("Failed to encode message metadata; preserving existing blob")
                return
            }
            assistanceMetadataData = encoded
            updateMetadataColumns(newValue)
            cachedMetadataSource = encoded
            cachedMetadataDecoded = newValue
        }
    }
}
