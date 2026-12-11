import Foundation
import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class ConversationVoiceContinuityTests: XCTestCase {
    private func database() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func target() -> ResolvedModelTarget {
        ProviderConfig(name: "Fixture", protocolType: .openAIResponses,
                       baseURL: "https://api.openai.com/v1").makeTarget(for: ModelSpec(id: "voice-fixture"))
    }

    func testSavedCallPreviewAndResumedContextSkipInterruptedTurns() throws {
        let db = try database()
        let context = db.mainContext
        let model = target()
        let chat = Conversation(primaryTarget: model)
        context.insert(chat)
        try context.save()

        let other = Conversation(primaryTarget: model)
        context.insert(other)
        try context.save()

        let finished = LiveVoiceLine(role: .user, text: "Next time, let's practise breakfast.", isFinal: true)
        let interrupted = LiveVoiceLine(role: .assistant, text: "Partial reply", interrupted: true)
        try ConversationVoiceWriter(chat: chat, target: model, context: context).save([finished, interrupted], ending: true)
        try ConversationVoiceWriter(chat: other, target: model, context: context).save([
            LiveVoiceLine(role: .user, text: "Other conversation", isFinal: true)
        ], ending: true)

        XCTAssertEqual(ConversationVoiceContext.lastSavedTranscript(in: chat)?.id, finished.id)
        let resumed = ConversationVoiceContext(chat: chat, target: model, omitMemory: true, selectedIDs: [], context: context)
        XCTAssertTrue(resumed.history.contains { $0.text == finished.text })
        XCTAssertFalse(resumed.history.contains { $0.text.contains(interrupted.text) })
        XCTAssertFalse(resumed.history.contains { $0.text == "Other conversation" })

        let marker = try XCTUnwrap(ConversationVoiceContext.lastSavedTranscript(in: chat))
        let encoded = try JSONEncoder().encode(marker.assistanceMetadata)
        XCTAssertEqual(try JSONDecoder().decode(AssistanceMetadata.self, from: encoded).isLiveVoiceTranscript, true)
        XCTAssertNil(try JSONDecoder().decode(AssistanceMetadata.self, from: Data("{}".utf8)).isLiveVoiceTranscript)
    }

    func testPersonalMemoryReviewReportsOnlyActuallyPreparedEntries() throws {
        let db = try database()
        let context = db.mainContext
        let model = target()
        let chat = Conversation(primaryTarget: model)
        let selected = PersonalMemory(content: "Read slowly")
        let disabled = PersonalMemory(content: "Hidden fact", isEnabled: false)
        let outOfScope = PersonalMemory(content: "Other topic")
        context.insert(chat)
        [selected, disabled, outOfScope].forEach { context.insert($0) }
        chat.assistanceSettings.scopedMemoryIDs = [selected.id, disabled.id]
        try context.save()

        let requested = Set([selected.id, disabled.id, outOfScope.id])
        XCTAssertEqual(ConversationVoiceContext(chat: chat, target: model, omitMemory: false,
                                                selectedIDs: requested, context: context).personalMemoryCount, 0)
        chat.assistanceSettings.usePersonalMemory = true
        let prepared = ConversationVoiceContext(chat: chat, target: model, omitMemory: false,
                                                selectedIDs: requested, context: context)
        XCTAssertEqual(prepared.personalMemoryCount, 1)
        XCTAssertTrue(prepared.instructions.contains(selected.content))
        XCTAssertFalse(prepared.instructions.contains(disabled.content))
        XCTAssertFalse(prepared.instructions.contains(outOfScope.content))
        XCTAssertEqual(ConversationVoiceContext(chat: chat, target: model, omitMemory: true,
                                                selectedIDs: requested, context: context).personalMemoryCount, 0)
    }
}
