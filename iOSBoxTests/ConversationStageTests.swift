import SwiftData
import XCTest
@testable import iOSBox
import FugueCore

@MainActor
final class ConversationStageTests: XCTestCase {
    private func container() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func add(_ text: String, to chat: Conversation, answer: Bool = false) -> ChatMessage {
        let message = ChatMessage(role: answer ? .assistant : .user, content: text, sortIndex: chat.messages.count)
        message.conversation = chat
        chat.modelContext?.insert(message)
        return message
    }

    func testScopeUsesBoundedActiveTextAndRejectsStaleBranchAndChangedMessages() throws {
        let db = try container()
        let chat = Conversation()
        db.mainContext.insert(chat)
        _ = add("prior topic", to: chat)
        let divider = add("divider", to: chat)
        divider.assistanceMetadata.isContextDivider = true
        add("private", to: chat).assistanceMetadata.isExcludedFromContext = true
        add("stream", to: chat, answer: true).isStreaming = true
        let user = add("visible", to: chat)
        user.assistanceMetadata.quotedExcerpt = "quoted private material"
        let answer = add("Decision\nNext steps\n- Review", to: chat, answer: true)
        answer.reasoningContent = "hidden"
        let snapshot = StageSnapshot.capture(chat)
        XCTAssertEqual(snapshot.entries.map(\.text), [user.content, answer.content])
        XCTAssertEqual(snapshot.excerptDraft.nextSteps, "Review")
        answer.content = "Revised"
        XCTAssertFalse(snapshot.isCurrent(in: chat))
        XCTAssertThrowsError(try ConversationStage.save(.init(conclusions: "changed"), replacing: nil, snapshot: snapshot,
                                                        in: chat, context: db.mainContext))
        for index in 0..<30 { _ = add(String(index), to: chat) }
        _ = add(String(repeating: "汉", count: 2_000), to: chat)
        let bounded = StageSnapshot.capture(chat)
        XCTAssertEqual(bounded.entries.count, 24)
        XCTAssertEqual(bounded.entries.last?.text.count, 1_000)
        let link = StageSnapshot.capture(chat, ids: [answer.id])
        XCTAssertEqual(link.entries.first?.text, answer.content)
        answer.assistanceMetadata.isExcludedFromContext = true
        XCTAssertFalse(link.isCurrent(in: chat))
    }

    func testSavingEditingAndNewDraftDoNotCopyRequestsOrHistory() throws {
        let db = try container()
        let context = db.mainContext
        let chat = Conversation(systemPrompt: "private")
        context.insert(chat)
        let text = add("new task", to: chat)
        let snapshot = StageSnapshot.capture(chat)
        let first = try ConversationStage.save(.init(openQuestions: " pending "), replacing: nil, snapshot: snapshot,
                                               in: chat, context: context)
        XCTAssertEqual(first.notes.openQuestions, "pending")
        let last = try ConversationStage.save(.init(conclusions: "agreed", nextSteps: "review"),
                                              replacing: first, snapshot: snapshot, in: chat, context: context)
        XCTAssertEqual(last.id, first.id)
        XCTAssertThrowsError(try ConversationStage.save(first.notes, replacing: first, snapshot: snapshot,
                                                        in: chat, context: context))
        XCTAssertEqual(ConversationStage.merged([last], [first]), [last])
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatDraftStore(directory: directory)
        let newChat = try last.newDraft(from: chat, in: context, store: store)
        XCTAssertNotEqual(chat.id, newChat.id)
        XCTAssertEqual(try store.load(newChat.id).text, last.notes.text)
        XCTAssertTrue(newChat.messages.isEmpty)
        XCTAssertTrue(newChat.systemPrompt.isEmpty)
        XCTAssertFalse(newChat.assistanceSettings.usePersonalMemory)
        XCTAssertEqual(chat.messages.map(\.id), [text.id])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RequestRecord>()), 0)
        XCTAssertEqual(chat.assistanceSettings.stageSummaries, [last])
        let removed = try ConversationStage.save(.init(), replacing: last, snapshot: snapshot,
                                                in: chat, context: context, deleting: true)
        XCTAssertEqual(ConversationStage.merged([last], [removed]), [removed])
        XCTAssertThrowsError(try last.newDraft(from: chat, in: context, store: store))
    }

    func testRecoveryForkClearAndUndoKeepSummariesOnOriginalChat() throws {
        let db = try container()
        let context = db.mainContext
        let chat = Conversation()
        context.insert(chat)
        let question = add("Question", to: chat)
        _ = add("Answer", to: chat, answer: true)
        let stage = try ConversationStage.save(.init(conclusions: "Done"), replacing: nil,
                                               snapshot: .capture(chat), in: chat, context: context)
        let fork = try ChatRuntime().mutations.forkConversation(upTo: question, in: chat, context: context)
        XCTAssertNil(fork.assistanceSettings.stageSummaries)
        let saved = try BackupService.clearMessages(in: chat, context: context)
        XCTAssertNil(chat.assistanceSettings.stageSummaries)
        try BackupService.undoClear(saved, in: context)
        XCTAssertEqual(chat.assistanceSettings.stageSummaries, [stage])
        try BackupService.undoClear(saved, in: context)
        let reopened = ModelContext(db)
        let record = try XCTUnwrap(reopened.fetch(FetchDescriptor<Conversation>()).first { $0.id == chat.id })
        XCTAssertEqual(record.assistanceSettings.stageSummaries, [stage])
        XCTAssertNil(try JSONDecoder().decode(AssistanceSettings.self, from: Data("{}".utf8)).stageSummaries)
    }

    func testModelRequiresConsentAndOnlySeesPreviewedTextAndRecordsUsage() async throws {
        let db = try container()
        let context = db.mainContext
        let spec = ModelSpec(id: "progress")
        let provider = ProviderConfig(name: "Test", protocolType: .openAICompatible,
                                      baseURL: "http://127.0.0.1/v1", models: [spec])
        context.insert(provider)
        let chat = Conversation(primaryTarget: provider.makeTarget(for: spec))
        context.insert(chat)
        add("skip me", to: chat).assistanceMetadata.isExcludedFromContext = true
        let message = add("public", to: chat, answer: true)
        message.reasoningContent = "skip reasoning"
        let source = StageSnapshot.capture(chat)
        var calls = 0
        let model = TaskModel(provider: provider, spec: spec) { request in
            calls += 1
            let input = request.messages.first?.content ?? ""
            let values = try? JSONDecoder().decode([[String: String]].self, from: Data(input.utf8))
            XCTAssertEqual(values, [["role": "assistant", "text": "public"]])
            XCTAssertTrue(request.tools.isEmpty)
            return AsyncThrowingStream { stream in
                stream.yield(.contentDelta(#"{"conclusions":"ok","openQuestions":"","nextSteps":"check"}"#))
                stream.finish()
            }
        }
        let prior = AppCompliance.hasAcceptedAIDisclosure()
        defer { AppCompliance.setAcceptedAIDisclosure(prior) }
        AppCompliance.setAcceptedAIDisclosure(false)
        do {
            _ = try await source.generate(for: chat, using: model)
            XCTFail("Missing consent")
        } catch is AppCompliance.ConsentRequired {}
        XCTAssertEqual(calls, 0)
        AppCompliance.setAcceptedAIDisclosure(true)
        let notes = try await source.generate(for: chat, using: model)
        XCTAssertEqual(notes.conclusions, "ok")
        XCTAssertNil(chat.assistanceSettings.stageSummaries)
        XCTAssertEqual(try context.fetch(FetchDescriptor<RequestRecord>()).map(\.conversationID), [chat.id])
        message.content = "edited"
        do {
            _ = try await source.generate(for: chat, using: model)
            XCTFail("Stale source")
        } catch is AppCompliance.RequestChanged {}
        XCTAssertEqual(calls, 1)
    }

    func testNextStepsAreEditableAndNeverPreselected() {
        let items = MeetingActionItem.stageItems("Review\n- Publish\n- [x] Done\n2. Follow up")
        XCTAssertEqual(items.map(\.title), ["Review", "Publish", "Follow up"])
        XCTAssertTrue(items.allSatisfy { !$0.selected })
    }

    func testReusedReplyIDRequiresReviewEvenWhenOnlyTailChanged() throws {
        let db = try container()
        let context = db.mainContext
        let chat = Conversation()
        context.insert(chat)
        let reply = add(String(repeating: "same", count: 400), to: chat, answer: true)
        let before = StageSnapshot.capture(chat)
        let stage = try ConversationStage.save(.init(conclusions: "Decision"), replacing: nil,
                                              snapshot: before, in: chat, context: context)
        reply.content += " revised"
        let after = StageSnapshot.capture(chat)
        XCTAssertEqual(before.entries.first?.text, after.entries.first?.text)
        XCTAssertNotEqual(before.version, after.version)
        XCTAssertThrowsError(try stage.newDraft(from: chat, in: context))
        let confirmed = try ConversationStage.save(stage.notes, replacing: stage, snapshot: after, in: chat, context: context)
        XCTAssertEqual(confirmed.sourceVersion, after.version)
        XCTAssertNotEqual(confirmed.revision, stage.revision)
    }

    func testStageDeleteWorksAfterDividerAndNewDraftAppliesProjectDefaults() throws {
        let db = try container()
        let context = db.mainContext
        let localBook = BookVolume(id: UUID(), title: "Book", chapterManifest: [])
        let missingBookID = UUID()
        context.insert(localBook)
        let project = ChatProject(name: "Research", instruction: "Cite sources", notes: "Shared notes", bookIDs: [localBook.id, missingBookID])
        let chat = Conversation(title: "Topic")
        chat.assistanceSettings.project = project
        context.insert(chat)
        _ = add("Question", to: chat)
        _ = add("Answer", to: chat, answer: true)
        try context.save()

        let stage = try ConversationStage.save(.init(conclusions: "Key point"), replacing: nil,
                                               snapshot: .capture(chat), in: chat, context: context)
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatDraftStore(directory: dir)
        let draftChat = try stage.newDraft(from: chat, in: context, store: store)
        XCTAssertEqual(draftChat.systemPrompt, "Cite sources")
        XCTAssertEqual(draftChat.assistanceSettings.knowledgeVolumeIDs, [localBook.id])
        XCTAssertFalse(draftChat.assistanceSettings.usePersonalMemory)
        XCTAssertEqual(draftChat.assistanceSettings.project, project)

        let divider = add("divider", to: chat)
        divider.assistanceMetadata.isContextDivider = true
        try context.save()
        XCTAssertTrue(StageSnapshot.capture(chat, ids: stage.sourceIDs).entries.isEmpty)
        let deleted = try ConversationStage.delete(stage, in: chat, context: context)
        XCTAssertEqual(deleted.notes, .init())
        XCTAssertEqual(chat.assistanceSettings.stageSummaries?.first(where: { $0.id == stage.id })?.notes, .init())
    }
}
