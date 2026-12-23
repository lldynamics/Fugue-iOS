import XCTest
import SwiftData
import FugueCore
import FuguePersistence
@testable import iOSBox

@MainActor
final class RepairBatch3Tests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func testOutboxKeepsNewestAcrossOperationsAndSkipsMemoryOnly() throws {
        let id = UUID()
        let newest = Date()
        let old = newest.addingTimeInterval(-120)
        let ram = try database()
        try PendingSyncDeletions.stageRestorations([(.preset, id)], in: ram.mainContext, at: old)
        XCTAssertFalse(ram.mainContext.hasChanges)
        let dir = try TestStoreDirectory.make()
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let db = try ModelContainer(for: schema, configurations: ModelConfiguration(
            schema: schema, url: dir.appendingPathComponent("outbox.store"), cloudKitDatabase: .none))
        let context = db.mainContext
        try PendingSyncDeletions.stageRestorations([(.preset, id)], in: context, at: newest)
        try PendingSyncDeletions.stage(kind: .preset, id: id, in: context, at: old)
        try context.save()
        let rows = try context.fetch(FetchDescriptor<PendingSyncEntityDeletion>())
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.kindRaw, "restore/preset")
        try PendingSyncDeletions.stage(kind: .preset, id: id, in: context, at: newest.addingTimeInterval(3))
        try PendingSyncDeletions.stagePeerRestorations([.init(key: .init(kind: .preset, id: id), at: old)], in: context)
        try context.save()
        XCTAssertEqual(rows.first?.kindRaw, "preset")
    }

    func testCorruptSettingsDoNotAdvanceEpochOrChangeMode() throws {
        let chat = Conversation()
        let bytes = Data("bad".utf8)
        chat.assistanceSettingsData = bytes
        chat.modeRaw = "study"
        let epoch = chat.memoryAuthorizationEpoch
        var settings = chat.assistanceSettings
        settings.usePersonalMemory.toggle()
        XCTAssertThrowsError(try chat.setAssistanceSettings(settings))
        chat.assistanceSettings = settings
        XCTAssertEqual(chat.assistanceSettingsData, bytes)
        XCTAssertEqual(chat.memoryAuthorizationEpoch, epoch)
        XCTAssertEqual(chat.modeRaw, "study")
    }

    func testTombstonedChainLinksBackToSurvivingAncestor() throws {
        let db = try database(), target = try database()
        let c = Conversation()
        db.mainContext.insert(c)
        var parent = ConversationTree.virtualRootID
        var ids = [UUID]()
        for i in 0...3 {
            let m = ChatMessage(role: .user, content: "m\(i)", sortIndex: i)
            m.parentMessageID = parent
            m.conversation = c
            db.mainContext.insert(m)
            parent = m.id
            ids.append(parent)
        }
        try db.mainContext.save()
        let knowledge = PresetKnowledgeStore(fileURL: nil)
        var backup = try BackupService.makeArchive(context: db.mainContext, knowledgeStore: knowledge)
        let deletion = MessagePresenceChange(time: Date().timeIntervalSince1970, deleted: true)
        backup.conversations[0].messageChanges = [ids[1]: deletion, ids[2]: deletion]
        _ = try BackupService.apply(.full(backup), to: target.mainContext, knowledgeStore: knowledge,
                                    tombstonePolicy: .enforce(SyncTombstoneStore(fileURL: nil)))
        let rows = try target.mainContext.fetch(FetchDescriptor<ChatMessage>())
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.id == ids[3] }?.parentMessageID, ids[0])
    }

    func testReparentingCycleWithoutNewMessagesRollsBack() throws {
        let db = try database()
        let ctx = db.mainContext
        let chat = Conversation()
        ctx.insert(chat)
        let a = ChatMessage(role: .user, content: "a", sortIndex: 0)
        let b = ChatMessage(role: .user, content: "b", sortIndex: 1)
        let c = ChatMessage(role: .user, content: "c", sortIndex: 2)
        a.parentMessageID = ConversationTree.virtualRootID
        b.parentMessageID = a.id
        c.parentMessageID = b.id
        for message in [a, b, c] {
            message.conversation = chat
            ctx.insert(message)
        }
        try ctx.save()
        let knowledge = PresetKnowledgeStore(fileURL: nil)
        var archive = try BackupService.makeArchive(context: ctx, knowledgeStore: knowledge)
        archive.conversations[0].messageChanges = [a.id: .init(time: Date().timeIntervalSince1970, deleted: true)]
        archive.conversations[0].messages.removeAll { $0.id == a.id }
        for index in archive.conversations[0].messages.indices {
            archive.conversations[0].messages[index].parentMessageID =
                archive.conversations[0].messages[index].id == b.id ? c.id : ConversationTree.virtualRootID
        }
        XCTAssertThrowsError(try BackupService.apply(.full(archive), to: ctx, knowledgeStore: knowledge,
                                                     tombstonePolicy: .enforce(SyncTombstoneStore(fileURL: nil))))
        XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<ChatMessage>()), 3)
        XCTAssertEqual(b.parentMessageID, a.id)
    }

    func testReplyMergeRejectsOverflowBeforeReplacingLocalHistory() throws {
        let db = try database()
        let c = Conversation()
        db.mainContext.insert(c)
        let m = ChatMessage(role: .assistant, content: "current")
        m.conversation = c
        db.mainContext.insert(m)
        try db.mainContext.save()
        let backup = try BackupService.makeArchive(context: db.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        var incoming = try XCTUnwrap(backup.conversations.first?.messages.first)
        incoming.content = "peer"
        var meta = AssistanceMetadata()
        for i in 0..<BackupArchiveValidator.maximumRevisionsPerMessage {
            var revision = ConversationMutator.snapshotRevision(of: m)
            revision.content = "rev\(i)"
            meta.revisions.append(revision)
        }
        XCTAssertThrowsError(try BackupEntityMergers.mergeReplies(incoming, into: m, metadata: &meta, requests: [:]))
        XCTAssertEqual(meta.revisions.count, BackupArchiveValidator.maximumRevisionsPerMessage)
        XCTAssertEqual(m.content, "current")
    }

    func testManualRestoreSurvivesReplayedFriendClearAndDeletion() throws {
        let s = FriendMemorySubject.persona(profileID: UUID(), name: "example")
        let store = FriendMemoryStore(fileURL: nil)
        let e = try XCTUnwrap(store.addEntry("entry", for: s))
        store.updateRelationshipSummary("summary", for: s)
        let backup = try XCTUnwrap(store.exportState())
        store.deleteEntry(id: e.id, for: s)
        store.clearMemories(for: s)
        let cleared = try XCTUnwrap(store.exportState())
        try store.mergeImported(backup)
        try store.mergeImported(cleared, enforcingTombstones: true)
        XCTAssertEqual(store.record(for: s).entries.map(\.id), [e.id])
        XCTAssertEqual(store.record(for: s).relationshipSummary, "summary")
    }

    func testLearningWriteFailureRestoresLastSavedState() throws {
        let root = try TestStoreDirectory.make()
        let dir = root.appendingPathComponent("learning")
        let runtime = CoachRuntime(fileURL: dir.appendingPathComponent("coach.json"))
        let friend = FriendMemoryStore(fileURL: dir.appendingPathComponent("friend.json"))
        runtime.updateTutorNotes("committed")
        try FileManager.default.moveItem(at: dir, to: root.appendingPathComponent("before"))
        try Data().write(to: dir)
        runtime.updateTutorNotes("failed")
        XCTAssertNotNil(runtime.storageError)
        XCTAssertEqual(runtime.memory.tutorNotes, "committed")
        XCTAssertNil(friend.addEntry("failed", for: .persona(profileID: UUID(), name: "A")))
        let cards = CoachReviewCardStore()
        var card = CoachReviewCard(expression: "test", quote: "", note: "before")
        let later = card.updatedAt.addingTimeInterval(10)
        cards.upsert(card)
        card.note = "after"
        cards.upsert(card, now: later)
        XCTAssertEqual(cards.reviewCards.first?.updatedAt, later)
    }

    func testRecoveryPreservesConflictAndRestoresOriginal() throws {
        let root = try TestStoreDirectory.make()
        let store = root.appendingPathComponent("main.store")
        let folder = root.appendingPathComponent("StoreBackup-fixture")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: folder.appendingPathComponent("main.store"))
        try Data("replacement".utf8).write(to: store)
        try Data("StoreBackup-fixture".utf8).write(to: root.appendingPathComponent(".main.store.archive-in-progress"))
        try PersistenceController.restoreInterruptedArchive(at: store)
        XCTAssertEqual(try Data(contentsOf: store), Data("original".utf8))
        let other = try XCTUnwrap(try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("RecoveryConflict-") })
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("main.store")), Data("replacement".utf8))
        XCTAssertNoThrow(try PersistenceController.restoreInterruptedArchive(at: store))
    }
}
