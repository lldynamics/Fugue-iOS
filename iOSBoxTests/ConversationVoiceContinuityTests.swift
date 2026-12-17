import Foundation
import SwiftData
import XCTest
@testable import iOSBox
import FugueCore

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

    func testIncrementalCheckpointReordersLateSpeechAndExcludesCutOffReplyFromRecap() throws {
        let db = try database()
        let model = target()
        let chat = Conversation(primaryTarget: model)
        db.mainContext.insert(chat)
        try db.mainContext.save()
        let writer = ConversationVoiceWriter(chat: chat, target: model, context: db.mainContext)
        let store = LiveVoiceTranscriptStore()
        try store.rememberItem("late")
        try store.transcribe(item: "reply", role: .assistant, text: "Answer", replaceIfExisting: true, final: true)
        try store.persistChanges(to: writer)
        try store.transcribe(item: "late", role: .user, text: "Question", replaceIfExisting: true, final: true)
        try store.persistChanges(to: writer)
        try store.transcribe(item: "next", role: .user, text: "Thanks", replaceIfExisting: true, final: true)
        try store.persistChanges(to: writer)
        XCTAssertEqual(ConversationTree.activeMessages(in: chat).map(\.content), ["Question", "Answer", "Thanks"])
        store.markInterrupted(item: "reply")
        try store.persistChanges(to: writer)
        XCTAssertEqual(LiveVoiceRecap(store.lines).confirmed.map(\.text), ["Question", "Thanks"])
        XCTAssertEqual(chat.messages.count, 3)
        XCTAssertTrue(ConversationTree.activeMessages(in: chat)[1].assistanceMetadata.isExcludedFromContext)
    }

    func testRecapActionsRequireConfirmedUserWords() {
        let recap = LiveVoiceRecap([
            .init(role: .assistant, text: "我要看书。", isFinal: true),
            .init(role: .user, text: "我要练习口语。", isFinal: false),
            .init(role: .user, text: "我要去跑步。", interrupted: true, isFinal: true),
            .init(role: .user, text: "我会复习这段对话。", isFinal: true),
            .init(role: .user, text: "I'll practise after class.", isFinal: true)
        ])
        XCTAssertEqual(recap.possibleActions, ["我会复习这段对话", "I'll practise after class."])
    }

    func testVoicePreferencesSeparateFriendsAndProviders() {
        let first = LiveVoicePreferences.key(subject: "persona:first", backend: .gemini)
        XCTAssertNotEqual(first, LiveVoicePreferences.key(subject: "persona:second", backend: .gemini))
        XCTAssertNotEqual(first, LiveVoicePreferences.key(subject: "persona:first", backend: .openAI))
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

    func testPrivateFriendIdentitySurvivesDifferentVoiceModelAndRespectsMemoryReview() throws {
        let db = try database()
        let context = db.mainContext
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAIResponses,
                                      baseURL: "https://example.invalid/v1")
        let textModel = provider.makeTarget(for: ModelSpec(id: "text-fixture"))
        let voiceModel = provider.makeTarget(for: ModelSpec(id: "realtime-fixture"))
        let member = GroupMember(name: "Fixture friend", rolePrompt: "ROLE_FIXTURE",
                                 target: textModel).portableProfile
        let chat = Conversation(primaryTarget: textModel)
        chat.assistanceSettings.privatePersona = member
        context.insert(chat)
        let store = FriendMemoryStore(fileURL: nil, notifySyncChanges: false)
        let subject = try XCTUnwrap(FriendMemorySubject.from(member: member))
        _ = store.addEntry("FRIEND_MEMORY_FIXTURE", for: subject)
        let unrelated = FriendMemorySubject.persona(profileID: UUID(), name: "Other fixture")
        _ = store.addEntry("UNRELATED_MEMORY_FIXTURE", for: unrelated)

        func snapshot(omit: Bool = false, include: Bool = true) -> ConversationVoiceContext {
            ConversationVoiceContext(chat: chat, target: voiceModel, omitMemory: omit,
                                     selectedIDs: [], context: context, includeFriendMemory: include,
                                     friendMemoryStore: store)
        }
        XCTAssertNotEqual(textModel.id, voiceModel.id)
        let allowed = snapshot()
        XCTAssertTrue(allowed.instructions.contains("ROLE_FIXTURE"))
        XCTAssertTrue(allowed.friendMemoryText?.contains("FRIEND_MEMORY_FIXTURE") == true)
        XCTAssertFalse(allowed.instructions.contains("UNRELATED_MEMORY_FIXTURE"))
        for denied in [snapshot(omit: true), snapshot(include: false)] {
            XCTAssertTrue(denied.instructions.contains("ROLE_FIXTURE"))
            XCTAssertNil(denied.friendMemoryText)
            XCTAssertFalse(denied.instructions.contains("FRIEND_MEMORY_FIXTURE"))
        }
        store.setEnabled(false, for: subject)
        XCTAssertNil(snapshot().friendMemoryText)
        XCTAssertEqual(chat.primaryTarget?.id, textModel.id)
        XCTAssertEqual(chat.assistanceSettings.privatePersona?.profileID, member.profileID)
    }

    func testVoiceReviewRejectsChangedMemorySelectionBeforeApproval() throws {
        let db = try database()
        let context = db.mainContext
        let provider = ProviderConfig(name: "Synthetic service", protocolType: .openAIResponses,
                                      baseURL: "https://example.invalid/v1")
        let target = provider.makeTarget(for: ModelSpec(id: "voice-fixture"))
        let persona = GroupMember(name: "Friend", rolePrompt: "ROLE_FIXTURE", target: target).portableProfile
        let chat = Conversation(primaryTarget: target)
        chat.assistanceSettings.privatePersona = persona
        context.insert(chat)
        let store = FriendMemoryStore(fileURL: nil, notifySyncChanges: false)
        _ = store.addEntry("FRIEND_REVIEW_FIXTURE", for: try XCTUnwrap(FriendMemorySubject.from(member: persona)))
        let suite = "VoiceReviewFixture.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = AIConsentGate(defaults: defaults)
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: target.modelID, coaching: false)
        let now = Date()
        var includeMemory = true
        func snapshot() -> ConversationVoiceContext {
            ConversationVoiceContext(chat: chat, target: target, omitMemory: false, selectedIDs: [],
                                     context: context, includeFriendMemory: includeMemory,
                                     friendMemoryStore: store, now: now)
        }
        let reviewed = snapshot()
        var sent: [ConversationVoiceContext] = []
        gate.perform(recipients: [approval.recipient], automaticRecipients: [approval.disclosure],
                     automaticScopes: [approval.scope], isCurrent: { snapshot() == reviewed }) {
            sent.append(reviewed)
        }
        let pending = try XCTUnwrap(gate.pending)
        includeMemory = false
        gate.approve(pending.id)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(gate.requestChanged)
        XCTAssertFalse(AppCompliance.hasAcceptedAutomaticRecipients([approval.scope], defaults: defaults))
        let revised = snapshot()
        gate.perform(recipients: [approval.recipient], automaticRecipients: [approval.disclosure],
                     automaticScopes: [approval.scope], isCurrent: { snapshot() == revised }) {
            sent.append(revised)
        }
        gate.approve(try XCTUnwrap(gate.pending).id)
        XCTAssertEqual(sent.count, 1)
        XCTAssertNil(sent.first?.friendMemoryText)
        XCTAssertTrue(sent.first?.instructions.contains("ROLE_FIXTURE") == true)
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
