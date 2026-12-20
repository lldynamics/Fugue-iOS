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
        knownTreeState: Bool? = nil
    ) -> [FTSIndexedDocument] {
        let usesTree = knownTreeState ?? ConversationTree.usesTree(chat)
        let activeIDs = usesTree && changedActiveMessages == nil ? Set(ConversationTree.activeMessages(in: chat).map(\.id)) : nil
        let tag = chat.folderTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        return [conversationDocument(for: chat, usesTree: usesTree)] + (changedActiveMessages ?? chat.messages).compactMap { message in
            messageDocument(for: message, chatID: chat.id, cleanTag: tag, isOther: activeIDs?.contains(message.id) == false,
                            cached: nil)
        }
    }

    private func conversationDocument(for chat: Conversation, usesTree: Bool) -> FTSIndexedDocument {
        let cleanTag = chat.folderTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let memberLabels = chat.groupMembers.map(\.displayLabel).joined(separator: " ")
        let convAux = [cleanTag ?? "", memberLabels].filter { !$0.isEmpty }.joined(separator: " ")
        let convFP = deterministicFingerprint(
            "\(chat.updatedAt.timeIntervalSince1970)",
            chat.title,
            convAux,
            "\(chat.messageCount)"
        )
        return FTSIndexedDocument(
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
        )
    }

    private func messageDocument(
        for msg: ChatMessage, chatID: UUID, cleanTag: String?, isOther: Bool,
        cached: IndexedConversationSyncState.AttachmentNames?
    ) -> FTSIndexedDocument? {
        let meta = msg.assistanceMetadataData != nil ? msg.assistanceMetadata : nil
        if msg.isContextDivider || meta?.isContextDivider == true { return nil }
        let isBookmarked = msg.isBookmarked || (meta?.isBookmarked == true)
        let msgDocKey = "msg:\(msg.id.uuidString)"
        let raw = msg.attachmentsData
        let digest = raw.isEmpty ? nil : SHA256.hash(data: raw)
        let digestText = digest.map { Data($0).base64EncodedString() } ?? "-"
        let attachmentNames: String
        if let cached, cached.sourceDigest == digestText {
            attachmentNames = cached.names
        } else {
            attachmentNames = AttachmentSearchMetadataCache.shared.joinedFileNames(for: msg.id, data: raw, digest: digest)
        }
        let speaker = msg.role == .user
            ? String(localized: "提问")
            : ArenaSynthesis.visibleSpeakerName(for: msg)
        let aux = "\(msg.reasoningContent)\u{001F}\(attachmentNames)"
        let msgFP = deterministicFingerprint(
            msg.content,
            aux,
            "\(isBookmarked):\(isOther)",
            speaker,
            cleanTag ?? ""
        )

        return FTSIndexedDocument(
            docKey: msgDocKey,
            entityType: .message,
            parentID: chatID.uuidString,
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
        )
    }

    func extractAndIndexConversation(id: UUID, into index: SearchIndexRuntime) async throws {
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
    func indexChangedMessages(_ ids: Set<UUID>, conversationID: UUID, into index: SearchIndexRuntime) async throws {
        var query = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == conversationID })
        query.fetchLimit = 1
        guard let chat = try modelContext.fetch(query).first else {
            try await index.removeIndexedConversation(conversationID)
            return
        }
        let messages = try fetchBatches(Array(ids)) { keys in
            FetchDescriptor<ChatMessage>(predicate: #Predicate { keys.contains($0.id) })
        }.filter { $0.conversation?.id == conversationID }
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

    func extractAndIndexBook(id: UUID, into index: SearchIndexRuntime, store: CASBlobStore = .shared) async throws {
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
            manifest: book.chapterManifest,
            store: store
        )
    }

    func fullSync(
        into index: SearchIndexRuntime,
        includeConversations: Bool,
        includeBooks: Bool,
        bookStore: CASBlobStore = .shared,
        force: Bool = false,
        readyKey: String? = nil
    ) async throws {
        let entities = modelContainer.schema.entities.map(\.name)
        let chats = includeConversations && entities.contains("Conversation")
        let books = includeBooks && entities.contains("BookVolume")
        try await index.rebuildGlobalIndex(conversations: chats, books: books, force: force, readyKey: readyKey) { generation in
            // A retried pass must see SwiftData changes committed since the first one.
            let reader = SearchModelDriver(modelContainer: self.modelContainer)
            if chats { try await reader.stageConversations(into: index, generation: generation) }
            if books { try await reader.stageBooks(into: index, generation: generation, store: bookStore) }
        }
    }

    private func stageConversations(into index: SearchIndexRuntime, generation: UUID) async throws {
        var chats = FetchDescriptor<Conversation>()
        chats.includePendingChanges = false
        for chat in try modelContext.fetch(chats, batchSize: 16) {
            try Task.checkCancellation()
            let id = chat.id
            var hasParent = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.conversation?.id == id && $0.parentMessageID != nil })
            hasParent.fetchLimit = 1
            hasParent.includePendingChanges = false
            let usesTree = try chat.activeLeafMessageID != nil || !modelContext.fetchIdentifiers(hasParent).isEmpty
            var messages = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.conversation?.id == id })
            messages.includePendingChanges = false
            let activeIDs: Set<UUID>?
            if usesTree {
                var topology = messages
                topology.sortBy = [SortDescriptor(\.createdAt), SortDescriptor(\.sortIndex)]
                topology.propertiesToFetch = [\.id, \.parentMessageID, \.comparisonGroupID, \.createdAt, \.sortIndex]
                let topologyContext = ModelContext(modelContainer)
                activeIDs = try withExtendedLifetime(topologyContext) {
                    let nodes = try topologyContext.fetch(topology)
                    return Set(ConversationTree.activeMessages(sorted: nodes, usesTree: true, leafID: chat.activeLeafMessageID).map(\.id))
                }
            } else {
                activeIDs = nil
            }
            let tag = chat.folderTag?.trimmingCharacters(in: .whitespacesAndNewlines)
            try await index.stageDocuments([conversationDocument(for: chat, usesTree: usesTree)], in: generation)
            let batchSize = 64
            let rows = try modelContext.fetch(messages, batchSize: batchSize)
            for start in stride(from: 0, to: rows.count, by: batchSize) {
                try Task.checkCancellation()
                let page = rows[start..<min(start + batchSize, rows.count)]
                let keys = page.compactMap { $0.attachmentsData.isEmpty ? nil : "msg:\($0.id.uuidString)" }
                let names = try await index.indexedAttachmentNames(for: keys)
                let documents = page.compactMap { message in
                    messageDocument(for: message, chatID: id, cleanTag: tag, isOther: activeIDs?.contains(message.id) == false,
                                    cached: names["msg:\(message.id.uuidString)"])
                }
                try await index.stageDocuments(documents, in: generation)
            }
        }
    }

    private func stageBooks(into index: SearchIndexRuntime, generation: UUID, store: CASBlobStore) async throws {
        var books = FetchDescriptor<BookVolume>()
        books.includePendingChanges = false
        for book in try modelContext.fetch(books, batchSize: 8) {
            try Task.checkCancellation()
            let chapters = book.chapterManifest
            var missing = Set<String>()
            for start in stride(from: 0, to: chapters.count, by: 8) {
                let batch = chapters[start..<min(start + 8, chapters.count)]
                missing.formUnion(try await index.stageBookChapters(volumeID: book.id, title: book.title, importedAt: book.importedAt,
                                                                 chapters: batch, store: store, in: generation))
            }
            try await index.finishStagedBook(book.id, missing: missing, in: generation)
        }
    }

    private func fetchBatches<Row: PersistentModel>(_ ids: [UUID], descriptor: ([UUID]) -> FetchDescriptor<Row>) throws -> [Row] {
        var result = [Row]()
        for start in stride(from: 0, to: ids.count, by: 256) {
            try Task.checkCancellation()
            let batch = Array(ids[start..<min(start + 256, ids.count)])
            result.append(contentsOf: try modelContext.fetch(descriptor(batch)))
        }
        return result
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
            let chats = try fetchBatches(uniqueConvIDs) { keys in
                FetchDescriptor<Conversation>(predicate: #Predicate { keys.contains($0.id) })
            }
            for chat in chats {
                convUpdatedAt[chat.id] = chat.updatedAt
            }
        }

        var messagesByID: [UUID: TopHitHydrationResult.MessagePayload] = [:]
        if !messageIDs.isEmpty && modelContainer.schema.entities.contains(where: { $0.name == "ChatMessage" }) {
            let uniqueMsgIDs = Array(Set(messageIDs))
            let messages = try fetchBatches(uniqueMsgIDs) { keys in
                FetchDescriptor<ChatMessage>(predicate: #Predicate { keys.contains($0.id) })
            }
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
            let volumes = try fetchBatches(uniqueVolIDs) { keys in
                FetchDescriptor<BookVolume>(predicate: #Predicate { keys.contains($0.id) })
            }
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
