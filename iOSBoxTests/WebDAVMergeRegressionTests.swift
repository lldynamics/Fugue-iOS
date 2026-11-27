import Foundation
import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class WebDAVMergeRegressionTests: XCTestCase {
    private func database() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
    }

    func testDisjointOfflineEditsMergeWithLegacyArchiveAndAfterRestart() throws {
        let a = try database()
        let b = try database()
        let bindingsA = PresetKnowledgeStore(fileURL: nil)
        let bindingsB = PresetKnowledgeStore(fileURL: nil)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ledgerURL = folder.appendingPathComponent("deletions.json")
        let aLedger = SyncTombstoneStore(fileURL: ledgerURL)
        let bLedger = SyncTombstoneStore(fileURL: nil)
        let preset = AssistantPreset(name: "Assistant", systemPrompt: "baseline")
        let provider = ProviderConfig(name: "Local", protocolType: .openAICompatible, baseURL: "http://localhost",
                                      models: [ModelSpec(id: "fixture")])
        let person = GroupMember(name: "Person", rolePrompt: "baseline", target: provider.makeTarget(for: provider.models[0]))
        let profile = try PersonaLibrary.save(person, in: a.mainContext)
        a.mainContext.insert(preset)
        try a.mainContext.save()
        let seed = try BackupService.makeArchive(context: a.mainContext, knowledgeStore: bindingsA)
        try aLedger.profileBaselines.record(SyncProfileBaseline(archive: seed), scope: "default")
        _ = try BackupService.apply(.full(seed), to: b.mainContext, knowledgeStore: bindingsB, tombstonePolicy: .enforce(bLedger))

        preset.systemPrompt = "A private offline edit"
        let volumeID = UUID()
        try bindingsA.setBindings(volumes: [volumeID], memories: nil, for: preset.id) { try a.mainContext.save() }
        var revisedPerson = try profile.member()
        revisedPerson.rolePrompt = "Role from A"
        _ = try PersonaLibrary.save(revisedPerson, in: a.mainContext)

        let presetB = try XCTUnwrap(b.mainContext.fetch(FetchDescriptor<AssistantPreset>()).first)
        let profileB = try XCTUnwrap(b.mainContext.fetch(FetchDescriptor<PersonaProfile>()).first)
        presetB.name = "Name from B"
        try bindingsB.setBindings(volumes: [], memories: [], for: presetB.id) { try b.mainContext.save() }
        var personB = try profileB.member()
        personB.name = "Person renamed on B"
        _ = try PersonaLibrary.save(personB, in: b.mainContext)
        let remote = try BackupService.makeArchive(context: b.mainContext, knowledgeStore: bindingsB)
        let data = try BackupService.encode(remote)
        let restoredLedger = SyncTombstoneStore(fileURL: ledgerURL)
        let summary = try BackupService.apply(try BackupService.decode(data), to: a.mainContext, knowledgeStore: bindingsA,
                                              tombstonePolicy: .enforce(restoredLedger))
        XCTAssertEqual(preset.name, "Name from B")
        XCTAssertEqual(preset.systemPrompt, "A private offline edit")
        XCTAssertEqual(bindingsA.volumeIDs(for: preset.id), [volumeID])
        XCTAssertEqual(try bindingsA.readableBindings()[PresetKnowledgeStore.memoryKey(preset.id)], [])
        XCTAssertEqual(try profile.member().name, "Person renamed on B")
        XCTAssertEqual(try profile.member().rolePrompt, "Role from A")
        XCTAssertTrue(summary.keptLocalProfileChanges)
        XCTAssertEqual(summary.profileConflictCopies, 0)

        let merged = try BackupService.makeArchive(context: a.mainContext, knowledgeStore: bindingsA)
        _ = try BackupService.apply(.full(merged), to: b.mainContext, knowledgeStore: bindingsB, tombstonePolicy: .enforce(bLedger))
        XCTAssertEqual(presetB.systemPrompt, preset.systemPrompt)
        XCTAssertEqual(bindingsB.volumeIDs(for: presetB.id), [volumeID])
        XCTAssertEqual(try profileB.member(), try profile.member())
    }

    func testConcurrentPresetAndPersonaConflictsRetainRemoteCopiesAndRetryIsIdempotent() throws {
        let db = try database()
        let context = db.mainContext
        let bindings = PresetKnowledgeStore(fileURL: nil)
        let ledger = SyncTombstoneStore(fileURL: nil)
        let preset = AssistantPreset(name: "Preset", systemPrompt: "initial")
        context.insert(preset)
        let provider = ProviderConfig(name: "Local", protocolType: .openAICompatible, baseURL: "http://localhost",
                                      models: [ModelSpec(id: "fixture")])
        let profile = try PersonaLibrary.save(GroupMember(name: "Person", rolePrompt: "initial",
                                                         target: provider.makeTarget(for: provider.models[0])), in: context)
        let seed = try BackupService.makeArchive(context: context, knowledgeStore: bindings)
        try ledger.profileBaselines.record(SyncProfileBaseline(archive: seed), scope: "default")
        preset.systemPrompt = "local"
        var member = try profile.member()
        member.rolePrompt = "local"
        _ = try PersonaLibrary.save(member, in: context)
        var remote = seed
        remote.presets[0].systemPrompt = "remote"
        remote.presets[0].knowledgeVolumeIDs = [UUID()]
        remote.personaProfiles?[0].rolePrompt = "remote"
        let manual = try BackupService.apply(.full(remote), to: context, knowledgeStore: bindings)
        XCTAssertEqual(manual.profileConflictCopies, 0)
        XCTAssertEqual(preset.systemPrompt, "local")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PersonaProfile>()), 1)
        let first = try BackupService.apply(.full(remote), to: context, knowledgeStore: bindings, tombstonePolicy: .enforce(ledger))
        XCTAssertEqual(first.profileConflictCopies, 2)
        let retry = try BackupService.apply(.full(remote), to: context, knowledgeStore: bindings, tombstonePolicy: .enforce(ledger))
        XCTAssertEqual(retry.profileConflictCopies, 0)
        let all = try context.fetch(FetchDescriptor<AssistantPreset>())
        XCTAssertEqual(all.count, 2)
        let copy = try XCTUnwrap(all.first { $0.id != preset.id })
        XCTAssertEqual(copy.systemPrompt, "remote")
        XCTAssertEqual(bindings.volumeIDs(for: copy.id), remote.presets[0].knowledgeVolumeIDs)
        XCTAssertTrue(bindings.volumeIDs(for: preset.id).isEmpty)
        let people = try context.fetch(FetchDescriptor<PersonaProfile>())
        XCTAssertEqual(Set(try people.map { try $0.member().rolePrompt }), ["local", "remote"])
    }

    func testMessageDeletionAndBranchReplacementSurviveRoundTripWithOfflineSibling() async throws {
        let db = try database()
        let peer = try database()
        let context = db.mainContext
        let chat = Conversation(title: "Branches")
        let provider = ProviderConfig(name: "Local", protocolType: .openAICompatible, baseURL: "http://localhost",
                                      models: [ModelSpec(id: "fixture")])
        chat.primaryTarget = provider.makeTarget(for: provider.models[0])
        context.insert(chat)
        context.insert(provider)
        func append(_ role: MessageRole, _ text: String, after parent: UUID, index: Int) -> ChatMessage {
            let message = ChatMessage(role: role, content: text, sortIndex: index)
            message.parentMessageID = parent
            message.conversation = chat
            context.insert(message)
            return message
        }
        let root = append(.user, "root", after: ConversationTree.virtualRootID, index: 1)
        let middle = append(.assistant, "delete", after: root.id, index: 2)
        let old = append(.user, "replace", after: middle.id, index: 3)
        let answer = append(.assistant, "old answer", after: old.id, index: 4)
        let oldID = old.id, middleID = middle.id, answerID = answer.id
        chat.activeLeafMessageID = answerID
        try context.save()
        let before = try BackupService.makeArchive(context: context)
        let peerLedger = SyncTombstoneStore(fileURL: nil)
        _ = try BackupService.apply(.full(before), to: peer.mainContext, tombstonePolicy: .enforce(peerLedger))
        let peerChat = try XCTUnwrap(peer.mainContext.fetch(FetchDescriptor<Conversation>()).first)
        let extra = ChatMessage(role: .user, content: "offline sibling", sortIndex: 6)
        extra.parentMessageID = middleID
        peer.mainContext.insert(extra)
        extra.conversation = peerChat
        try peer.mainContext.save()
        let engine = ChatEngine(stream: { _ in AsyncThrowingStream { $0.yield(.contentDelta("replacement")); $0.finish() } })
        await engine.deleteSingleMessage(middle, in: chat, context: context)
        let sent = await engine.editUserMessageAndResend(userMessage: old, newText: "revised", in: chat,
                                                         providers: [provider], context: context)
        XCTAssertEqual(sent, .sent)
        await engine.stopGenerationAndWait(for: chat.id)
        let after = try BackupService.makeArchive(context: context)
        XCTAssertEqual(Set(after.conversations[0].messageChanges?.filter { $0.value.deleted }.map(\.key) ?? []),
                       Set([middleID, oldID, answerID]))
        _ = try BackupService.apply(.full(after), to: peer.mainContext, tombstonePolicy: .enforce(peerLedger))
        XCTAssertEqual(extra.parentMessageID, root.id)
        XCTAssertTrue(peerChat.messages.contains { $0.content == "revised" })
        XCTAssertFalse(peerChat.messages.contains { [middleID, oldID, answerID].contains($0.id) })
        _ = try BackupService.apply(.full(before), to: context, tombstonePolicy: .enforce(SyncTombstoneStore(fileURL: nil)))
        XCTAssertFalse(chat.messages.contains { [middleID, oldID, answerID].contains($0.id) })
    }
}
