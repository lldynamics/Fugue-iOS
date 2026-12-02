import PDFKit
import SwiftData
import UIKit
import XCTest
@testable import iOSBox

@MainActor
final class BookShelfURLImportTests: XCTestCase {
    func testImportTextRejectBrokenPDFAndReadReplacementScanFromTheSameURL() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let textURL = directory.appendingPathComponent("Field notes.txt")
        try "Chapter One\nA printed map.\nChapter Two\nA handwritten note.".write(to: textURL, atomically: true, encoding: .utf8)
        let notes = try await BookImporter.importToShelf(textURL, in: context)
        XCTAssertEqual(notes.title, "Field notes")
        XCTAssertEqual(try notes.loadChapters(), [BookChapter(title: "Chapter One", text: "A printed map."),
                                                  BookChapter(title: "Chapter Two", text: "A handwritten note.")])

        let pdfURL = directory.appendingPathComponent("Field scan.pdf")
        try Data("not a PDF".utf8).write(to: pdfURL)
        do {
            try await BookImporter.importToShelf(pdfURL, in: context)
            XCTFail("Damaged PDF data must be rejected")
        } catch is BookImportError { }
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<BookVolume>()).map(\.id), [notes.id])

        // Twenty-four tiny blank pages consume the real foreground OCR budget without running Vision.
        let blankPages = 24
        let data = makeScan(afterBlankPages: blankPages)
        let document = try XCTUnwrap(PDFDocument(data: data))
        let scan = try XCTUnwrap(document.page(at: blankPages))
        XCTAssertTrue((scan.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        try data.write(to: pdfURL, options: .atomic)
        let imported = try await BookImporter.importToShelf(pdfURL, in: context)
        let queue = BackgroundPDFOCRQueue.shared
        defer { queue.cancel(bookID: imported.id) }
        XCTAssertEqual(imported.title, "Field scan")
        XCTAssertEqual(queue.activeJobs[imported.id]?.totalPages, blankPages + 1)
        let deadline = ContinuousClock.now + .seconds(30)
        while queue.activeJobs[imported.id]?.status == .running && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let finished = try XCTUnwrap(queue.activeJobs[imported.id])
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(finished.recognizedNewPages, 1)

        let reader = ModelContext(container)
        XCTAssertEqual(Set(try reader.fetch(FetchDescriptor<BookVolume>()).map(\.id)), [notes.id, imported.id])
        let saved = try XCTUnwrap(BookLibrary.find(imported.id, in: reader))
        XCTAssertEqual(saved.chapterManifest.count, blankPages + 1)
        XCTAssertTrue(saved.chapterManifest.prefix(blankPages).allSatisfy { $0.previewSnippet.isEmpty })
        let page = try BookReadingPage.make(manifest: saved.chapterManifest, preferred: blankPages, citation: nil)
        XCTAssertEqual(page.chapterIndex, blankPages)
        let recognized = page.paragraphs.map(\.text).joined(separator: " ").lowercased()
        XCTAssertTrue(recognized.contains("compass") || recognized.contains("helena"), recognized)
    }

    private func database(_ url: URL) throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
    }

    private func stopped(_ queue: BackgroundPDFOCRQueue, id: UUID) async throws -> PDFOCRJobProgress {
        let deadline = ContinuousClock.now + .seconds(90)
        while queue.activeJobs[id]?.status == .running && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        return try XCTUnwrap(queue.activeJobs[id])
    }

    func testPersistentImportResumesAtCheckpointWithoutSelectedPDF() async throws {
        let folder = try TestStoreDirectory.make()
        let dbURL = folder.appendingPathComponent("reading.store")
        let original = folder.appendingPathComponent("Offline scan.pdf")
        let bytes = makeScan(afterBlankPages: 12)
        try bytes.write(to: original)
        let db = try database(dbURL)
        let book = try await BookImporter.importToShelf(original, in: db.mainContext)
        let queue = BackgroundPDFOCRQueue.shared
        queue.suspend(in: db)
        let store = try XCTUnwrap(PDFOCRJobStore(container: db))
        let id = book.id
        let initial = try store.load(id)
        XCTAssertEqual(initial.remaining, Array(0..<13))
        XCTAssertEqual(try Data(contentsOf: store.source(id)), bytes)
        XCTAssertEqual(try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try FileManager.default.removeItem(at: original)

        // Represent the two possible sides of a kill: page 1 was checkpointed as blank,
        // and page 2 reached SwiftData just before its checkpoint could be written.
        var checkpoint = initial
        checkpoint.remaining.removeFirst()
        try store.save(checkpoint, for: id)
        var manifest = book.chapterManifest
        let preserved = "Already committed"
        var second = try XCTUnwrap(BookChapterCASHelper.shardChapters([.init(title: manifest[1].title, text: preserved)], into: .shared).first)
        second.index = 1
        manifest[1] = second
        book.chapterManifest = manifest
        try db.mainContext.save()

        let reopened = try database(dbURL)
        let next = BackgroundPDFOCRQueue()
        await next.resumePending(in: reopened.mainContext)
        XCTAssertEqual(next.activeJobs[id]?.completedPages, 2)
        await next.resumePending(in: reopened.mainContext)
        let done = try await stopped(next, id: id)
        XCTAssertEqual(done.status, .completed)
        XCTAssertEqual(done.recognizedNewPages, 2)
        let saved = try XCTUnwrap(BookLibrary.find(id, in: ModelContext(reopened)))
        XCTAssertEqual(saved.chapterManifest[1], second)
        XCTAssertTrue(try saved.loadChapters().last?.text.localizedCaseInsensitiveContains("compass") == true)
        XCTAssertTrue(try store.ids().isEmpty)
    }

    func testBlankJobSurvivesRelaunchWithoutLoopingAndDismissRemovesItsPDF() async throws {
        let folder = try TestStoreDirectory.make()
        let db = try database(folder.appendingPathComponent("blank.store"))
        let url = folder.appendingPathComponent("Blank.pdf")
        let blank = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 40, height: 40)).pdfData { $0.beginPage() }
        try blank.write(to: url)
        let book = try await BookImporter.importToShelf(url, in: db.mainContext)
        let store = try XCTUnwrap(PDFOCRJobStore(container: db))
        let initial = try await stopped(.shared, id: book.id)
        XCTAssertEqual(initial.status, .noReadableText)
        XCTAssertTrue(try store.load(book.id).noReadableText)
        let next = BackgroundPDFOCRQueue()
        await next.resumePending(in: db.mainContext)
        XCTAssertEqual(next.activeJobs[book.id]?.status, .noReadableText)
        next.retry(bookID: book.id)
        XCTAssertEqual(next.activeJobs[book.id]?.status, .running)
        let retried = try await stopped(next, id: book.id)
        XCTAssertEqual(retried.status, .noReadableText)
        next.dismissFinished(bookID: book.id)
        XCTAssertTrue(try store.ids().isEmpty)
        BackgroundPDFOCRQueue.shared.dismissFinished(bookID: book.id)
    }

    func testRemovedBookAndDamagedSourceDoNotReviveOrBlockOtherScans() async throws {
        let folder = try TestStoreDirectory.make()
        let db = try database(folder.appendingPathComponent("changes.store"))
        let url = folder.appendingPathComponent("Scan.pdf")
        try makeScan(afterBlankPages: 2).write(to: url)
        let book = try await BookImporter.importToShelf(url, in: db.mainContext)
        BackgroundPDFOCRQueue.shared.suspend(in: db)
        let store = try XCTUnwrap(PDFOCRJobStore(container: db))
        let original = try Data(contentsOf: url)
        try Data("damaged".utf8).write(to: store.source(book.id))
        let next = BackgroundPDFOCRQueue()
        await next.resumePending(in: db.mainContext)
        let failed = try await stopped(next, id: book.id)
        guard case .failed(_, let pages, _) = failed.status else { return XCTFail("Expected retained input error") }
        XCTAssertEqual(pages, [0, 1, 2])
        XCTAssertEqual(try Data(contentsOf: url), original)
        try BookLibrary.remove(book, in: db.mainContext)
        XCTAssertTrue(try store.ids().isEmpty)
        let restarted = BackgroundPDFOCRQueue()
        await restarted.resumePending(in: db.mainContext)
        XCTAssertTrue(restarted.activeJobs.isEmpty)
    }

    func testDeletingDuplicateBookInAnotherLibraryKeepsItsIndependentScan() async throws {
        let folder = try TestStoreDirectory.make()
        let first = try database(folder.appendingPathComponent("first.store"))
        let second = try database(folder.appendingPathComponent("second.store"))
        let original = folder.appendingPathComponent("Offline relaunch.pdf")
        try makeScan(afterBlankPages: 8, imagePages: 24).write(to: original)
        let firstBook = try await BookImporter.importToShelf(original, in: first.mainContext)
        let queue = BackgroundPDFOCRQueue.shared
        queue.suspend(in: first)
        let otherBook = try await BookImporter.importToShelf(original, in: second.mainContext)
        XCTAssertEqual(firstBook.id, otherBook.id)
        try BookLibrary.remove(firstBook, in: first.mainContext)
        XCTAssertEqual(queue.activeJobs[otherBook.id]?.status, .running)
        queue.suspend(in: second)
        try FileManager.default.removeItem(at: original)
        XCTAssertTrue(try XCTUnwrap(PDFOCRJobStore(container: first)).ids().isEmpty)
        let independentStore = try XCTUnwrap(PDFOCRJobStore(container: second))
        XCTAssertEqual(try independentStore.load(otherBook.id).remaining, Array(0..<32))
    }

    private func makeScan(afterBlankPages count: Int, imagePages: Int = 1) -> Data {
        let rect = CGRect(x: 0, y: 0, width: 480, height: 220)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let bitmap = UIGraphicsImageRenderer(size: rect.size, format: format).image { renderer in
            UIColor.white.setFill()
            renderer.fill(rect)
            ("Helena found the silver compass" as NSString).draw(at: CGPoint(x: 28, y: 80), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: 24), .foregroundColor: UIColor.black
            ])
        }
        return UIGraphicsPDFRenderer(bounds: rect).pdfData { renderer in
            for _ in 0..<count {
                renderer.beginPage(withBounds: CGRect(x: 0, y: 0, width: 40, height: 40), pageInfo: [:])
            }
            for _ in 0..<imagePages {
                renderer.beginPage(withBounds: rect, pageInfo: [:])
                bitmap.draw(in: rect)
            }
        }
    }
}
