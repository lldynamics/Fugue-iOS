import SwiftData
import XCTest
@testable import iOSBox
import FugueCore

@MainActor
final class SavedLibraryTests: XCTestCase {
    func testLibraryOverviewMatchesFullSnapshotAndOnlyShowsThreeValidRows() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let chat = Conversation(title: "Examples")
        context.insert(chat)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<15 {
            let row = ChatMessage(role: .assistant, content: index >= 12 ? "" : "Item \(index)",
                                  createdAt: start.addingTimeInterval(Double(index)))
            row.conversation = chat
            var meta = AssistanceMetadata()
            meta.isBookmarked = true
            if index == 0 { meta.bookmarkUpdatedTimestamp = start.timeIntervalSince1970 + 20 }
            row.assistanceMetadata = meta
            context.insert(row)
        }
        for index in 0..<4 {
            context.insert(ReadingAnnotation(.init(id: UUID(), volumeID: UUID(), bookTitle: "Notes", chapterTitle: "N",
                chapterIndex: 0, utf16Offset: 0, excerpt: "Text \(index)", note: "",
                updatedAt: start.addingTimeInterval(8.5 + Double(index)))))
        }
        try context.save()
        let phone = try await LibraryOverview.load(container: container, includePreview: false, date: start)
        XCTAssertNil(phone.preview)
        XCTAssertEqual(phone.noteCount, 4)
        XCTAssertEqual(phone.bookmarkCount, 15)
        let pad = try await LibraryOverview.load(container: container, includePreview: true, date: start)
        let full = try await SavedLibrarySnapshot.load(container: container)
        XCTAssertEqual(full.items.count, 16)
        XCTAssertEqual(pad.daily, phone.daily)
        XCTAssertNotNil(pad.daily)
        XCTAssertEqual(pad.preview?.items, Array(full.items.prefix(3)))
        XCTAssertEqual(pad.preview?.items.map(\.text), ["Item 0", "Text 3", "Item 11"])
        let first = try XCTUnwrap(chat.messages.first { $0.content == "Item 0" })
        let previous = first.assistanceMetadataData
        first.assistanceMetadata.isBookmarked = false
        XCTAssertNil(first.bookmarkSortDate)
        first.restoreMetadataBlob(previous)
        XCTAssertEqual(first.bookmarkSortDate, start.addingTimeInterval(20))
        try context.save()
    }

    func testActiveSearchReissuesForRenamesAndSameLengthChanges() throws {
        let chat = Conversation(title: "Old")
        let msg = ChatMessage(role: .assistant, content: "abcd")
        msg.conversation = chat
        msg.assistanceMetadata.isBookmarked = true
        func snapshot() throws -> SavedLibrarySnapshot {
            SavedLibrarySnapshot([try XCTUnwrap(SavedLibraryItem(message: msg))])
        }
        let before = try snapshot()
        chat.title = "New"
        let renamed = try snapshot()
        XCTAssertNotEqual(before.id, renamed.id)
        XCTAssertEqual(renamed.matching("New").count, 1)
        msg.assistanceMetadata.bookmarkedText = "efgh"
        let edited = try snapshot()
        XCTAssertNotEqual(renamed.id, edited.id)
        XCTAssertTrue(edited.matching("abcd").isEmpty)
        msg.attachments = [.init(kind: .document, fileName: "notes.pdf", mimeType: "application/pdf", byteSize: 0)]
        let attached = try snapshot()
        XCTAssertNotEqual(edited.id, attached.id)
        XCTAssertEqual(attached.matching("notes.pdf").count, 1)
    }

    func testActionsDistinguishSameNamedChatAndBookWithoutReadingPrivateText() throws {
        let chat = Conversation(title: "山路手记")
        let message = ChatMessage(role: .assistant, content: "private message")
        message.conversation = chat
        message.assistanceMetadata.isBookmarked = true
        let item = try XCTUnwrap(SavedLibraryItem(message: message))
        let note = SavedLibraryItem(note: .init(id: UUID(), volumeID: UUID(),
            bookTitle: chat.title, chapterTitle: "雨后", chapterIndex: 0, utf16Offset: 0,
            excerpt: "private excerpt", note: "private note", updatedAt: .now))
        XCTAssertNotEqual(item.sourceKind, note.sourceKind)
        for record in [note, item] {
            let label = record.actionLabel("Open")
            XCTAssertTrue(label.contains(record.sourceKind))
            XCTAssertTrue(label.contains(chat.title))
            XCTAssertFalse(label.contains("private"))
        }
        XCTAssertTrue(note.actionLabel("Open").contains("雨后"))
    }

    func testSavedSearchAndExportKeepSourceButNotUnsavedMessages() throws {
        let chat = Conversation(title: "现场交接")
        let message = ChatMessage(role: .assistant, content: "点亮不等于已验收")
        message.conversation = chat
        XCTAssertNil(SavedLibraryItem(message: message))
        message.assistanceMetadata.isBookmarked = true
        let item = try XCTUnwrap(SavedLibraryItem(message: message))
        let note = SavedLibraryItem(note: .init(id: UUID(), volumeID: UUID(),
            bookTitle: "现场图册", chapterTitle: "桥架", chapterIndex: 1, utf16Offset: 10,
            excerpt: "先核对旧图与新图。", note: "后续可问班组", updatedAt: .now))
        let snapshot = SavedLibrarySnapshot([note, item])
        XCTAssertEqual(snapshot.matching("交接 验收").map(\.id), [item.id])
        XCTAssertEqual(snapshot.matching("桥架 班组").map(\.id), [note.id])
        let markdown = SavedLibraryItem.markdown([item, note])
        XCTAssertTrue(markdown.contains(chat.id.uuidString))
        XCTAssertTrue(markdown.contains(message.id.uuidString))
        XCTAssertTrue(markdown.contains("chapter:1 · offset:10"))
        XCTAssertTrue(markdown.contains("后续可问班组"))
    }

    func testLargeSearchCancelsObsoleteQueryAndExportsOnlyCurrentRows() async throws {
        let text = String(repeating: "甲", count: 600)
        let items = (0..<10_000).map { i in
            SavedLibraryItem(note: .init(id: UUID(), volumeID: UUID(), bookTitle: "摘录", chapterTitle: "章节",
                chapterIndex: i, utf16Offset: 0, excerpt: text, note: i == 9999 ? "目标" : "其他", updatedAt: .now))
        }
        let snapshot = SavedLibrarySnapshot(items)
        let old = Task { try await snapshot.search("其他") }
        old.cancel()
        do { _ = try await old.value; XCTFail("Cancelled search returned stale rows") }
        catch is CancellationError {}
        let results = try await snapshot.search("目标")
        XCTAssertEqual(results.map(\.id), [items[9999].id])
        XCTAssertFalse(SavedLibraryItem.markdown(results).contains("其他"))
        let empty = try await snapshot.search("不存在")
        XCTAssertTrue(empty.isEmpty)
    }

    func testQueryPreservesDateAndIDOrderInRowsAndExport() {
        let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let third = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        func make(_ id: UUID, _ stamp: TimeInterval, _ text: String) -> SavedLibraryItem {
            .init(note: .init(id: id, volumeID: id, bookTitle: "书", chapterTitle: "章",
                              chapterIndex: 0, utf16Offset: 0, excerpt: text, note: "",
                              updatedAt: Date(timeIntervalSince1970: stamp)))
        }
        let a = make(first, 5, "验收 A"), b = make(second, 5, "交接 B"), c = make(third, 6, "验收 C")
        let snapshot = SavedLibrarySnapshot([b, a, c])
        XCTAssertEqual(snapshot.matching("  \n ").map(\.id), [c.id, a.id, b.id])
        let filtered = snapshot.matching("验收  章")
        XCTAssertEqual(filtered.map(\.id), [c.id, a.id])
        let markdown = SavedLibraryItem.markdown(filtered)
        XCTAssertEqual(markdown.components(separatedBy: "验收").count, 3)
        XCTAssertLessThan((markdown as NSString).range(of: c.text).location,
                          (markdown as NSString).range(of: a.text).location)
        XCTAssertFalse(markdown.contains(b.text))
    }

    func testAttachmentOnlyBookmarksKeepMetadataAndOriginWithoutOfferingTextQuote() throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let chat = Conversation(title: "Synthetic attachments")
        context.insert(chat)
        for role in [MessageRole.user, .assistant] {
            let message = ChatMessage(role: role, content: "  ")
            message.conversation = chat
            message.attachments = [
                .init(kind: .document, fileName: "Bridge Plan.pdf", mimeType: "application/pdf",
                      extractedText: "NOT_SEARCHED_OR_EXPORTED", byteSize: 100),
                .init(kind: .image, fileName: "Bridge Photo.png", mimeType: "image/png", byteSize: 100)
            ]
            message.assistanceMetadata.isBookmarked = true
            context.insert(message)
            let item = try XCTUnwrap(SavedLibraryItem(message: message))
            XCTAssertFalse(item.canQuote)
            XCTAssertEqual(item.attachmentLabels, ["Bridge Plan.pdf · application/pdf", "Bridge Photo.png · image/png"])
            let snapshot = SavedLibrarySnapshot([item])
            XCTAssertEqual(snapshot.matching("Plan pdf").map(\.id), [item.id])
            XCTAssertEqual(snapshot.matching("Photo image/png").map(\.id), [item.id])
            XCTAssertTrue(snapshot.matching("NOT_SEARCHED_OR_EXPORTED").isEmpty)
            guard case .message(let conversationID, let messageID) = item.origin else {
                return XCTFail("Attachment bookmark lost its message route")
            }
            XCTAssertEqual(conversationID, chat.id)
            XCTAssertEqual(messageID, message.id)
            let markdown = SavedLibraryItem.markdown([item])
            XCTAssertTrue(markdown.contains("Bridge Plan.pdf"))
            XCTAssertTrue(markdown.contains(message.id.uuidString))
            XCTAssertFalse(markdown.contains("NOT_SEARCHED_OR_EXPORTED"))
            XCTAssertThrowsError(try SavedLibraryDraft.create(for: item, in: context))
        }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Conversation>()), 1)
        let empty = ChatMessage(role: .user, content: "")
        empty.conversation = chat
        empty.assistanceMetadata.isBookmarked = true
        XCTAssertNil(SavedLibraryItem(message: empty))
    }

    func testShortExcerptDoesNotTruncateAnnotationThatStillFits() {
        let annotation = String(repeating: "N", count: 800)
        let item = SavedLibraryItem(note: .init(id: UUID(), volumeID: UUID(), bookTitle: "Book",
            chapterTitle: "Chapter", chapterIndex: 0, utf16Offset: 0, excerpt: "Short excerpt",
            note: annotation, updatedAt: .now))
        XCTAssertFalse(item.quoteIsTruncated)
        XCTAssertTrue(item.quoteText.contains(annotation))
        XCTAssertLessThanOrEqual(item.quoteText.count, 1200)
    }

    func testLongBookQuoteRetainsSomeAnnotationAndExactLocalSource() throws {
        let note = SavedLibraryItem(note: .init(id: UUID(), volumeID: UUID(),
            bookTitle: "Synthetic Book", chapterTitle: "Chapter", chapterIndex: 2, utf16Offset: 45,
            excerpt: String(repeating: "TEXT ", count: 600), note: String(repeating: "ANNOTATION ", count: 300),
            updatedAt: .now))
        XCTAssertTrue(note.quoteIsTruncated)
        XCTAssertTrue(note.quoteText.contains("TEXT"))
        XCTAssertTrue(note.quoteText.contains("ANNOTATION"))
        XCTAssertTrue(note.quoteText.contains("…"))
        XCTAssertLessThanOrEqual(note.quoteText.count, 1200)
        guard case .book(let citation) = note.origin else { return XCTFail("Missing book origin") }
        XCTAssertEqual(citation.chapterIndex, 2)
        XCTAssertEqual(citation.utf16Offset, 45)
        let encoded = try JSONEncoder().encode(ChatDraft(quotedText: note.quoteText, quoteOrigin: note.origin))
        XCTAssertEqual(try JSONDecoder().decode(ChatDraft.self, from: encoded).quoteOrigin, note.origin)
    }

    func testPreviewHeadingMatchesStoredQuoteWithLongMultilineTitle() {
        let note = SavedLibraryItem(note: .init(id: UUID(), volumeID: UUID(),
            bookTitle: "Book\n" + String(repeating: "山", count: 170), chapterTitle: "Chapter",
            chapterIndex: 0, utf16Offset: 0, excerpt: "plain excerpt", note: "", updatedAt: .now))
        let heading = SavedLibraryItem.quoteHeading(note.sourceLabel)
        XCTAssertTrue(heading.hasPrefix("Book "))
        XCTAssertTrue(heading.hasSuffix("…"))
        XCTAssertEqual(heading.count, 160)
        XCTAssertTrue(note.quoteIsTruncated)
        XCTAssertEqual(note.quoteText, "《\(heading)》 plain excerpt")
    }

    func testQuoteCreatesSeparateLocalDraftWithMemoryOffAndNoMessages() throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatDraftStore(directory: directory)
        let source = Conversation(title: "合成出处")
        let saved = ChatMessage(role: .assistant, content: String(repeating: "材料", count: 1800))
        context.insert(source)
        context.insert(saved)
        saved.conversation = source
        saved.assistanceMetadata.isBookmarked = true
        try context.save()
        try store.save(.init(text: "原草稿不动"), for: source.id)
        let item = try XCTUnwrap(SavedLibraryItem(message: saved))
        let created = try SavedLibraryDraft.create(for: item, in: context, store: store)
        let draft = try store.load(created.id)
        XCTAssertNotEqual(created.id, source.id)
        XCTAssertTrue(created.messages.isEmpty)
        XCTAssertFalse(created.assistanceSettings.usePersonalMemory)
        XCTAssertEqual(created.assistanceSettings.scopedMemoryIDs, [])
        XCTAssertEqual(try store.load(source.id).text, "原草稿不动")
        XCTAssertEqual(draft.quotedText, item.quoteText)
        XCTAssertEqual(draft.quoteOrigin, item.origin)
        XCTAssertTrue(item.quoteIsTruncated)
        XCTAssertTrue(draft.quotedText?.hasSuffix("…") == true)
        XCTAssertEqual(try JSONDecoder().decode(ChatDraft.self, from: JSONEncoder().encode(draft)).quoteOrigin, item.origin)
        XCTAssertNil(try JSONDecoder().decode(ChatDraft.self, from: Data("{}".utf8)).quoteOrigin)
        let options = ComposerRequestOptions().forSend(in: created, quote: draft.quotedText, quoteOrigin: draft.quoteOrigin)
        let result = ConversationMutator().appendUserTurn(trimmedText: "Synthetic question", attachments: [],
                                                        in: created, context: context, options: options)
        guard case .success(let turn) = result else { return XCTFail("Could not prepare synthetic turn") }
        XCTAssertEqual(turn.userMessage.assistanceMetadata.quoteOrigin, item.origin)
        let metadata = try JSONDecoder().decode(AssistanceMetadata.self,
                                                from: JSONEncoder().encode(turn.userMessage.assistanceMetadata))
        XCTAssertEqual(metadata.quoteOrigin, item.origin)
        let prompt = PromptAssembler.promptContent(turn.userMessage.content, quotedExcerpt: metadata.quotedExcerpt)
        XCTAssertFalse(prompt.contains(source.id.uuidString))
        XCTAssertFalse(prompt.contains(saved.id.uuidString))
        let state = store.state(for: created.id)
        state.load()
        XCTAssertEqual(state.quoteOrigin, item.origin)
        state.quotedText = "Another selection"
        XCTAssertNil(state.quoteOrigin)
        XCTAssertTrue(draft.quotedText?.hasPrefix("《合成出处》") == true)
        XCTAssertLessThanOrEqual(draft.quotedText?.count ?? 0, 1200)
        XCTAssertTrue(draft.text.isEmpty && draft.attachments.isEmpty)
    }
}
