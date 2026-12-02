import Darwin
import FugueCore
import FuguePersistence
import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class BookAndBackupPerformanceTests: XCTestCase {
    private let chapterCount = 512
    private let title = "Synthetic reading and backup fixture"

    private func lines(in chapter: Int) -> [String] {
        (0..<160).map { paragraph in
            "Chapter \(chapter), paragraph \(paragraph). The reader can locate this line in the original book."
        }
    }

    private func makeFixture(in store: CASBlobStore) throws -> (id: UUID, manifest: [BookChapterMeta]) {
        let chapters = (0..<chapterCount).map { index in
            BookChapter(title: "Chapter \(index)", text: lines(in: index).joined(separator: "\n"))
        }
        let prepared = try PreparedBook(BookManuscript(title: title, chapters: chapters), casStore: store)
        return (prepared.id, prepared.chapterManifest)
    }

    // Current RSS of the test host, including the rest of the app. Compare samples on the same device.
    private func residentBytes() throws -> Int64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw NSError(domain: NSMachErrorDomain, code: Int(status)) }
        return Int64(info.resident_size)
    }

    func testLargeBookFirstChapterReadAndBackgroundBackup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bookStore = CASBlobStore(rootDirectory: root.appendingPathComponent("book"))
        let fixture = try makeFixture(in: bookStore)
        let bytes = fixture.manifest.reduce(0) { $0 + $1.byteSize }

        // Expose only chapter zero to the reader so eager loading of subsequent chapters fails.
        let readerStore = CASBlobStore(rootDirectory: root.appendingPathComponent("reader"))
        let expectedLines = lines(in: 0)
        let firstDigest = try readerStore.storeText(expectedLines.joined(separator: "\n"))
        XCTAssertEqual(firstDigest, fixture.manifest.first?.blobDigest)
        let rssBeforeReading = try residentBytes()
        let readStart = ProcessInfo.processInfo.systemUptime
        let page = try BookReadingPage.make(manifest: fixture.manifest, preferred: 0, citation: nil, store: readerStore)
        let readMS = (ProcessInfo.processInfo.systemUptime - readStart) * 1_000
        let rssAfterReading = try residentBytes()
        XCTAssertEqual(page.chapterIndex, 0)
        XCTAssertEqual(page.paragraphs.map(\.text), expectedLines)
        XCTAssertFalse(page.hasMoreParagraphs)
        XCTAssertThrowsError(try BookReadingPage.make(manifest: fixture.manifest, preferred: 1, citation: nil, store: readerStore))
        print("QUALITY book_first_chapter chapters \(chapterCount) text_bytes \(bytes) ms \(readMS) rss_before_bytes \(rssBeforeReading) rss_after_bytes \(rssAfterReading)")

        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.insert(BookVolume(id: fixture.id, title: title, chapterManifest: fixture.manifest))
        try context.save()
        let knowledge = PresetKnowledgeStore(fileURL: nil)
        let rssBeforeBackup = try residentBytes()
        var highestSampledRSS = rssBeforeBackup
        let backupStart = ProcessInfo.processInfo.systemUptime
        var previousBeat = backupStart
        var longestGap = 0.0
        var heartbeats = 0
        // This main-actor task can first run only once the snapshot operation gives up the main actor.
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                let now = ProcessInfo.processInfo.systemUptime
                longestGap = max(longestGap, now - previousBeat)
                previousBeat = now
                heartbeats += 1
                if let bytes = try? self.residentBytes() { highestSampledRSS = max(highestSampledRSS, bytes) }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        defer { heartbeat.cancel() }
        let payload = try await BackupService.makeV2Payload(context: context, knowledgeStore: knowledge,
                                                            includeSecrets: false, casStore: bookStore)
        let end = ProcessInfo.processInfo.systemUptime
        heartbeat.cancel()
        highestSampledRSS = max(highestSampledRSS, try residentBytes())
        longestGap = max(longestGap, end - previousBeat)
        XCTAssertGreaterThan(heartbeats, 0, "The main actor must service work while the snapshot is in progress")
        XCTAssertEqual(payload.archive.books?.count, 1)
        let snapshot = try XCTUnwrap(payload.archive.books?.first)
        XCTAssertEqual(snapshot.id, fixture.id)
        XCTAssertEqual(snapshot.manuscriptID, fixture.id)
        XCTAssertEqual(snapshot.chapterManifest, fixture.manifest)
        XCTAssertTrue(snapshot.chapters.isEmpty)
        print("QUALITY book_backup_snapshot chapters \(chapterCount) text_bytes \(bytes) ms \((end - backupStart) * 1_000) main_actor_beats \(heartbeats) longest_gap_ms \(longestGap * 1_000)")
        print("QUALITY book_backup_memory rss_before_bytes \(rssBeforeBackup) highest_sampled_rss_bytes \(highestSampledRSS)")
    }
}
