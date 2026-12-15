import SwiftData
import XCTest
@testable import iOSBox
import FugueCore

@MainActor
final class StudyCheckpointTests: XCTestCase {
    private func container() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func testEditingAnExistingGoalKeepsItsChatAndProtectsNewerEdits() throws {
        let database = try container()
        let context = database.mainContext
        let empty = StudyCheckpoint(goal: "  ")
        XCTAssertThrowsError(try empty.start(in: context) { Conversation() })
        let chat = try StudyCheckpoint(goal: "  Compare options  ").start(in: context) { Conversation() }
        XCTAssertEqual(try StudyCheckpoint.active(in: ModelContext(database))?.id, chat.id)
        let first = try XCTUnwrap(chat.assistanceSettings.studyCheckpoint)
        XCTAssertEqual(first.goal, "Compare options")
        XCTAssertTrue(first.exercise.contains(first.goal))
        XCTAssertThrowsError(try first.start(in: context) { Conversation() }, "Replaying an edited checkpoint must not create a clone")
        var change = first
        change.stickingPoint = "Count the best alternative"
        try change.save(to: chat, replacing: first, in: context)
        let latest = try XCTUnwrap(chat.assistanceSettings.studyCheckpoint)
        XCTAssertTrue(latest.exercise.contains(change.stickingPoint))
        change.nextQuestion = "What would you give up?"
        XCTAssertThrowsError(try change.save(to: chat, replacing: first, in: context))
        var focused = latest
        focused.nextQuestion = change.nextQuestion
        try focused.save(to: chat, replacing: latest, in: context)
        chat.recomputeSummary()
        XCTAssertEqual(chat.modeRaw, "study")
        let prompt = PromptAssembler.prepareMemory(conversation: chat, omitMemory: false, context: context)
        for text in [first.goal, change.stickingPoint, change.nextQuestion] { XCTAssertTrue(prompt.systemPrompt.contains(text)) }
        let message = ChatMessage(role: .user, content: "My first attempt")
        message.conversation = chat
        context.insert(message)
        try context.save()
        let fork = try ChatRuntime().mutations.forkConversation(upTo: message, in: chat, context: context)
        XCTAssertNotEqual(fork.id, chat.id)
        XCTAssertEqual(fork.modeRaw, "single")
        XCTAssertNil(fork.assistanceSettings.studyCheckpoint)
        XCTAssertFalse(PromptAssembler.prepareMemory(conversation: fork, omitMemory: false, context: context).systemPrompt.contains(first.goal))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Conversation>(predicate: #Predicate { $0.modeRaw == "study" })), 1)
    }

    func testBackupRestoresCheckpointAndLegacySettingsCannotUndoIt() throws {
        let database = try container()
        let context = database.mainContext
        let plan = StudyCheckpoint(goal: "Explain the tradeoff", stickingPoint: "The hidden cost", nextQuestion: "Compare A and B")
        let chat = try plan.start(in: context) { Conversation() }
        let checkpoint = try XCTUnwrap(chat.assistanceSettings.studyCheckpoint)
        let snapshot = BackupService.snapshot(chat, forExport: true)
        func archive(_ item: ConversationBackup) -> BackupArchive {
            .init(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now, appVersion: "",
                  providers: [], presets: [], conversations: [item])
        }
        let restored = try container()
        let backup = try JSONDecoder().decode(ConversationBackup.self, from: JSONEncoder().encode(snapshot))
        _ = try BackupService.apply(.full(archive(backup)), to: restored.mainContext)
        let saved = try XCTUnwrap(restored.mainContext.fetch(FetchDescriptor<Conversation>()).first)
        XCTAssertEqual(saved.assistanceSettings.studyCheckpoint, checkpoint)
        XCTAssertEqual(saved.modeRaw, "study")

        var legacy = snapshot
        legacy.assistanceSettings?.studyCheckpoint = nil
        legacy.systemPrompt = "An unrelated change"
        legacy.updatedAt = .now.addingTimeInterval(10)
        _ = try BackupService.apply(.full(archive(legacy)), to: restored.mainContext)
        XCTAssertEqual(saved.assistanceSettings.studyCheckpoint, checkpoint)
        XCTAssertNil(try JSONDecoder().decode(AssistanceSettings.self, from: Data("{}".utf8)).studyCheckpoint)
    }

    func testQuestionGeneratorUsesTheSelectedAccountOrAnAvailableDeviceModel() throws {
        let database = try container()
        let spec = ModelSpec(id: "tutor")
        let selected = ProviderConfig(name: "Selected", protocolType: .openAICompatible,
                                      baseURL: "http://127.0.0.1/v1", models: [spec])
        let other = ProviderConfig(name: "Other", protocolType: .openAICompatible,
                                   baseURL: "http://127.0.0.1/v1", models: [spec])
        database.mainContext.insert(selected)
        database.mainContext.insert(other)
        let chat = Conversation(primaryTarget: selected.makeTarget(for: spec))
        let priorPreference = AppPreferences.shared.preferOnDeviceUtilityTasks
        defer {
            AppPreferences.shared.preferOnDeviceUtilityTasks = priorPreference
            OnDeviceAssistantService.resetTestHooks()
        }
        AppPreferences.shared.preferOnDeviceUtilityTasks = false
        OnDeviceAssistantService.setTestHooks(availability: .unavailable, responder: nil)
        guard case .chatModel(let model) = StudyQuestionGenerator.available(for: chat, providers: [other, selected]) else {
            return XCTFail("Expected the selected account")
        }
        XCTAssertEqual(model.provider.id, selected.id)
        XCTAssertNil(StudyQuestionGenerator.available(for: chat, providers: [other]))
        OnDeviceAssistantService.setTestHooks(availability: .available, responder: nil)
        guard case .onDevice = StudyQuestionGenerator.available(for: chat, providers: []) else {
            return XCTFail("A device model can generate a question without a chat provider")
        }
        AppPreferences.shared.preferOnDeviceUtilityTasks = true
        guard case .onDevice = StudyQuestionGenerator.available(for: chat, providers: [selected]) else {
            return XCTFail("The device preference should apply even with a ready chat model")
        }
    }

    func testSuggestedQuestionUsesOnlyStudyFieldsAndKeepsTheOriginalUntilSaved() async throws {
        let database = try container()
        let context = database.mainContext
        let spec = ModelSpec(id: "study-tutor")
        let provider = ProviderConfig(name: "Tutor", protocolType: .openAICompatible,
                                      baseURL: "http://127.0.0.1/v1", models: [spec])
        context.insert(provider)
        let plan = StudyCheckpoint(goal: "Compare options", stickingPoint: "Identify the next best option",
                                   nextQuestion: "Which activity do you give up?")
        let chat = try plan.start(in: context) { Conversation(primaryTarget: provider.makeTarget(for: spec)) }
        let checkpoint = try XCTUnwrap(chat.assistanceSettings.studyCheckpoint)
        let privateMessage = ChatMessage(role: .user, content: "An unrelated personal note")
        privateMessage.conversation = chat
        context.insert(privateMessage)
        var response = "  You have an hour to work or swim. What is the cost of choosing work?  "
        var calls = 0
        let model = TaskModel(provider: provider, spec: spec) { request in
            calls += 1
            XCTAssertEqual(request.messages.count, 1)
            let fields = try? JSONDecoder().decode([String: String].self, from: Data(request.messages[0].content.utf8))
            XCTAssertEqual(fields, ["goal": plan.goal, "difficulty": plan.stickingPoint, "previousQuestion": plan.nextQuestion])
            XCTAssertTrue(request.messages[0].attachments.isEmpty)
            XCTAssertTrue(request.tools.isEmpty)
            return AsyncThrowingStream { stream in
                stream.yield(.contentDelta(response))
                stream.finish()
            }
        }
        let source = StudyQuestionGenerator.chatModel(model)
        let priorConsent = AppCompliance.hasAcceptedAIDisclosure()
        defer { AppCompliance.setAcceptedAIDisclosure(priorConsent) }
        AppCompliance.setAcceptedAIDisclosure(false)
        do {
            _ = try await source.question(for: checkpoint, conversationID: chat.id)
            XCTFail("A provider request needs consent")
        } catch is AppCompliance.ConsentRequired {}
        XCTAssertEqual(calls, 0)
        AppCompliance.setAcceptedAIDisclosure(true)
        let question = try await source.question(for: checkpoint, conversationID: chat.id)
        XCTAssertEqual(question, response.trimmingCharacters(in: .whitespacesAndNewlines))
        let charges = try context.fetch(FetchDescriptor<RequestRecord>())
        XCTAssertEqual(charges.map(\.conversationID), [chat.id])
        XCTAssertEqual(charges.first?.status, .succeeded)
        for unusable in ["  ", plan.nextQuestion, String(repeating: "x", count: StudyCheckpoint.maximumFieldLength + 1)] {
            response = unusable
            do {
                _ = try await source.question(for: checkpoint, conversationID: chat.id)
                XCTFail("An unusable question should not be offered")
            } catch is ModelTaskError {}
        }
        XCTAssertEqual(chat.assistanceSettings.studyCheckpoint, checkpoint)
    }
}
