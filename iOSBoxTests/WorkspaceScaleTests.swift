import SwiftData
import XCTest
@testable import iOSBox
import FugueCore
import FuguePersistence

@MainActor
final class WorkspaceScaleTests: XCTestCase {
    private func sample<T>(_ name: String, _ work: () throws -> T) rethrows -> T {
        var result = try work()
        var samples = [Double]()
        for _ in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            result = try work()
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        print("WorkspaceScale \(name) median_ms=\(samples.sorted()[2]) samples=\(samples)")
        return result
    }

    func testProjectListCountsAndOrderingAtScale() {
        let projects = (0..<320).map { ChatProject(name: "Project \($0)") }
        let chats = (0..<640).map { index in
            let chat = Conversation()
            chat.assistanceSettings.project = projects[index % projects.count]
            return chat
        }
        for count in [8, 320] {
            let input = Array(chats.prefix(count == 8 ? 8 : chats.count))
            let rows = sample("projects=\(count)") {
                ChatProject.groups(in: input).map { ($0.id, $0.members.count) }
            }
            XCTAssertEqual(rows.map(\.0), projects.prefix(count).map(\.id))
            XCTAssertEqual(rows.map(\.1), Array(repeating: input.count / count, count: count))
        }
    }

    func testRepeatedSearchSnapshotMatchesFreshValues() {
        let messages = (0..<1_000).map { ChatMessage(role: .user, content: "Topic \($0)") }
        let snapshot = MessageSearchText.Snapshot()
        let fresh = sample("search-rows-fresh") { messages.map(MessageSearchText.init) }
        let reused = sample("search-rows-reused") { snapshot.read(messages) }
        XCTAssertEqual(fresh, reused)
        messages[200].content = "revised"
        XCTAssertEqual(snapshot.read(messages), messages.map(MessageSearchText.init))
    }

    private func lines(_ text: [String]) -> [ReadingCitation] {
        let id = UUID()
        return text.enumerated().map { index, line in
            ReadingCitation(KnowledgePassage(id: index + 1, volumeID: id, documentTitle: "Book",
                sectionTitle: "Chapter", excerpt: line, chapterIndex: 0, utf16Offset: index * 24))
        }
    }

    func testDocumentComparisonAtLineLimit() throws {
        let text = (0..<DocumentComparison.maximumLines).map { "第 \($0) 行 👩🏾‍💻" }
        let original = lines(text)
        for index in [0, text.count / 2, text.count - 1, text.count] {
            var edited = text
            if index < text.count { edited[index] += " revision" }
            let updated = lines(edited)
            let result = try sample("diff=\(index)") {
                try DocumentComparison.compare(before: original, after: updated)
            }
            XCTAssertEqual(result.modified, index < text.count ? 1 : 0)
            XCTAssertEqual(result.added + result.removed, 0)
            if index < text.count {
                XCTAssertEqual(result.changes.first?.before, original[index])
                XCTAssertEqual(result.changes.first?.after, updated[index])
            }
        }
    }

    func testDisjointDocumentsPairInOrderAndPreserveUnpairedSources() throws {
        let left = lines((0..<DocumentComparison.maximumLines).map { "原文 \($0)" })
        let right = lines((0..<left.count - 1).map { "修订 \($0)" })
        let result = try sample("diff=disjoint") {
            try DocumentComparison.compare(before: left, after: right)
        }
        XCTAssertEqual(result.modified, right.count)
        XCTAssertEqual(result.removed, 1)
        XCTAssertEqual(result.added, 0)
        XCTAssertEqual(result.changes.compactMap(\.before), left)
        XCTAssertEqual(result.changes.compactMap(\.after), right)
        XCTAssertNil(result.changes.last?.after)
    }

    func testRepeatedLinesRetainExactCitationChoicesAcrossAllShortDocuments() throws {
        // Independent exhaustive alignment for two symbols and lengths 0...5.
        func anchors(_ a: ArraySlice<ReadingCitation>, _ b: ArraySlice<ReadingCitation>) -> [(Int, Int)] {
            guard let lhs = a.first, let rhs = b.first else { return [] }
            if lhs.excerpt == rhs.excerpt {
                return [(a.startIndex, b.startIndex)] + anchors(a.dropFirst(), b.dropFirst())
            }
            let delete = anchors(a.dropFirst(), b)
            let insert = anchors(a, b.dropFirst())
            return delete.count >= insert.count ? delete : insert
        }
        let documents = (1..<64).map { value in
            lines(String(value, radix: 2).dropFirst().map { $0 == "1" ? "甲" : "🇨🇳" })
        }
        for a in documents {
            for b in documents {
                let actual = try DocumentComparison.compare(before: a, after: b)
                var expected: [DocumentComparison.Change] = []
                var left = 0, right = 0
                for (i, j) in anchors(a[...], b[...]) + [(a.count, b.count)] {
                    while left < i || right < j {
                        expected.append(.init(id: expected.count, before: left < i ? a[left] : nil,
                                              after: right < j ? b[right] : nil))
                        left += 1
                        right += 1
                    }
                    left = i + 1
                    right = j + 1
                }
                XCTAssertEqual(actual.changes.map(\.before), expected.map(\.before))
                XCTAssertEqual(actual.changes.map(\.after), expected.map(\.after))
            }
        }
    }

    func testDocumentMetadataMustMatchSelectedOriginal() throws {
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CASBlobStore(rootDirectory: folder)
        var chapters = try BookChapterCASHelper.shardChapters([BookChapter(title: "Test", text: "👩🏽‍💻")], into: store)
        let size = chapters[0].byteSize
        for length in [-1, 0, size - 1, size + 1, Int.max] {
            chapters[0].byteSize = length
            let doc = DocumentComparison.Document(id: UUID(), title: "Test", chapters: chapters, selected: 0)
            XCTAssertThrowsError(try doc.lines(store: store))
        }
    }

    func testInvalidProjectDoesNotDuplicateNextValidRevision() {
        let valid = ChatProject(name: "A")
        var invalid = valid
        invalid.name = " "
        let first = Conversation(), second = Conversation()
        first.assistanceSettings.project = invalid
        second.assistanceSettings.project = valid
        XCTAssertEqual(ChatProject.profiles(in: [first, second]), [valid])
        XCTAssertEqual(ChatProject.merged(invalid, valid), valid)
    }

    func testSearchRespectsLegacyDividerAndAttachmentOnlyMultiTermHit() async throws {
        let divider = ChatMessage(role: .user, content: "report")
        divider.assistanceMetadata.isContextDivider = true
        divider.isContextDivider = false
        divider.isBookmarked = true
        let file = ChatMessage(role: .user, attachments: ["report.txt", "appendix.txt"].map {
            MessageAttachment(kind: .document, fileName: $0, mimeType: "text/plain", byteSize: 12)
        })
        let rows = [divider, file].map(MessageSearchText.init)
        let hits = try await MessageSearchText.matches(in: rows, query: "report appendix", bookmarksOnly: false)
        XCTAssertEqual(hits.map(\.id), [file.id])
        let marks = try await MessageSearchText.matches(in: rows, query: "", bookmarksOnly: true)
        XCTAssertTrue(marks.isEmpty)
    }
}
