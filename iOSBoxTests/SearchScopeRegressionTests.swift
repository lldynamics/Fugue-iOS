import SwiftData
import XCTest
@testable import iOSBox
import FugueCore
import FuguePersistence

@MainActor
final class SearchScopeRegressionTests: XCTestCase {
    func testProjectScopePrecedesMessageAndBookLimitsAndEmptyScopeIsEmpty() async throws {
        let index = SearchIndexRuntime(databaseURL: nil)
        let chat = UUID(), book = UUID()
        for (type, parent, count) in [(FTSIndexEntityType.message, chat, 125), (.bookChunk, book, 35)] {
            let rows = (0..<count).map { position -> FTSIndexedDocument in
                let key = "\(type.rawValue)-\(position)"
                let date = Date(timeIntervalSince1970: Double(position))
                return .init(docKey: key, entityType: type, parentID: (position == 0 ? parent : UUID()).uuidString,
                             itemID: UUID().uuidString, title: "", subtitle: "", rawBody: "needle", rawAux: "",
                             folderTag: nil, isBookmarked: false, isOtherBranch: false, role: nil, speaker: nil,
                             chapterIndex: type == .bookChunk ? 0 : nil, utf16Offset: nil,
                             createdAt: date, updatedAt: date, fingerprint: key)
            }
            try await index.syncDocuments(entityType: type, documents: rows)
        }
        let global = try await index.historyHits(query: "needle", folderTag: nil, bookmarkedChatsOnly: false,
                                                 includeReasoning: false, conversations: true, books: true)
        XCTAssertEqual(global.messages.count, 120)
        XCTAssertEqual(global.books.count, 30)
        XCTAssertFalse(global.messages.contains { $0.parentID == chat.uuidString })
        XCTAssertFalse(global.books.contains { $0.parentID == book.uuidString })
        var members = Set((0..<1_200).map { _ in UUID() })
        members.insert(chat)
        let scoped = try await index.historyHits(query: "needle", folderTag: nil, bookmarkedChatsOnly: false,
                                                 includeReasoning: false, conversations: true, books: true,
                                                 conversationIDs: members, bookIDs: [book])
        XCTAssertEqual(scoped.messages.map(\.parentID), [chat.uuidString])
        XCTAssertEqual(scoped.books.map(\.parentID), [book.uuidString])
        let empty = try await index.historyHits(query: "needle", folderTag: nil, bookmarkedChatsOnly: false,
                                                includeReasoning: false, conversations: true, books: true,
                                                conversationIDs: [], bookIDs: [])
        XCTAssertTrue(empty.messages.isEmpty && empty.books.isEmpty)
    }

    func testIdenticalDocumentExcerptsRemainSelectableUntilExplicitCollapse() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let db = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let project = ChatProject(name: "Current", bookIDs: [UUID()])
        let chat = Conversation()
        chat.assistanceSettings.project = project
        db.mainContext.insert(chat)
        let body = String(repeating: "common header ", count: 300) + "needle"
        let docs = ["One", "Two"].map { WorkDocument(title: $0, body: body, projectID: project.id) }
        for doc in docs + [WorkDocument(title: "Other", body: body, projectID: UUID())] {
            try doc.save(replacing: nil, in: db.mainContext)
        }
        try db.mainContext.save()
        let snapshot = try await KnowledgeSearchProjection.load(in: db, projectID: project.id, keyword: "needle", related: [])
        XCTAssertEqual(snapshot.conversationIDs, [chat.id])
        XCTAssertEqual(snapshot.bookIDs, Set(project.bookIDs))
        let rows = KnowledgeMatch.unique(snapshot.local + snapshot.local)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.map(\.id)), Set(docs.map { KnowledgeMatch.Source.document($0.id) }))
        XCTAssertTrue(rows.allSatisfy { $0.item.text.contains("needle") })
        XCTAssertEqual(KnowledgeMatch.unique(rows, collapse: true).count, 1)
        let missing = try await KnowledgeSearchProjection.load(in: db, projectID: UUID(), keyword: "needle", related: [])
        XCTAssertEqual(missing.conversationIDs, [])
        XCTAssertEqual(missing.bookIDs, [])
        XCTAssertTrue(missing.local.isEmpty)
    }

    func testSavedHitsIncludeTheMatchingTailAndKeepAttachmentOnlyOriginsWithoutFakeQuotes() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let db = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let chat = Conversation(title: "Samples")
        db.mainContext.insert(chat)
        let body = String(repeating: "🧭 chapter ", count: 400) + "needlefound"
        let long = ChatMessage(role: .assistant, content: body)
        let attachment = ChatMessage(role: .user, content: " ")
        attachment.attachments = [.init(kind: .document, fileName: "needlefound.pdf", mimeType: "application/pdf", byteSize: 80)]
        for message in [long, attachment] {
            message.conversation = chat
            message.assistanceMetadata.isBookmarked = true
            db.mainContext.insert(message)
        }
        let note = ReadingAnnotation.Snapshot(id: UUID(), volumeID: UUID(), bookTitle: "Reading", chapterTitle: "First",
            chapterIndex: 0, utf16Offset: 0, excerpt: "An excerpt", note: body, updatedAt: .now)
        db.mainContext.insert(ReadingAnnotation(note))
        try db.mainContext.save()
        let snapshot = try await KnowledgeSearchProjection.load(in: db, projectID: nil, keyword: "needlefound", related: [])
        let found = KnowledgeMatch.unique(snapshot.local)
        XCTAssertEqual(found.count, 3)
        for id in ["chat-\(long.id)", "note-\(note.id)"] {
            let hit = try XCTUnwrap(found.first { $0.id == .saved(id) })
            XCTAssertTrue(hit.item.text.contains("needlefound"))
            XCTAssertLessThanOrEqual(hit.item.text.count, 1200)
            XCTAssertNotNil(hit.item.origin)
        }
        let file = try XCTUnwrap(found.first { $0.id == .saved("chat-\(attachment.id)") })
        XCTAssertEqual(file.fileNames, ["needlefound.pdf"])
        XCTAssertEqual(file.item.origin, .message(conversationID: chat.id, messageID: attachment.id))
        XCTAssertNil(ChatMaterial.composed([file.item]))
        XCTAssertTrue(file.isFileMatchOnly)

        let filename = try XCTUnwrap(SearchExcerpt(in: "needlefound.pdf", query: "needlefound"))
        let hit = ConversationSearchResult.Hit(id: attachment.id, createdAt: .now, groupID: nil, excerpt: filename,
                                               speaker: "Me", isOtherBranch: false, matchedField: .attachment)
        let conversations = try await snapshot.messages([.init(id: chat.id, matchesDetails: false, hits: [hit])], in: db)
        XCTAssertTrue(try XCTUnwrap(conversations.first).isFileMatchOnly)
        XCTAssertNil(ChatMaterial.composed(conversations.map(\.item)))
        XCTAssertEqual(KnowledgeMatch.unique(conversations + [file], collapse: true).count, 2)
    }

    func testRemovedProjectDoesNotExposeOrphanedDocumentInScopedResults() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let db = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let id = UUID()
        let doc = WorkDocument(title: "Sample", body: "orphaned", projectID: id)
        try doc.save(replacing: nil, in: db.mainContext)
        try db.mainContext.save()
        let scoped = try await KnowledgeSearchProjection.load(in: db, projectID: id, keyword: "orphaned", related: [])
        XCTAssertTrue(scoped.local.isEmpty)
        let all = try await KnowledgeSearchProjection.load(in: db, projectID: nil, keyword: "orphaned", related: [])
        XCTAssertEqual(all.local.map(\.id), [.document(doc.id)])
    }

    func testSparseTreeWithoutActiveLeafReconcilesTheOtherBranchOnPartialUpdate() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let context = container.mainContext
        let chat = Conversation()
        context.insert(chat)
        func add(_ text: String, sort: Int, parent: UUID?) -> ChatMessage {
            let message = ChatMessage(role: .user, content: text, sortIndex: sort, createdAt: Date(timeIntervalSince1970: Double(sort)))
            message.parentMessageID = parent
            message.conversation = chat
            context.insert(message)
            return message
        }
        let root = add("root", sort: 1, parent: ConversationTree.virtualRootID)
        _ = add("orchid", sort: 2, parent: root.id)
        _ = add("violet", sort: 3, parent: root.id)
        try context.save()
        let index = SearchIndexRuntime(databaseURL: nil)
        let driver = SearchModelDriver(modelContainer: container)
        try await driver.extractAndIndexConversation(id: chat.id, into: index)
        let original = try await index.search(query: "violet", entityTypes: [.message])
        XCTAssertEqual(original.first?.isOtherBranch, false)
        // An unlinked newer root becomes the implicit active leaf; old branch flags also change.
        let latest = add("tulip", sort: 4, parent: nil)
        try context.save()
        XCTAssertNil(chat.activeLeafMessageID)
        let refreshed = SearchModelDriver(modelContainer: container)
        try await refreshed.indexChangedMessages([latest.id], conversationID: chat.id, into: index)
        let previous = try await index.search(query: "violet", entityTypes: [.message])
        let newest = try await index.search(query: "tulip", entityTypes: [.message])
        XCTAssertEqual(previous.first?.isOtherBranch, true)
        XCTAssertEqual(newest.first?.isOtherBranch, false)
    }

    func testRebuildAcrossMessageAndChapterPagesRetainsBranchesAndPrunesDeletedRows() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let context = container.mainContext
        let chat = Conversation(title: "Forest")
        context.insert(chat)
        let root = ChatMessage(role: .user, content: "root", createdAt: Date(timeIntervalSince1970: 0))
        root.conversation = chat
        context.insert(root)
        var leaf: ChatMessage?
        for n in 1...135 {
            let node = ChatMessage(role: .user, content: n == 2 ? "inactive" : "branch", createdAt: Date(timeIntervalSince1970: Double(n)))
            node.parentMessageID = root.id
            node.conversation = chat
            context.insert(node)
            leaf = node
        }
        chat.activeLeafMessageID = leaf?.id
        let chapters = (0..<17).map { BookChapter(title: "Chapter \($0)", text: "lilac \($0)") }
        let directory = try TestStoreDirectory.make()
        let store = CASBlobStore(rootDirectory: directory.appendingPathComponent("cas"))
        let manifest = try BookChapterCASHelper.shardChapters(chapters, into: store)
        context.insert(BookVolume(id: UUID(), title: "Garden", chapterManifest: manifest))
        try context.save()
        let index = SearchIndexRuntime(databaseURL: nil)
        let search = ConversationHistorySearch(index: index, bookStore: store)
        let first = try await search.rebuildIndex(in: container)
        XCTAssertEqual(first.messageCount, 136)
        XCTAssertEqual(first.bookChunkCount, 17)
        let branch = try await index.search(query: "inactive", entityTypes: [.message])
        XCTAssertEqual(branch.first?.isOtherBranch, true)
        let active = try await index.search(query: "root", entityTypes: [.message])
        XCTAssertEqual(active.first?.isOtherBranch, false)
        context.delete(chat)
        try context.save()
        let driver = SearchModelDriver(modelContainer: container)
        try await driver.fullSync(into: index, includeConversations: true, includeBooks: false)
        let remaining = await index.stats()
        XCTAssertEqual(remaining.messageCount, 0)
        XCTAssertEqual(remaining.bookChunkCount, 17)
    }

    func testFullSyncRevalidatesRenamedAndRemovedAttachmentNames() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let chat = Conversation()
        let context = container.mainContext
        context.insert(chat)
        let original = MessageAttachment(kind: .document, fileName: "orchid.txt", mimeType: "text/plain", byteSize: 0)
        let message = ChatMessage(role: .user, content: "A note", attachments: [original])
        message.conversation = chat
        context.insert(message)
        let index = SearchIndexRuntime(databaseURL: nil)
        func refresh() async throws {
            try context.save()
            try await SearchModelDriver(modelContainer: container).fullSync(into: index, includeConversations: true, includeBooks: false)
        }
        try await refresh()
        let first = try await index.search(query: "orchid", entityTypes: [.message])
        XCTAssertEqual(first.first?.itemID, message.id.uuidString)
        var renamed = original
        renamed.fileName = "violet.txt" // Same UTF-8 length
        message.attachments = [renamed]
        try await refresh()
        let stale = try await index.search(query: "orchid", entityTypes: [.message])
        let updated = try await index.search(query: "violet", entityTypes: [.message])
        XCTAssertTrue(stale.isEmpty)
        XCTAssertEqual(updated.first?.itemID, message.id.uuidString)
        message.attachments = []
        try await refresh()
        let removed = try await index.search(query: "violet", entityTypes: [.message])
        XCTAssertTrue(removed.isEmpty)
    }

    func testMissingBookChapterDoesNotBlockSearchAndIsIndexedAfterRestore() async throws {
        let directory = try TestStoreDirectory.make()
        let store = CASBlobStore(rootDirectory: directory.appendingPathComponent("cas"))
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let config = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("models.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        let context = container.mainContext
        let chat = Conversation(title: "orchid conversation")
        context.insert(chat)
        let healthy = try BookChapterCASHelper.shardChapters([BookChapter(title: "One", text: "healthy meadow")], into: store)
        let readableBook = BookVolume(id: UUID(), title: "Guide", chapterManifest: healthy)
        context.insert(readableBook)
        let restoredText = "recovered sunflower"
        let bytes = Data(restoredText.utf8)
        let unavailable = BookChapterMeta(index: 1, title: "Two", byteSize: bytes.count, utf16Length: restoredText.utf16.count,
                                          blobDigest: CASBlobStore.sha256Hex(of: bytes), previewSnippet: "")
        let partialBook = BookVolume(id: UUID(), title: "Journal", chapterManifest: healthy + [unavailable])
        context.insert(partialBook)
        try context.save()
        let indexURL = directory.appendingPathComponent("fts.sqlite")
        let index = SearchIndexRuntime(databaseURL: indexURL)
        try await index.indexBookVolume(volumeID: partialBook.id, title: partialBook.title, importedAt: partialBook.importedAt,
                                        chapters: [BookChapter(title: "One", text: "healthy meadow"), BookChapter(title: "Two", text: "outdated saffron")])
        let search = ConversationHistorySearch(index: index, bookStore: store)
        let chats = try await search.searchAll(for: HistorySearchQuery(text: "orchid", scope: .conversations), in: container)
        XCTAssertEqual(chats.conversations.map(\.id), [chat.id])
        let books = try await search.searchAll(for: HistorySearchQuery(text: "meadow", scope: .books), in: container)
        XCTAssertEqual(Set(books.books.map(\.volumeID)), [readableBook.id, partialBook.id])
        let stale = try await index.search(query: "saffron", entityTypes: [.bookChunk])
        XCTAssertTrue(stale.isEmpty)
        let path = try store.fileURL(forDigest: unavailable.blobDigest)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 120, count: bytes.count).write(to: path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: path.path)
        let corrupt = try await search.searchAll(for: HistorySearchQuery(text: "sunflower", scope: .books), in: container)
        XCTAssertTrue(corrupt.books.isEmpty)
        let unchanged = try await index.booksWithAvailableMissingChapters(in: store)
        XCTAssertTrue(unchanged.isEmpty)
        try store.restoreData(bytes, digest: unavailable.blobDigest)
        let restarted = ConversationHistorySearch(index: SearchIndexRuntime(databaseURL: indexURL), bookStore: store)
        let recovered = try await restarted.searchAll(for: HistorySearchQuery(text: "sunflower", scope: .books), in: container)
        XCTAssertEqual(recovered.books.map(\.volumeID), [partialBook.id])
        XCTAssertEqual(recovered.books.first?.chapterIndex, 1)
        let missing = try await index.booksWithAvailableMissingChapters(in: store)
        XCTAssertTrue(missing.isEmpty)
    }

    func testBooksOnlySearchWorksInAStoreWithoutAConversationEntity() async throws {
        let schema = Schema([BookVolume.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let book = try BookLibrary.store(PreparedBook(BookManuscript(title: "Guide", chapters: [
            BookChapter(title: "Chapter", text: "Searchable passage")
        ])), in: container.mainContext)
        let search = ConversationHistorySearch(index: SearchIndexRuntime(databaseURL: nil))
        let found = try await search.searchAll(for: HistorySearchQuery(text: "Searchable", scope: .books), in: container)
        XCTAssertEqual(found.books.map(\.volumeID), [book.id])
        XCTAssertTrue(found.conversations.isEmpty)
    }

    func testFullSyncReplacesEqualLengthBookChapterContent() async throws {
        let schema = Schema([BookVolume.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let book = try BookLibrary.store(PreparedBook(BookManuscript(title: "Fruit", chapters: [
            BookChapter(title: "One", text: "apple")
        ])), in: container.mainContext)
        let index = SearchIndexRuntime(databaseURL: nil)
        let driver = SearchModelDriver(modelContainer: container)
        try await driver.fullSync(into: index, includeConversations: false, includeBooks: true)
        let initial = try await index.search(query: "apple", entityTypes: [.bookChunk])
        XCTAssertEqual(initial.count, 1)
        try book.setChapters([BookChapter(title: "One", text: "grape")])
        try container.mainContext.save()
        let refreshed = SearchModelDriver(modelContainer: container)
        try await refreshed.fullSync(into: index, includeConversations: false, includeBooks: true)
        let old = try await index.search(query: "apple", entityTypes: [.bookChunk])
        let new = try await index.search(query: "grape", entityTypes: [.bookChunk])
        XCTAssertTrue(old.isEmpty)
        XCTAssertEqual(new.count, 1)
    }

    func testBookmarkFilterRunsBeforeTitleAndMessageLimits() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let context = container.mainContext
        let older = Date(timeIntervalSince1970: 1_000)
        let saved = Conversation(title: "Needle")
        saved.createdAt = older
        saved.updatedAt = older
        context.insert(saved)
        let match = ChatMessage(role: .user, content: "Needle", sortIndex: 0, createdAt: older)
        let bookmark = ChatMessage(role: .user, content: "Another message", sortIndex: 1, createdAt: older)
        bookmark.assistanceMetadata.isBookmarked = true
        for message in [match, bookmark] {
            context.insert(message)
            message.conversation = saved
        }
        for index in 0..<81 {
            let chat = Conversation(title: "Needle")
            context.insert(chat)
            for offset in 0..<3 {
                let message = ChatMessage(role: .user, content: "Needle", sortIndex: offset)
                context.insert(message)
                message.conversation = chat
            }
            chat.updatedAt = Date(timeIntervalSince1970: Double(10_000 + index))
        }
        try context.save()
        let search = ConversationHistorySearch(index: SearchIndexRuntime(databaseURL: nil))
        let query = HistorySearchQuery(text: "Needle", bookmarkedChatsOnly: true)
        let results = try await search.results(for: query, in: container)
        XCTAssertEqual(results.map(\.id), [saved.id])
        XCTAssertEqual(results.first?.matchesDetails, true)
        XCTAssertEqual(results.first?.hits.map(\.id), [match.id])
        bookmark.assistanceMetadata.isBookmarked = false
        try context.save()
        let removed = try await search.results(for: query, in: container)
        XCTAssertTrue(removed.isEmpty)
    }
}
