import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import SwiftData

// MARK: - SwiftData Write-Behind Incremental Indexer & Top-K Hydration

func deterministicFingerprint(_ parts: String...) -> String {
    var hash: UInt64 = 14_695_981_039_346_656_037
    let prime: UInt64 = 1_099_511_628_211
    for part in parts {
        for byte in part.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* prime
        }
        hash ^= 0xFF
        hash = hash &* prime
    }
    return String(hash, radix: 16)
}

struct TopHitHydrationResult: Sendable {
    struct MessagePayload: Sendable {
        let id: UUID
        let content: String
        let reasoningContent: String
        let attachmentNames: String
        let comparisonGroupID: UUID?
    }

    let conversationUpdatedAt: [UUID: Date]
    let messagesByID: [UUID: MessagePayload]
    let bookChapterTexts: [String: String] // "<volumeUUID>:<chapterIndex>" -> chapter text
}

@ModelActor
actor SearchModelDriver {
    func extractConversationDocuments(
        for chat: Conversation,
        changedActiveMessages: [ChatMessage]? = nil,
        knownTreeState: Bool? = nil,
        indexedMessageAttachmentNames: [String: FullTextSearchIndex.IndexedConversationSyncState.AttachmentNames] = [:]
    ) -> [FTSIndexedDocument] {
        var docs: [FTSIndexedDocument] = []
        let cleanTag = chat.folderTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let memberLabels = chat.groupMembers.map(\.displayLabel).joined(separator: " ")
        let convAux = [cleanTag ?? "", memberLabels].filter { !$0.isEmpty }.joined(separator: " ")
        let usesTree = knownTreeState ?? ConversationTree.usesTree(chat)
        let convFP = deterministicFingerprint(
            "\(chat.updatedAt.timeIntervalSince1970)",
            chat.title,
            convAux,
            "\(chat.messageCount)"
        )
        docs.append(FTSIndexedDocument(
            docKey: "chat:\(chat.id.uuidString)",
            entityType: .conversation,
            parentID: chat.id.uuidString,
            itemID: chat.id.uuidString,
            title: chat.title,
            subtitle: cleanTag ?? "",
            rawBody: chat.title,
            rawAux: convAux,
            folderTag: cleanTag?.isEmpty == false ? cleanTag : nil,
            isBookmarked: false,
            isOtherBranch: false,
            role: nil,
            speaker: nil,
            chapterIndex: nil,
            utf16Offset: nil,
            createdAt: chat.createdAt,
            updatedAt: chat.updatedAt,
            fingerprint: (usesTree ? "tree:" : "linear:") + convFP
        ))

        let activeIDs = usesTree && changedActiveMessages == nil ? Set(ConversationTree.activeMessages(in: chat).map(\.id)) : nil

        for msg in changedActiveMessages ?? chat.messages {
            let meta = msg.assistanceMetadataData != nil ? msg.assistanceMetadata : nil
            if msg.isContextDivider || meta?.isContextDivider == true { continue }
            let isBookmarked = msg.isBookmarked || (meta?.isBookmarked == true)
            let msgDocKey = "msg:\(msg.id.uuidString)"
            let raw = msg.attachmentsData
            let digest = raw.isEmpty ? nil : SHA256.hash(data: raw)
            let digestText = digest.map { Data($0).base64EncodedString() } ?? "-"
            let attachmentNames: String
            if let cached = indexedMessageAttachmentNames[msgDocKey], cached.sourceDigest == digestText {
                attachmentNames = cached.names
            } else {
                attachmentNames = AttachmentSearchMetadataCache.shared.joinedFileNames(for: msg.id, data: raw, digest: digest)
            }
            let speaker = msg.role == .user
                ? String(localized: "提问")
                : ArenaSynthesis.visibleSpeakerName(for: msg)
            let aux = "\(msg.reasoningContent)\u{001F}\(attachmentNames)"
            let isOther = activeIDs?.contains(msg.id) == false
            let msgFP = deterministicFingerprint(
                msg.content,
                aux,
                "\(isBookmarked):\(isOther)",
                speaker,
                cleanTag ?? ""
            )

            docs.append(FTSIndexedDocument(
                docKey: msgDocKey,
                entityType: .message,
                parentID: chat.id.uuidString,
                itemID: msg.id.uuidString,
                title: attachmentNames,
                subtitle: speaker,
                rawBody: msg.content,
                rawAux: aux,
                folderTag: cleanTag?.isEmpty == false ? cleanTag : nil,
                isBookmarked: isBookmarked,
                isOtherBranch: isOther,
                role: msg.roleRaw,
                speaker: speaker,
                chapterIndex: nil,
                utf16Offset: nil,
                createdAt: msg.createdAt,
                updatedAt: msg.createdAt,
                fingerprint: "\(digestText):\(msgFP)"
            ))
        }
        return docs
    }

    func extractAndIndexConversation(id: UUID, into index: FullTextSearchIndex) async throws {
        guard modelContainer.schema.entities.contains(where: { $0.name == "Conversation" }) else { return }
        var fetch = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == id })
        fetch.fetchLimit = 1
        guard let chat = try modelContext.fetch(fetch).first else {
            try await index.removeIndexedConversation(id)
            return
        }
        let docs = extractConversationDocuments(for: chat)
        try await index.syncSingleConversation(conversationID: id, documents: docs)
    }

    /// Fast path for ordinary linear appends. Branch changes still reconcile the whole conversation.
    func indexChangedMessages(_ ids: Set<UUID>, conversationID: UUID, into index: FullTextSearchIndex) async throws {
        var query = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == conversationID })
        query.fetchLimit = 1
        guard let chat = try modelContext.fetch(query).first else {
            try await index.removeIndexedConversation(conversationID)
            return
        }
        let keys = Array(ids)
        let messages = keys.isEmpty ? [] : try modelContext.fetch(
            FetchDescriptor<ChatMessage>(predicate: #Predicate { keys.contains($0.id) })
        ).filter { $0.conversation?.id == conversationID }
        let knownTree = try await index.indexedConversationUsesTree(conversationID)
        let usesTree = chat.activeLeafMessageID != nil || messages.contains { $0.parentMessageID != nil }
            || (knownTree ?? ConversationTree.usesTree(chat))
        if !ids.isEmpty, usesTree {
            try await extractAndIndexConversation(id: conversationID, into: index)
            return
        }
        let documents = extractConversationDocuments(for: chat, changedActiveMessages: messages, knownTreeState: usesTree)
        let indexedIDs = Set(documents.filter { $0.entityType == .message }.compactMap { UUID(uuidString: $0.itemID) })
        try await index.updateConversationDocuments(documents, removingMessageIDs: ids.subtracting(indexedIDs))
    }

    func extractAndIndexBook(id: UUID, into index: FullTextSearchIndex, store: CASBlobStore = .shared) async throws {
        guard modelContainer.schema.entities.contains(where: { $0.name == "BookVolume" }) else { return }
        var fetch = FetchDescriptor<BookVolume>(predicate: #Predicate { $0.id == id })
        fetch.fetchLimit = 1
        guard let book = try modelContext.fetch(fetch).first else {
            try await index.removeIndexedBook(id)
            return
        }
        try await index.indexBookVolume(
            volumeID: book.id,
            title: book.title,
            importedAt: book.importedAt,
            manifest: book.chapterManifest, store: store
        )
    }

    func fullSync(
        into index: FullTextSearchIndex,
        includeConversations: Bool,
        includeBooks: Bool,
        bookStore: CASBlobStore = .shared
    ) async throws {
        try Task.checkCancellation()
        if includeConversations && modelContainer.schema.entities.contains(where: { $0.name == "Conversation" }) {
            let syncState = try await index.indexedConversationSyncState()
            let chats = try modelContext.fetch(
                FetchDescriptor<Conversation>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
            )
            var convDocs: [FTSIndexedDocument] = []
            var msgDocs: [FTSIndexedDocument] = []
            for chat in chats {
                try Task.checkCancellation()
                let docs = extractConversationDocuments(
                    for: chat,
                    indexedMessageAttachmentNames: syncState.verifiedAttachmentNames
                )
                for doc in docs {
                    if doc.entityType == .conversation {
                        convDocs.append(doc)
                    } else {
                        msgDocs.append(doc)
                    }
                }
            }
            try await index.syncDocuments(entityType: .conversation, documents: convDocs)
            try await index.syncDocuments(entityType: .message, documents: msgDocs)
        }

        if includeBooks && modelContainer.schema.entities.contains(where: { $0.name == "BookVolume" }) {
            let indexedBooks = try await index.indexedBookVolumeSummaries()
            let volumes = try modelContext.fetch(
                FetchDescriptor<BookVolume>(sortBy: [SortDescriptor(\.importedAt, order: .reverse)])
            )
            let currentIDs = Set(volumes.map { $0.id.uuidString })
            for vol in volumes {
                try Task.checkCancellation()
                try await index.indexBookVolume(volumeID: vol.id, title: vol.title, importedAt: vol.importedAt,
                                                manifest: vol.chapterManifest, store: bookStore)
            }
            for key in indexedBooks.keys where !currentIDs.contains(key) {
                if let id = UUID(uuidString: key) { try await index.removeIndexedBook(id) }
            }
        }
    }

    func hydrateTopHits(
        conversationIDs: [UUID],
        messageIDs: [UUID],
        bookChapters: [(volumeID: UUID, chapterIndex: Int)],
        bookStore: CASBlobStore = .shared
    ) throws -> TopHitHydrationResult {
        var convUpdatedAt: [UUID: Date] = [:]
        if !conversationIDs.isEmpty && modelContainer.schema.entities.contains(where: { $0.name == "Conversation" }) {
            let uniqueConvIDs = Array(Set(conversationIDs))
            let chats = try modelContext.fetch(
                FetchDescriptor<Conversation>(predicate: #Predicate { uniqueConvIDs.contains($0.id) })
            )
            for chat in chats {
                convUpdatedAt[chat.id] = chat.updatedAt
            }
        }

        var messagesByID: [UUID: TopHitHydrationResult.MessagePayload] = [:]
        if !messageIDs.isEmpty && modelContainer.schema.entities.contains(where: { $0.name == "ChatMessage" }) {
            let uniqueMsgIDs = Array(Set(messageIDs))
            let messages = try modelContext.fetch(
                FetchDescriptor<ChatMessage>(predicate: #Predicate { uniqueMsgIDs.contains($0.id) })
            )
            for msg in messages {
                let attachmentNames = AttachmentSearchMetadataCache.shared.joinedFileNames(
                    for: msg.id,
                    data: msg.attachmentsData
                )
                messagesByID[msg.id] = TopHitHydrationResult.MessagePayload(
                    id: msg.id,
                    content: msg.content,
                    reasoningContent: msg.reasoningContent,
                    attachmentNames: attachmentNames,
                    comparisonGroupID: msg.comparisonGroupID
                )
            }
        }

        var chapterTexts: [String: String] = [:]
        if !bookChapters.isEmpty && modelContainer.schema.entities.contains(where: { $0.name == "BookVolume" }) {
            let uniqueVolIDs = Array(Set(bookChapters.map(\.volumeID)))
            let volumes = try modelContext.fetch(
                FetchDescriptor<BookVolume>(predicate: #Predicate { uniqueVolIDs.contains($0.id) })
            )
            let byID = Dictionary(uniqueKeysWithValues: volumes.map { ($0.id, $0) })
            for pair in bookChapters {
                let key = "\(pair.volumeID.uuidString):\(pair.chapterIndex)"
                guard chapterTexts[key] == nil, let vol = byID[pair.volumeID],
                      let text = vol.chapterText(at: pair.chapterIndex, from: bookStore) else {
                    continue
                }
                chapterTexts[key] = text
            }
        }

        return TopHitHydrationResult(
            conversationUpdatedAt: convUpdatedAt,
            messagesByID: messagesByID,
            bookChapterTexts: chapterTexts
        )
    }
}

/// Event-driven write-behind coordinator keeping the Contentless-Delete FTS5 index fresh
/// without keystroke-time full-database scans.
actor SearchIndexer {
    static let bootstrapStateKey = "bootstrapped_v4"
    static let shared = SearchIndexer()

    private let coalescer = SearchIndexerCoalescer(debounceDuration: .milliseconds(200))
    private let index: FullTextSearchIndex
    private var container: ModelContainer?
    private var needsRepair = false
    private var handlerConfigured = false

    init(index: FullTextSearchIndex = .shared) {
        self.index = index
    }

    func attach(container: ModelContainer) async {
        self.container = container
        guard !handlerConfigured else { return }
        handlerConfigured = true
        let targetIndex = self.index
        await coalescer.setHandler { [weak self] batch in
            await self?.process(batch: batch, index: targetIndex)
        }
    }

    nonisolated func markConversationDirty(_ id: UUID, in container: ModelContainer? = nil) {
        Task {
            if let container {
                await self.attach(container: container)
            }
            await self.coalescer.markConversationDirty(id)
        }
    }

    nonisolated func markMessagesChanged(_ ids: Set<UUID>, conversationID: UUID, in container: ModelContainer) {
        Task {
            await self.attach(container: container)
            await self.coalescer.markMessagesChanged(ids, conversationID: conversationID)
        }
    }

    nonisolated func markConversationRemoved(_ id: UUID) {
        Task {
            await self.coalescer.markConversationRemoved(id)
        }
    }

    nonisolated func markBookDirty(_ id: UUID, in container: ModelContainer? = nil) {
        Task {
            if let container {
                await self.attach(container: container)
            }
            await self.coalescer.markBookDirty(id)
        }
    }

    nonisolated func markBookRemoved(_ id: UUID) {
        Task {
            await self.coalescer.markBookRemoved(id)
        }
    }

    nonisolated func scheduleRebuild(in container: ModelContainer) {
        Task {
            await self.attach(container: container)
            await self.coalescer.scheduleFullRebuild()
        }
    }

    func flushNow(in container: ModelContainer) async {
        await attach(container: container)
        await coalescer.flushNow()
    }

    func ensureReadyForSearch(
        in container: ModelContainer,
        index overrideIndex: FullTextSearchIndex
    ) async throws {
        await attach(container: container)
        await coalescer.flushNow()
        let isInMemory = container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        if isInMemory {
            // In-memory unit test containers often insert/mutate SwiftData objects directly without going
            // through write-behind events, whereas persistent containers use write-behind incremental sync.
            let driver = SearchModelDriver(modelContainer: container)
            try await driver.fullSync(into: overrideIndex, includeConversations: true, includeBooks: true)
            return
        }
        let state = await overrideIndex.stateValue(forKey: Self.bootstrapStateKey)
        if needsRepair || state != "1" {
            let driver = SearchModelDriver(modelContainer: container)
            if needsRepair { try await overrideIndex.resetGlobalSearchTables() }
            try await driver.fullSync(into: overrideIndex, includeConversations: true, includeBooks: true)
            try await overrideIndex.setStateValue("1", forKey: Self.bootstrapStateKey)
            needsRepair = false
        }
    }

    func process(batch: SearchIndexerBatch, index: FullTextSearchIndex) async {
        guard let container else { return }
        let driver = SearchModelDriver(modelContainer: container)
        do {
            if batch.fullRebuild || needsRepair {
                try await index.setStateValue("0", forKey: Self.bootstrapStateKey)
                try await index.resetGlobalSearchTables()
                try await driver.fullSync(into: index, includeConversations: true, includeBooks: true)
                try await index.setStateValue("1", forKey: Self.bootstrapStateKey)
                needsRepair = false
                return
            }
            for id in batch.removedConversations { try await index.removeIndexedConversation(id) }
            for id in batch.removedBooks { try await index.removeIndexedBook(id) }
            for id in batch.dirtyConversations { try await driver.extractAndIndexConversation(id: id, into: index) }
            for (conversationID, ids) in batch.changedMessages {
                try await driver.indexChangedMessages(ids, conversationID: conversationID, into: index)
            }
            for id in batch.dirtyBooks { try await driver.extractAndIndexBook(id: id, into: index) }
        } catch {
            needsRepair = true
            try? await index.setStateValue("0", forKey: Self.bootstrapStateKey)
        }
    }
}
