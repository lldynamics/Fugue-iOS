import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class BackupRecoveryMemoryReviewTests: XCTestCase {
    private func database() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func testReviewSeparatesNewChatsFromExistingOptInAndRestoredMemory() throws {
        let source = try database()
        let destination = try database()
        let incoming = Conversation(title: "New backup chat")
        let overlapping = Conversation(title: "Existing backup chat")
        let memory = PersonalMemory(content: "A synthetic memory")
        for chat in [incoming, overlapping] {
            chat.assistanceSettings.usePersonalMemory = true
            chat.assistanceSettings.scopedMemoryIDs = [memory.id]
            source.mainContext.insert(chat)
        }
        source.mainContext.insert(memory)
        try source.mainContext.save()

        let existing = Conversation(id: overlapping.id, title: "Local chat")
        existing.assistanceSettings.usePersonalMemory = true
        destination.mainContext.insert(existing)
        try destination.mainContext.save()

        let store = PresetKnowledgeStore(fileURL: nil)
        let archive = try BackupService.makeArchive(context: source.mainContext, knowledgeStore: store)
        let plan = try BackupRecoveryPlan(.plain(.full(archive)), in: destination.mainContext)
        let result = try plan.applyWithMemoryReview([.conversations, .memories], in: destination.mainContext, knowledgeStore: store)
        XCTAssertTrue(result.shouldOfferReview)
        XCTAssertEqual(result.newChatIDs, [incoming.id])
        XCTAssertEqual(result.summary.memories, 1)

        let restored = try destination.mainContext.fetch(FetchDescriptor<Conversation>())
        let imported = try XCTUnwrap(restored.first { $0.id == incoming.id })
        XCTAssertFalse(imported.assistanceSettings.usePersonalMemory)
        XCTAssertEqual(imported.assistanceSettings.scopedMemoryIDs, [memory.id])
        XCTAssertTrue(try XCTUnwrap(restored.first { $0.id == existing.id }).assistanceSettings.usePersonalMemory)
        XCTAssertEqual(try destination.mainContext.fetch(FetchDescriptor<PersonalMemory>()).map(\.id), [memory.id])

        let repeated = try plan.applyWithMemoryReview([.conversations, .memories], in: destination.mainContext, knowledgeStore: store)
        XCTAssertTrue(repeated.newChatIDs.isEmpty)
        XCTAssertFalse(repeated.shouldOfferReview)
    }

    func testMemoryEditsSaveImmediatelyAndUndoOnlyFailedField() throws {
        enum Expected: Error { case unavailable }
        let container = try database()
        let context = container.mainContext
        let chat = Conversation(title: "Restored chat")
        context.insert(chat)
        try context.save()
        var saves = 0
        try ChatMemorySettingEdit.apply(true, to: \.usePersonalMemory, in: chat) {
            saves += 1
            try context.save()
        }
        let savedScope = Set([UUID()])
        try ChatMemorySettingEdit.apply(Optional(savedScope), to: \.scopedMemoryIDs, in: chat) {
            saves += 1
            try context.save()
        }
        let fresh = ModelContext(container)
        let stored = try XCTUnwrap(fresh.fetch(FetchDescriptor<Conversation>()).first)
        XCTAssertEqual(saves, 2)
        XCTAssertTrue(stored.assistanceSettings.usePersonalMemory)
        XCTAssertEqual(stored.assistanceSettings.scopedMemoryIDs, savedScope)

        chat.title = "Pending title edit"
        chat.assistanceSettings.autoGenerateTitle = false
        XCTAssertThrowsError(try ChatMemorySettingEdit.apply(false, to: \.usePersonalMemory, in: chat) {
            throw Expected.unavailable
        })
        XCTAssertTrue(chat.assistanceSettings.usePersonalMemory)
        XCTAssertThrowsError(try ChatMemorySettingEdit.apply(nil, to: \.scopedMemoryIDs, in: chat) {
            throw Expected.unavailable
        })
        XCTAssertEqual(chat.assistanceSettings.scopedMemoryIDs, savedScope)
        XCTAssertEqual(chat.title, "Pending title edit")
        XCTAssertFalse(chat.assistanceSettings.autoGenerateTitle)
        XCTAssertTrue(context.hasChanges)
    }
}
