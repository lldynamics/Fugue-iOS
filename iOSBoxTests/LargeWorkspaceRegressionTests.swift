import Foundation
import SwiftData
import XCTest
@testable import iOSBox
import FugueCore
import FuguePersistence

/// Exercises the same on-disk schema and read paths as the app. Timings are
/// diagnostic: correctness and cardinality, not a simulated device's clock, gate the test.
@MainActor
final class LargeWorkspaceRegressionTests: XCTestCase {
    private func measureReads<T>(_ label: String, _ operation: () async throws -> T) async throws -> T {
        var durations = [Double]()
        var last: T?
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            last = try await operation()
            durations.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        print("LargeWorkspace \(label) median_ms=\(durations.sorted()[1]) samples_ms=\(durations)")
        return try XCTUnwrap(last)
    }

    @concurrent
    private static func populate(_ container: ModelContainer, root: URL) async throws -> UUID {
        let store = CASBlobStore(rootDirectory: root.appendingPathComponent("chapters"))
        let firstBook = UUID()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let excerpt = "A synthetic quotation"
        let note = ReadingAnnotation.Snapshot(id: UUID(), volumeID: firstBook, bookTitle: "Book 0", chapterTitle: "A",
            chapterIndex: 0, utf16Offset: 0, excerpt: excerpt, note: "", updatedAt: date)
        try autoreleasepool {
            let context = ModelContext(container)
            context.insert(ReadingAnnotation(note))
            for i in 0..<500 {
                let manifest = try BookChapterCASHelper.shardChapters([BookChapter(title: "A", text: "\(excerpt) \(i)")], into: store)
                context.insert(BookVolume(id: i == 0 ? firstBook : UUID(), title: "Book \(i)", chapterManifest: manifest))
            }
            let encoder = JSONEncoder()
            for i in 0..<1_000 {
                let doc = WorkDocument(title: "Document \(i)", body: i == 999 ? "needlefound" : "sample")
                context.insert(WorkspaceRecord(id: doc.id, kind: .document, data: try encoder.encode(doc)))
            }
            try context.save()
        }
        for batch in 0..<100 {
            try Task.checkCancellation()
            try autoreleasepool {
                let context = ModelContext(container)
                for i in (batch * 100)..<((batch + 1) * 100) {
                    let chat = Conversation(title: "Conversation \(i)")
                    chat.messageCount = 10
                    chat.updatedAt = date.addingTimeInterval(Double(i))
                    context.insert(chat)
                    var parent: UUID?
                    for j in 0..<10 {
                        let saved = j == 9 && i.isMultiple(of: 2)
                        let message = ChatMessage(role: j.isMultiple(of: 2) ? .user : .assistant,
                            content: saved && i == 0 ? "needlefound" : "Entry \(i) \(j)", sortIndex: j,
                            createdAt: date.addingTimeInterval(Double(i * 10 + j)))
                        message.parentMessageID = parent
                        if j % 2 == 1 {
                            var meta = AssistanceMetadata()
                            meta.originalQuestionID = parent
                            meta.isBookmarked = saved
                            if saved { meta.bookmarkUpdatedTimestamp = date.timeIntervalSince1970 + Double(200_000 - i) }
                            message.assistanceMetadata = meta
                        } else if j == 8 && i.isMultiple(of: 500) {
                            var meta = AssistanceMetadata()
                            meta.quotedExcerpt = excerpt
                            meta.quoteOrigin = .book(note.citation)
                            message.assistanceMetadata = meta
                        }
                        context.insert(message)
                        message.conversation = chat
                        parent = message.id
                    }
                    chat.activeLeafMessageID = parent
                }
                try context.save()
            }
        }
        return firstBook
    }

    func testOnDiskWorkspaceAtOneHundredThousandMessages() async throws {
        let root = try TestStoreDirectory.make()
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let configuration = ModelConfiguration(schema: schema, url: root.appendingPathComponent("scale.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: configuration)
        let start = ContinuousClock.now
        let bookID = try await Self.populate(container, root: root)
        print("LargeWorkspace fixture=\(start.duration(to: .now))")
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Conversation>()), 10_000)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ChatMessage>()), 100_000)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookVolume>()), 500)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<WorkspaceRecord>()), 1_000)
        let phone = try await measureReads("counts-and-note") {
            try await LibraryOverview.load(container: container, includePreview: false)
        }
        XCTAssertEqual(phone.bookmarkCount, 5_000)
        XCTAssertEqual(phone.daily?.volumeID, bookID)
        XCTAssertNil(phone.preview)
        let pad = try await measureReads("with-top-three") {
            try await LibraryOverview.load(container: container, includePreview: true)
        }
        XCTAssertEqual(pad.preview?.items.map(\.text), ["needlefound", "Entry 2 9", "Entry 4 9"])
        let all = try await measureReads("saved-items") { try await SavedLibrarySnapshot.load(container: container) }
        XCTAssertEqual(all.items.count, 5_001)
        XCTAssertEqual(pad.preview?.items, Array(all.items.prefix(3)))
        let search = try await measureReads("local-sources") {
            try await KnowledgeSearchProjection.load(in: container, projectID: nil, keyword: "needlefound", related: [])
        }
        XCTAssertEqual(search.local.map(\.kind).sorted(), [3, 6])
        let sources = try await measureReads("book-references") {
            try await SourceRelationshipScan.load(container: container, projectID: nil, bookID: bookID)
        }
        XCTAssertEqual(sources.availableBooks.count, 500)
        XCTAssertEqual(sources.links.count, 20)
        XCTAssertEqual(sources.notes.first?.matchingLinks.count, 20)
    }
}
