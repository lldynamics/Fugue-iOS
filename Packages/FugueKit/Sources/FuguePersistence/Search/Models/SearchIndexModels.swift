import Foundation

// MARK: - Indexed Document & Query Types

public enum FTSIndexEntityType: String, Sendable {
    case conversation
    case message
    case bookChunk = "book_chunk"
}

/// Ephemeral payload passed during indexing. Body and aux texts are tokenized into the
/// contentless FTS5 index in flight and NEVER persisted in `search_meta`.
public struct FTSIndexedDocument: Sendable {
    public let docKey: String
    public let entityType: FTSIndexEntityType
    public let parentID: String
    public let itemID: String
    public let title: String
    public let subtitle: String
    public let rawBody: String
    public let rawAux: String
    public let folderTag: String?
    public let isBookmarked: Bool
    public let isOtherBranch: Bool
    public let role: String?
    public let speaker: String?
    public let chapterIndex: Int?
    public let utf16Offset: Int?
    public let createdAt: Date
    public let updatedAt: Date
    public let fingerprint: String

    public init(
        docKey: String,
        entityType: FTSIndexEntityType,
        parentID: String,
        itemID: String,
        title: String,
        subtitle: String,
        rawBody: String,
        rawAux: String,
        folderTag: String?,
        isBookmarked: Bool,
        isOtherBranch: Bool,
        role: String?,
        speaker: String?,
        chapterIndex: Int?,
        utf16Offset: Int?,
        createdAt: Date,
        updatedAt: Date,
        fingerprint: String
    ) {
        self.docKey = docKey
        self.entityType = entityType
        self.parentID = parentID
        self.itemID = itemID
        self.title = title
        self.subtitle = subtitle
        self.rawBody = rawBody
        self.rawAux = rawAux
        self.folderTag = folderTag
        self.isBookmarked = isBookmarked
        self.isOtherBranch = isOtherBranch
        self.role = role
        self.speaker = speaker
        self.chapterIndex = chapterIndex
        self.utf16Offset = utf16Offset
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.fingerprint = fingerprint
    }
}

/// Contentless hit record containing only identity, metadata, and BM25 score.
/// Callers hydrate full snippets for the Top-K winners from SwiftData / CAS.
public struct FTSHitRecord: Sendable {
    public let docKey: String
    public let entityType: FTSIndexEntityType
    public let parentID: String
    public let itemID: String
    public let title: String
    public let subtitle: String
    public let folderTag: String?
    public let isBookmarked: Bool
    public let isOtherBranch: Bool
    public let role: String?
    public let speaker: String?
    public let chapterIndex: Int?
    public let utf16Offset: Int?
    public let createdAt: Date
    public let updatedAt: Date
    public let bm25Score: Double

    public init(
        docKey: String,
        entityType: FTSIndexEntityType,
        parentID: String,
        itemID: String,
        title: String,
        subtitle: String,
        folderTag: String?,
        isBookmarked: Bool,
        isOtherBranch: Bool,
        role: String?,
        speaker: String?,
        chapterIndex: Int?,
        utf16Offset: Int?,
        createdAt: Date,
        updatedAt: Date,
        bm25Score: Double
    ) {
        self.docKey = docKey
        self.entityType = entityType
        self.parentID = parentID
        self.itemID = itemID
        self.title = title
        self.subtitle = subtitle
        self.folderTag = folderTag
        self.isBookmarked = isBookmarked
        self.isOtherBranch = isOtherBranch
        self.role = role
        self.speaker = speaker
        self.chapterIndex = chapterIndex
        self.utf16Offset = utf16Offset
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.bm25Score = bm25Score
    }
}

public struct IndexedBookVolumeSummary: Equatable, Sendable {
    public let title: String
    public let chunkCount: Int

    public init(title: String, chunkCount: Int) {
        self.title = title
        self.chunkCount = chunkCount
    }
}

public struct IndexedConversationSyncState: Sendable {
    public struct AttachmentNames: Sendable, Equatable {
        public let names: String
        public let sourceDigest: String

        public init(names: String, sourceDigest: String) {
            self.names = names
            self.sourceDigest = sourceDigest
        }
    }

    public let conversationEpochs: [String: Double]
    public let verifiedAttachmentNames: [String: AttachmentNames]
    public var messageAttachmentNames: [String: String] { verifiedAttachmentNames.mapValues(\.names) }

    public init(
        conversationEpochs: [String: Double],
        verifiedAttachmentNames: [String: AttachmentNames]
    ) {
        self.conversationEpochs = conversationEpochs
        self.verifiedAttachmentNames = verifiedAttachmentNames
    }
}

public struct RAGStoredChunk: Sendable {
    public let chunkID: String
    public let volumeID: UUID
    public let documentTitle: String
    public let sectionIndex: Int
    public let sectionTitle: String
    public let utf16Offset: Int
    public let utf16Length: Int
    public let rawText: String

    public init(
        chunkID: String,
        volumeID: UUID,
        documentTitle: String,
        sectionIndex: Int,
        sectionTitle: String,
        utf16Offset: Int,
        utf16Length: Int? = nil,
        rawText: String
    ) {
        self.chunkID = chunkID
        self.volumeID = volumeID
        self.documentTitle = documentTitle
        self.sectionIndex = sectionIndex
        self.sectionTitle = sectionTitle
        self.utf16Offset = utf16Offset
        self.utf16Length = utf16Length ?? rawText.utf16.count
        self.rawText = rawText
    }
}

public struct RAGLexicalCandidate: Sendable {
    public let chunkID: String
    public let volumeID: UUID
    public let documentTitle: String
    public let sectionIndex: Int
    public let sectionTitle: String
    public let utf16Offset: Int
    public let utf16Length: Int
    public let textHash: String
    public let bm25Rank: Double

    public init(
        chunkID: String,
        volumeID: UUID,
        documentTitle: String,
        sectionIndex: Int,
        sectionTitle: String,
        utf16Offset: Int,
        utf16Length: Int,
        textHash: String,
        bm25Rank: Double
    ) {
        self.chunkID = chunkID
        self.volumeID = volumeID
        self.documentTitle = documentTitle
        self.sectionIndex = sectionIndex
        self.sectionTitle = sectionTitle
        self.utf16Offset = utf16Offset
        self.utf16Length = utf16Length
        self.textHash = textHash
        self.bm25Rank = bm25Rank
    }
}

public struct RAGStoredVector: Sendable, Equatable {
    public let textHash: String
    public let values: [Float]

    public init(textHash: String, values: [Float]) {
        self.textHash = textHash
        self.values = values
    }
}

public struct FullTextIndexStats: Equatable, Sendable {
    public var conversationCount: Int = 0
    public var messageCount: Int = 0
    public var bookChunkCount: Int = 0
    public var ragVolumeCount: Int = 0
    public var ragChunkCount: Int = 0
    public var databaseBytes: Int64 = 0

    public init() {}
}

public enum FTSDatabaseError: LocalizedError {
    case openFailed
    case statementFailed(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed:
            return String(localized: "无法打开全文检索索引库。")
        case .statementFailed(let detail):
            return String(localized: "索引查询准备失败：\(detail)")
        case .executionFailed(let detail):
            return String(localized: "索引操作失败：\(detail)")
        }
    }
}
