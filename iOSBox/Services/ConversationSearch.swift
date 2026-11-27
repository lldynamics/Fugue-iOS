import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import SwiftData

// MARK: - Search Scope & Result Models

enum GlobalSearchScope: String, CaseIterable, Identifiable, Sendable {
    case all
    case conversations
    case books

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return String(localized: "全部")
        case .conversations: return String(localized: "对话")
        case .books: return String(localized: "书架")
        }
    }
}

struct MessageSearchFocus: Equatable {
    let messageID: UUID
    let groupID: UUID?
    // A second tap on the same result must reopen its tab even if the user switched cards.
    let requestID = UUID()
    var anchorID: String { groupID.map { "group-\($0.uuidString)" } ?? messageID.uuidString }
}

struct ConversationSearchResult: Identifiable, Sendable {
    enum MatchedField: String, Sendable {
        case content
        case reasoning
        case attachment

        var badgeLabel: String? {
            switch self {
            case .content: return nil
            case .reasoning: return String(localized: "思考过程")
            case .attachment: return String(localized: "附件")
            }
        }
    }

    struct Hit: Identifiable, Sendable {
        let id: UUID
        let createdAt: Date
        let groupID: UUID?
        let excerpt: SearchExcerpt
        let speaker: String
        let isOtherBranch: Bool
        let matchedField: MatchedField

        init(
            id: UUID,
            createdAt: Date,
            groupID: UUID?,
            excerpt: SearchExcerpt,
            speaker: String,
            isOtherBranch: Bool,
            matchedField: MatchedField = .content
        ) {
            self.id = id
            self.createdAt = createdAt
            self.groupID = groupID
            self.excerpt = excerpt
            self.speaker = speaker
            self.isOtherBranch = isOtherBranch
            self.matchedField = matchedField
        }
    }

    let id: UUID
    let matchesDetails: Bool
    let hits: [Hit]

    init(id: UUID, matchesDetails: Bool, hits: [Hit]) {
        self.id = id
        self.matchesDetails = matchesDetails
        self.hits = hits
    }

    init?(conversation: Conversation, query: String, includeReasoning: Bool = true) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        id = conversation.id
        let detailBlob = ([conversation.title, conversation.folderTag ?? ""] + conversation.groupMembers.map(\.displayLabel))
            .joined(separator: " ")
        matchesDetails = SearchTokenizer.matchesAllTerms(in: detailBlob, query: query)

        var matches: [(ChatMessage, SearchExcerpt, MatchedField)] = []
        for message in conversation.messages {
            if Task.isCancelled { return nil }
            guard !message.isContextDivider && !message.assistanceMetadata.isContextDivider else { continue }
            if let excerpt = SearchExcerpt(in: message.content, query: query) {
                matches.append((message, excerpt, .content))
            } else if includeReasoning, let excerpt = SearchExcerpt(in: message.reasoningContent, query: query) {
                matches.append((message, excerpt, .reasoning))
            } else {
                let attachmentNames = AttachmentSearchMetadataCache.shared.joinedFileNames(
                    for: message.id,
                    data: message.attachmentsData
                )
                if let excerpt = SearchExcerpt(in: attachmentNames, query: query) {
                    matches.append((message, excerpt, .attachment))
                } else if includeReasoning {
                    let combined = [message.content, message.reasoningContent, attachmentNames].joined(separator: "\n")
                    if SearchTokenizer.matchesAllTerms(in: combined, query: query),
                       let excerpt = SearchExcerpt.fallbackSnippet(in: message.content.isEmpty ? message.reasoningContent : message.content, query: query) {
                        matches.append((message, excerpt, message.content.isEmpty ? .reasoning : .content))
                    }
                }
            }
        }
        guard matchesDetails || !matches.isEmpty else { return nil }
        let activeIDs = !matches.isEmpty && ConversationTree.usesTree(conversation)
            ? Set(ConversationTree.activeMessages(in: conversation).map(\.id)) : nil
        hits = matches.sorted {
            if $0.0.createdAt != $1.0.createdAt { return $0.0.createdAt > $1.0.createdAt }
            return $0.0.sortIndex > $1.0.sortIndex
        }.map { message, excerpt, field in
            let speaker = message.role == .user ? String(localized: "提问")
                : ArenaSynthesis.visibleSpeakerName(for: message)
            return Hit(
                id: message.id,
                createdAt: message.createdAt,
                groupID: message.comparisonGroupID,
                excerpt: excerpt,
                speaker: speaker,
                isOtherBranch: activeIDs?.contains(message.id) == false,
                matchedField: field
            )
        }
    }
}

struct BookSearchHit: Identifiable, Hashable, Sendable {
    let id: String
    let volumeID: UUID
    let bookTitle: String
    let sectionTitle: String
    let chapterIndex: Int
    let citation: ReadingCitation?
    let excerpt: SearchExcerpt

    static func == (lhs: BookSearchHit, rhs: BookSearchHit) -> Bool {
        lhs.id == rhs.id && lhs.volumeID == rhs.volumeID && lhs.chapterIndex == rhs.chapterIndex
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(volumeID)
        hasher.combine(chapterIndex)
    }
}

struct GlobalSearchResults: Sendable {
    var conversations: [ConversationSearchResult] = []
    var books: [BookSearchHit] = []

    var isEmpty: Bool {
        conversations.isEmpty && books.isEmpty
    }

    var totalCount: Int {
        conversations.count + books.count
    }
}

struct HistorySearchQuery: Equatable, Sendable {
    var text: String
    var tag: String?
    var bookmarkedChatsOnly = false
    var scope: GlobalSearchScope = .all
    var includeReasoning: Bool = true
}

// MARK: - Lightweight Attachment Metadata Cache

final class AttachmentSearchMetadataCache: @unchecked Sendable {
    static let shared = AttachmentSearchMetadataCache()

    private struct Entry {
        let byteCount: Int
        let edgeDigest: UInt64
        let fileNames: [String]
        let joinedNames: String
    }

    private struct FileNameProbe: Decodable {
        let fileName: String
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    private let maxEntries = 4_096

    func fileNames(for messageID: UUID, data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        let count = data.count
        let digest = Self.computeEdgeDigest(data)
        if let hit = lock.withLock({ entries[messageID] }),
           hit.byteCount == count,
           hit.edgeDigest == digest {
            return hit.fileNames
        }

        let names: [String] = autoreleasepool {
            guard let parsed = try? JSONDecoder().decode([FileNameProbe].self, from: data),
                  !parsed.isEmpty else {
                return []
            }
            return parsed.map(\.fileName)
        }
        let joined = names.joined(separator: " ")
        lock.withLock {
            if entries.count >= maxEntries {
                entries.removeAll(keepingCapacity: true)
            }
            entries[messageID] = Entry(
                byteCount: count,
                edgeDigest: digest,
                fileNames: names,
                joinedNames: joined
            )
        }
        return names
    }

    func joinedFileNames(for messageID: UUID, data: Data) -> String {
        guard !data.isEmpty else { return "" }
        let count = data.count
        let digest = Self.computeEdgeDigest(data)
        if let hit = lock.withLock({ entries[messageID] }),
           hit.byteCount == count,
           hit.edgeDigest == digest {
            return hit.joinedNames
        }
        return fileNames(for: messageID, data: data).joined(separator: " ")
    }

    private static func computeEdgeDigest(_ data: Data) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        let prime: UInt64 = 1_099_511_628_211
        let headCount = min(data.count, 256)
        for byte in data.prefix(headCount) {
            hash ^= UInt64(byte)
            hash = hash &* prime
        }
        if data.count > 256 {
            let tailCount = min(data.count - 256, 256)
            for byte in data.suffix(tailCount) {
                hash ^= UInt64(byte)
                hash = hash &* prime
            }
        }
        return hash
    }
}
