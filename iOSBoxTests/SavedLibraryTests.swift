import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class SavedLibraryTests: XCTestCase {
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
        XCTAssertEqual(SavedLibraryItem.filter([note, item], query: "交接 验收").map(\.id), [item.id])
        XCTAssertEqual(SavedLibraryItem.filter([note, item], query: "桥架 班组").map(\.id), [note.id])
        let markdown = SavedLibraryItem.markdown([item, note])
        XCTAssertTrue(markdown.contains(chat.id.uuidString))
        XCTAssertTrue(markdown.contains(message.id.uuidString))
        XCTAssertTrue(markdown.contains("chapter:1 · offset:10"))
        XCTAssertTrue(markdown.contains("后续可问班组"))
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
        XCTAssertTrue(draft.quotedText?.hasPrefix("《合成出处》") == true)
        XCTAssertLessThanOrEqual(draft.quotedText?.count ?? 0, 1200)
        XCTAssertTrue(draft.text.isEmpty && draft.attachments.isEmpty)
    }
}
