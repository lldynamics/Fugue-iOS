import Foundation
import SwiftData
import XCTest
@testable import iOSBox
import FugueCore
import FuguePersistence

@MainActor
final class SyncTombstonePrecisionTests: XCTestCase {
    private let second: TimeInterval = 1_700_000_000

    func testExplicitRestorationCrossesV2AndSurvivesStalePeerButNotLaterDeletion() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeContainer(), peer = try makeContainer()
        let a = SyncTombstoneStore(fileURL: nil)
        let file = dir.appendingPathComponent("peer.json")
        let b = SyncTombstoneStore(fileURL: file)
        let bindings = PresetKnowledgeStore(fileURL: nil)
        let chat = Conversation(title: "Restored")
        let id = chat.id
        chat.createdAt = Date(timeIntervalSince1970: second - 100)
        chat.updatedAt = chat.createdAt
        source.mainContext.insert(chat)
        try source.mainContext.save()
        let deleted = Date(timeIntervalSince1970: second + 0.1)
        let restored = Date(timeIntervalSince1970: second + 0.2)
        for store in [a, b] { try store.recordDeletion(kind: .conversation, id: id, at: deleted) }
        try a.recordRestorations([(.conversation, id)], now: restored)
        try a.removeTombstone(kind: .conversation, id: id)
        let published = try wireRoundTrip(BackupExportBuilder.makeArchive(context: source.mainContext,
                                                                          knowledgeStore: bindings, tombstoneStore: a))
        _ = try BackupService.apply(published, to: peer.mainContext, knowledgeStore: bindings, tombstonePolicy: .enforce(b))
        let reopened = SyncTombstoneStore(fileURL: file)
        XCTAssertEqual(try reopened.readableRestorations()[.init(kind: .conversation, id: id)], restored)
        XCTAssertNil(reopened.latestDeletion(kind: .conversation, id: id))
        func applyDeletion(at date: Date) throws {
            let mark = SyncTombstone(kind: .conversation, id: id, deletedAt: date)
            _ = try BackupService.apply(.full(archive(tombstones: [mark])), to: peer.mainContext,
                                        knowledgeStore: bindings, tombstonePolicy: .enforce(reopened))
        }
        try applyDeletion(at: deleted)
        XCTAssertEqual(try peer.mainContext.fetch(FetchDescriptor<Conversation>()).map(\.id), [id])
        let later = restored.addingTimeInterval(0.1)
        try applyDeletion(at: later)
        _ = try BackupService.apply(published, to: peer.mainContext, knowledgeStore: bindings, tombstonePolicy: .enforce(reopened))
        XCTAssertEqual(try peer.mainContext.fetchCount(FetchDescriptor<Conversation>()), 0)
        XCTAssertEqual(reopened.latestDeletion(kind: .conversation, id: id), later)
    }

    func testRestoredPresetSurvivesOldTombstoneButNotNewDeletion() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tombstones.json")
        let container = try makeContainer()
        let preset = AssistantPreset(name: "Restored")
        container.mainContext.insert(preset)
        try container.mainContext.save()
        let id = preset.id
        let now = Date()
        let store = SyncTombstoneStore(fileURL: file)
        try store.recordRestorations([(.preset, id)], now: now)
        let reopened = SyncTombstoneStore(fileURL: file)
        let old = SyncTombstone(kind: .preset, id: id, deletedAt: now.addingTimeInterval(-60))
        _ = try BackupService.apply(.full(archive(tombstones: [old])), to: container.mainContext,
                                    knowledgeStore: PresetKnowledgeStore(fileURL: nil), tombstonePolicy: .enforce(reopened))
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<AssistantPreset>()).map(\.id), [id])
        let recent = SyncTombstone(kind: .preset, id: id, deletedAt: now.addingTimeInterval(60))
        _ = try BackupService.apply(.full(archive(tombstones: [recent])), to: container.mainContext,
                                    knowledgeStore: PresetKnowledgeStore(fileURL: nil), tombstonePolicy: .enforce(reopened))
        XCTAssertTrue(try container.mainContext.fetch(FetchDescriptor<AssistantPreset>()).isEmpty)
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func archive(memories: [PersonalMemory.Snapshot] = [], tombstones: [SyncTombstone] = []) -> BackupArchive {
        BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: Date(), appVersion: "audit",
                      providers: [], presets: [], conversations: [], memories: memories, tombstones: tombstones)
    }

    private func wireRoundTrip(_ archive: BackupArchive) throws -> BackupService.DecodedBackup {
        let input = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "", drafts: nil)
        let encoded = try FugueV2Packager.partitionPayload(input, isEncrypted: true, deviceID: "audit-fixture")
        let decoded = try FugueV2Packager.assembleFullPayload(hotData: encoded.hotData, coldData: encoded.coldData,
                                                            manifest: encoded.manifest)
        return .full(decoded.archive)
    }

    private func verifyPersistedDeletion(editOffset: TimeInterval, deletionOffset: TimeInterval,
                                         restartSidecar: Bool, expectRestored: Bool) throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tombstones.json")
        let container = try makeContainer()
        let context = container.mainContext
        let memory = PersonalMemory(content: "fixture preference", createdAt: Date(timeIntervalSince1970: second - 60))
        memory.updatedTimestamp = second + editOffset
        context.insert(memory)
        try context.save()

        // The remote device still has its copy of the memory when the local deletion is committed.
        let peerBackup = try wireRoundTrip(archive(memories: [memory.snapshot]))
        let id = memory.id
        context.delete(memory)
        try context.save()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PersonalMemory>()), 0)

        let liveStore = SyncTombstoneStore(fileURL: url)
        let deletion = Date(timeIntervalSince1970: second + deletionOffset)
        try liveStore.recordDeletion(kind: .memory, id: id, at: deletion)
        XCTAssertEqual(liveStore.latestDeletion(kind: .memory, id: id), deletion)
        let mergeStore = restartSidecar ? SyncTombstoneStore(fileURL: url) : liveStore
        XCTAssertEqual(mergeStore.latestDeletion(kind: .memory, id: id), deletion)

        let summary = try BackupService.apply(peerBackup, to: context, knowledgeStore: PresetKnowledgeStore(fileURL: nil),
                                              tombstonePolicy: .enforce(mergeStore))
        let saved = try ModelContext(container).fetch(FetchDescriptor<PersonalMemory>())
        XCTAssertEqual(saved.map(\.id), expectRestored ? [id] : [])
        XCTAssertEqual(summary.memories, expectRestored ? 1 : 0)
        let finalStore = SyncTombstoneStore(fileURL: url)
        XCTAssertEqual(finalStore.latestDeletion(kind: .memory, id: id) == nil, expectRestored)
    }

    func testOlderEditCannotResurrectDeletedMemoryAfterReopeningSidecar() throws {
        try verifyPersistedDeletion(editOffset: 0.2, deletionOffset: 0.8, restartSidecar: true, expectRestored: false)
    }

    func testSameOlderEditIsBlockedBeforeReopeningSidecar() throws {
        try verifyPersistedDeletion(editOffset: 0.2, deletionOffset: 0.8, restartSidecar: false, expectRestored: false)
    }

    func testGenuinelyLaterPeerEditSurvivesSameSecondDeletion() throws {
        try verifyPersistedDeletion(editOffset: 0.8, deletionOffset: 0.2, restartSidecar: true, expectRestored: true)
    }

    func testLegacyWholeSecondDeletionRemainsReadableAndUnknownDiskKindsDoNotHideIt() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tombstones.json")
        let id = UUID()
        let bytes = try JSONSerialization.data(withJSONObject: [
            ["kind": "futureKind", "id": UUID().uuidString, "deletedAt": "2023-11-14T22:13:20Z"],
            ["kind": "memory", "id": id.uuidString, "deletedAt": "2023-11-14T22:13:20Z"]
        ])
        try bytes.write(to: url)
        let store = SyncTombstoneStore(fileURL: url)
        XCTAssertEqual(try store.allTombstones().map(\.id), [id])
        XCTAssertEqual(store.latestDeletion(kind: .memory, id: id), Date(timeIntervalSince1970: second))
    }

    func testWireTombstoneRemovesAnOlderLocalEdit() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SyncTombstoneStore(fileURL: dir.appendingPathComponent("tombstones.json"))
        let container = try makeContainer()
        let memory = PersonalMemory(content: "peer retained this copy", createdAt: Date(timeIntervalSince1970: second - 60))
        memory.updatedTimestamp = second + 0.2
        container.mainContext.insert(memory)
        try container.mainContext.save()
        let mark = SyncTombstone(kind: .memory, id: memory.id, deletedAt: Date(timeIntervalSince1970: second + 0.8))
        let remote = try wireRoundTrip(archive(tombstones: [mark]))
        guard case .full(let payload) = remote else { return XCTFail("Expected a complete archive") }
        XCTAssertEqual(payload.tombstones?.first?.deletedAt, mark.deletedAt)
        let summary = try BackupService.apply(remote, to: container.mainContext,
                                              knowledgeStore: PresetKnowledgeStore(fileURL: nil), tombstonePolicy: .enforce(store))
        XCTAssertEqual(summary.deleted, 1)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<PersonalMemory>()).map(\.id), [])
        XCTAssertEqual(store.latestDeletion(kind: .memory, id: memory.id), mark.deletedAt)
    }

    func testFailedSidecarWriteDoesNotAcknowledgeOrCacheMutation() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tombstones")
        let store = SyncTombstoneStore(fileURL: file)
        XCTAssertTrue(try store.readableMap().isEmpty)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let id = UUID()
        XCTAssertThrowsError(try store.recordDeletion(kind: .memory, id: id))
        XCTAssertNil(store.latestDeletion(kind: .memory, id: id))
        try FileManager.default.removeItem(at: file)
        try store.recordDeletion(kind: .memory, id: id)
        XCTAssertNotNil(SyncTombstoneStore(fileURL: file).latestDeletion(kind: .memory, id: id))
    }

    func testRestorationCapSeparatesPermanentAndExpiringRecords() throws {
        let store = SyncTombstoneStore(fileURL: nil)
        let ids = (0...SyncTombstoneStore.maximumEntries).map { _ in UUID() }
        try store.recordRestorations(ids.map { (.conversation, $0) } + [(.book, UUID())])
        XCTAssertEqual(try store.activeRestorations().count, ids.count + 1)
    }

    func testCapPruningTrimsExpiringTombstonesWhilePreservingIndefiniteTombstones() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cap-tombstones.json")
        let store = SyncTombstoneStore(fileURL: url)
        let base = Date(timeIntervalSince1970: second)
        let indefiniteIDs = (0..<5_000).map { _ in UUID() }
        try store.recordDeletions(kind: .conversation, ids: indefiniteIDs, at: base)
        let expiringIDs = (0..<10_100).map { _ in UUID() }
        try store.recordDeletions(kind: .preset, ids: expiringIDs, at: base.addingTimeInterval(1))
        let all = try store.allTombstones(now: base.addingTimeInterval(2))
        XCTAssertEqual(all.filter { $0.kind == .conversation }.count, 5_000)
        XCTAssertEqual(all.filter { $0.kind == .preset }.count, SyncTombstoneStore.maximumEntries)
    }

    func testRestoredNonProfileEntitiesSurviveOldTombstoneButNotNewDeletion() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tombstones.json")
        let container = try makeContainer()
        let context = container.mainContext
        let oldDate = Date(timeIntervalSince1970: second - 3_600)
        let chat = Conversation(title: "Restored Chat")
        chat.createdAt = oldDate
        chat.updatedAt = oldDate
        let memory = PersonalMemory(content: "Restored Memory", createdAt: oldDate)
        memory.updatedTimestamp = oldDate.timeIntervalSince1970
        let provider = ProviderConfig(name: "Restored Provider", protocolType: .openAICompatible, baseURL: "https://api.example.com/v1")
        provider.updatedAt = oldDate
        let annotation = ReadingAnnotation(.init(id: UUID(), volumeID: UUID(), bookTitle: "Book", chapterTitle: "Ch1",
                                                 chapterIndex: 0, utf16Offset: 0, excerpt: "Quote", note: "Note", updatedAt: oldDate))
        let cas = CASBlobStore(rootDirectory: dir.appendingPathComponent("cas", isDirectory: true))
        let prepared = try PreparedBook(BookManuscript(title: "Restored Book", chapters: [BookChapter(title: "Ch1", text: "Hello")]), casStore: cas)
        let book = BookVolume(id: prepared.id, title: "Restored Book", chapterManifest: prepared.chapterManifest, byteCount: prepared.data.count, importedAt: oldDate)
        context.insert(chat)
        context.insert(memory)
        context.insert(provider)
        context.insert(annotation)
        context.insert(book)
        try context.save()

        let now = Date()
        let store = SyncTombstoneStore(fileURL: file)
        try store.recordRestorations([
            (.conversation, chat.id),
            (.memory, memory.id),
            (.provider, provider.id),
            (.readingAnnotation, annotation.id),
            (.book, book.id)
        ], now: now)

        let reopened = SyncTombstoneStore(fileURL: file)
        let oldDeletedAt = now.addingTimeInterval(-60)
        let oldMarks = [
            SyncTombstone(kind: .conversation, id: chat.id, deletedAt: oldDeletedAt),
            SyncTombstone(kind: .memory, id: memory.id, deletedAt: oldDeletedAt),
            SyncTombstone(kind: .provider, id: provider.id, deletedAt: oldDeletedAt),
            SyncTombstone(kind: .readingAnnotation, id: annotation.id, deletedAt: oldDeletedAt),
            SyncTombstone(kind: .book, id: book.id, deletedAt: oldDeletedAt)
        ]
        _ = try BackupService.apply(.full(archive(tombstones: oldMarks)), to: context,
                                    knowledgeStore: PresetKnowledgeStore(fileURL: nil), tombstonePolicy: .enforce(reopened))
        XCTAssertEqual(try context.fetch(FetchDescriptor<Conversation>()).map(\.id), [chat.id])
        XCTAssertEqual(try context.fetch(FetchDescriptor<PersonalMemory>()).map(\.id), [memory.id])
        XCTAssertEqual(try context.fetch(FetchDescriptor<ProviderConfig>()).map(\.id), [provider.id])
        XCTAssertEqual(try context.fetch(FetchDescriptor<ReadingAnnotation>()).map(\.id), [annotation.id])
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookVolume>()).map(\.id), [book.id])

        let newerDeletedAt = now.addingTimeInterval(60)
        let newerMarks = oldMarks.map { SyncTombstone(kind: $0.kind, id: $0.id, deletedAt: newerDeletedAt) }
        _ = try BackupService.apply(.full(archive(tombstones: newerMarks)), to: context,
                                    knowledgeStore: PresetKnowledgeStore(fileURL: nil), tombstonePolicy: .enforce(reopened))
        XCTAssertTrue(try context.fetch(FetchDescriptor<Conversation>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<PersonalMemory>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<ProviderConfig>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<ReadingAnnotation>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookVolume>()).isEmpty)
    }

    func testSameArchiveBookReimportAfterOlderTombstonePreservesBookAndClearsTombstone() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SyncTombstoneStore(fileURL: dir.appendingPathComponent("tombstones.json"))
        let container = try makeContainer()
        let context = container.mainContext
        let cas = CASBlobStore(rootDirectory: dir.appendingPathComponent("cas", isDirectory: true))
        let t1 = Date(timeIntervalSince1970: second)
        let t2 = Date(timeIntervalSince1970: second + 60)
        let t3 = Date(timeIntervalSince1970: second + 120)
        let prepared = try PreparedBook(BookManuscript(title: "Guide", chapters: [BookChapter(title: "Ch1", text: "Original body")]), casStore: cas)
        let localBook = BookVolume(id: prepared.id, title: "Guide", chapterManifest: prepared.chapterManifest, byteCount: prepared.data.count, importedAt: t1)
        context.insert(localBook)
        try context.save()

        var incomingBook = try localBook.snapshot(includeChapters: true, casStore: cas)
        incomingBook.importedAt = t3
        let tombstone = SyncTombstone(kind: .book, id: localBook.id, deletedAt: t2)
        let incoming = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: t3, appVersion: "test",
                                     providers: [], presets: [], conversations: [], books: [incomingBook], tombstones: [tombstone])
        _ = try BackupService.apply(.full(incoming), to: context,
                                    knowledgeStore: PresetKnowledgeStore(fileURL: nil),
                                    tombstonePolicy: .enforce(store))
        let surviving = try context.fetch(FetchDescriptor<BookVolume>())
        XCTAssertEqual(surviving.map(\.id), [prepared.id])
        XCTAssertEqual(surviving.first?.importedAt, t3)
        XCTAssertNil(store.latestDeletion(kind: .book, id: prepared.id))
    }
}
