import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class SearchScopeRegressionTests: XCTestCase {
    func testBooksOnlySearchWorksInAStoreWithoutAConversationEntity() async throws {
        let schema = Schema([BookVolume.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let book = try BookLibrary.store(PreparedBook(BookManuscript(title: "Guide", chapters: [
            BookChapter(title: "Chapter", text: "Searchable passage")
        ])), in: container.mainContext)
        let search = ConversationHistorySearch(index: FullTextSearchIndex(databaseURL: nil))
        let found = try await search.searchAll(for: HistorySearchQuery(text: "Searchable", scope: .books), in: container)
        XCTAssertEqual(found.books.map(\.volumeID), [book.id])
        XCTAssertTrue(found.conversations.isEmpty)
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
        let search = ConversationHistorySearch(index: FullTextSearchIndex(databaseURL: nil))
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
