import XCTest
import SwiftData
@testable import iOSBox
import FugueCore
import FuguePersistence

@MainActor
final class ChatRuntimeLifecycleTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = container.mainContext
    }

    override func tearDown() async throws {
        context = nil
        container = nil
    }

    /// A remote provider with no API key in the Keychain: the engine fails fast with a
    /// "missing key" error and never touches the network, which makes it ideal for
    /// exercising the generation lifecycle deterministically.
    private func makeConversationWithKeylessProvider() -> (Conversation, [ProviderConfig]) {
        let provider = ProviderConfig(
            name: "Remote",
            protocolType: .openAICompatible,
            baseURL: "https://api.example.com/v1",
            models: [ModelSpec(id: "test-model")]
        )
        context.insert(provider)
        let conversation = Conversation(primaryTarget: provider.makeTarget(for: provider.models[0]))
        context.insert(conversation)
        try? context.save()
        return (conversation, [provider])
    }

    func testRetiredRoundtableRejectsNewActionsAndKeepsExportableHistory() async throws {
        let (conversation, providers) = makeConversationWithKeylessProvider()
        conversation.rename(to: "Legacy roundtable")
        conversation.assistanceSettings.isGroupMode = true
        let question = ChatMessage(role: .user, content: "Original synthetic question", sortIndex: 0)
        let reply = ChatMessage(role: .assistant, content: "Original synthetic reply", sortIndex: 1)
        context.insert(question)
        context.insert(reply)
        question.conversation = conversation
        reply.conversation = conversation
        reply.parentMessageID = question.id
        conversation.activeLeafMessageID = reply.id
        try context.save()
        let runtime = ChatRuntime()
        XCTAssertTrue(conversation.isGroupMode)
        XCTAssertFalse(AppPreferences.shared.showsGroupChat)
        XCTAssertFalse(conversation.canLinkAsFriend)

        XCTAssertEqual(runtime.turns.sendUserMessage(text: "New input", attachments: [], in: conversation,
            providers: providers, context: context), .noAvailableModel)
        let edited = await runtime.turns.editUserMessageAndResend(userMessage: question, newText: "Edit",
            in: conversation, providers: providers, context: context)
        XCTAssertEqual(edited, .noAvailableModel)
        runtime.turns.regenerate(assistantMessage: reply, in: conversation, providers: providers, context: context)
        runtime.turns.continueGeneration(assistantMessage: reply, in: conversation, providers: providers, context: context)
        XCTAssertFalse(runtime.sessions.isGenerating(in: conversation.id))
        XCTAssertEqual(Set(conversation.messages.map(\.id)), [question.id, reply.id])
        XCTAssertEqual(conversation.activeLeafMessageID, reply.id)
        XCTAssertEqual(question.content, "Original synthetic question")
        let exported = ConversationExporter.makeMarkdown(for: conversation)
        XCTAssertTrue(exported.contains("Original synthetic question"))
        XCTAssertTrue(exported.contains("Original synthetic reply"))
    }

    // MARK: - Fix 4: send outcome (input must not be lost)

    func testSendWithoutAnyModelReportsNoAvailableModelAndInsertsNothing() {
        let engine = ChatRuntime()
        let conversation = Conversation()
        context.insert(conversation)

        let outcome = engine.turns.sendUserMessage(
            text: "你好", attachments: [], in: conversation, providers: [], context: context
        )

        XCTAssertEqual(outcome, .noAvailableModel)
        XCTAssertTrue(conversation.messages.isEmpty)
        XCTAssertFalse(engine.sessions.isGenerating(in: conversation.id))
    }

    func testSendWithBlankInputReportsEmptyInput() {
        let engine = ChatRuntime()
        let (conversation, providers) = makeConversationWithKeylessProvider()
        let outcome = engine.turns.sendUserMessage(
            text: "  \n ", attachments: [], in: conversation, providers: providers, context: context
        )
        XCTAssertEqual(outcome, .emptyInput)
        XCTAssertTrue(conversation.messages.isEmpty)
    }

    func testRegenerateDoesNotStartWhenInitialSaveFails() async throws {
        try await assertFailedReplyStartPreservesOriginal(continuing: false)
    }

    func testContinuationDoesNotStartWhenInitialSaveFails() async throws {
        try await assertFailedReplyStartPreservesOriginal(continuing: true)
    }

    private func assertFailedReplyStartPreservesOriginal(continuing: Bool) async throws {
        context.autosaveEnabled = false
        let (conversation, providers) = makeConversationWithKeylessProvider()
        let target = try XCTUnwrap(conversation.primaryTarget)
        let question = ChatMessage(role: .user, content: "SYNTHETIC_QUESTION", sortIndex: 0)
        let reply = ChatMessage(role: .assistant, content: "ORIGINAL_REPLY", target: target, sortIndex: 1)
        for message in [question, reply] {
            context.insert(message)
            message.conversation = conversation
        }
        conversation.messages = [question, reply]
        reply.parentMessageID = question.id
        reply.reasoningContent = "ORIGINAL_REASONING"
        reply.finishReason = "length"
        conversation.activeLeafMessageID = reply.id
        try context.save()
        let originalMetadata = reply.assistanceMetadataData
        let unrelated = Conversation(title: "Unrelated unsaved edit")
        context.insert(unrelated)
        var writes = 0
        var failSave = true
        let engine = ChatRuntime(persistNewTurn: { ctx in
            writes += 1
            if failSave { throw CocoaError(.fileWriteOutOfSpace) }
            try ctx.save()
        }, stream: { _ in
            AsyncThrowingStream { continuation in
                continuation.yield(.contentDelta("UNEXPECTED_REPLY"))
                continuation.yield(.done)
                continuation.finish()
            }
        })
        if continuing {
            engine.turns.continueGeneration(assistantMessage: reply, in: conversation, providers: providers, context: context)
        } else {
            engine.turns.regenerate(assistantMessage: reply, in: conversation, providers: providers, context: context)
        }
        XCTAssertEqual(writes, 1)
        XCTAssertFalse(engine.sessions.isGenerating(in: conversation.id))
        XCTAssertEqual(reply.content, "ORIGINAL_REPLY")
        XCTAssertEqual(reply.reasoningContent, "ORIGINAL_REASONING")
        XCTAssertEqual(reply.finishReason, "length")
        XCTAssertEqual(reply.assistanceMetadataData, originalMetadata)
        XCTAssertFalse(reply.isStreaming)
        XCTAssertEqual(unrelated.title, "Unrelated unsaved edit")
        XCTAssertNotNil(unrelated.modelContext)
        XCTAssertNotNil(reply.errorMessage)
        await engine.stopAndWait(for: conversation.id)
        // Once storage recovers, an explicit retry can begin normally.
        failSave = false
        if continuing {
            engine.turns.continueGeneration(assistantMessage: reply, in: conversation, providers: providers, context: context)
        } else {
            engine.turns.regenerate(assistantMessage: reply, in: conversation, providers: providers, context: context)
        }
        XCTAssertEqual(writes, 2)
        XCTAssertTrue(engine.sessions.isGenerating(in: conversation.id))
        XCTAssertNil(reply.errorMessage)
        await engine.stopAndWait(for: conversation.id)
    }

    func testFailedFinalSaveKeepsReplyForLocalRetry() throws {
        context.autosaveEnabled = false
        let chat = Conversation()
        context.insert(chat)
        let reply = ChatMessage(role: .assistant, isStreaming: true)
        context.insert(reply)
        reply.conversation = chat
        chat.messages = [reply]
        try context.save() // Only the placeholder is durable.
        let sessions = ConversationSessionStore()
        let session = sessions.session(for: chat.id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "FugueRetryFixture.\(UUID())"))
        let index = SearchIndexer(index: SearchIndexRuntime(databaseURL: nil))
        var writes = 0
        let mutator = ConversationMutator(
            sessionStore: sessions,
            persistFinalTurn: { ctx in
                writes += 1
                guard writes >= 3 else { throw CocoaError(.fileWriteOutOfSpace) }
                try ctx.save()
            },
            searchIndexer: index,
            spotlightIndexer: SpotlightIndexService(defaults: defaults)
        )
        reply.assistanceMetadata.fallbackNotices = ["fallback"]
        reply.modelID = "fallback-model"
        reply.promptTokens = 19
        reply.latencyMs = 37
        reply.content = "synthetic final answer"
        reply.reasoningContent = "synthetic reasoning"
        reply.isStreaming = false

        XCTAssertFalse(mutator.finishTurnLifecycle(conversation: chat, context: context, replies: [reply]))
        XCTAssertEqual(reply.content, "synthetic final answer")
        XCTAssertEqual(session.unsavedTurn?.answerText, reply.content)
        XCTAssertNil(reply.errorMessage) // An I/O error isn't a model failure.
        XCTAssertFalse(mutator.hasUnsavedTurn(in: UUID()))
        let blocked = mutator.appendUserTurn(trimmedText: "next", attachments: [], in: chat,
                                             context: context, options: GenerationOptions())
        guard case .failure(.saveFailed) = blocked else {
            return XCTFail("An unsaved answer must not be replaced by another turn")
        }
        let durable = ModelContext(container)
        XCTAssertEqual(try durable.fetch(FetchDescriptor<ChatMessage>()).first?.content, "")

        context.rollback() // Simulate an unrelated revert of the shared context.
        XCTAssertEqual(reply.content, "")
        XCTAssertFalse(session.retrySavingTurn())
        XCTAssertEqual(session.unsavedTurn?.retryFailed, true)
        XCTAssertEqual(reply.content, "synthetic final answer")
        XCTAssertTrue(session.retrySavingTurn())
        XCTAssertNil(session.unsavedTurn)
        XCTAssertFalse(session.retrySavingTurn())
        XCTAssertEqual(writes, 3)
        let verification = ModelContext(container)
        let rows = try verification.fetch(FetchDescriptor<ChatMessage>())
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.id, reply.id)
        XCTAssertEqual(rows.first?.content, "synthetic final answer")
        XCTAssertEqual(rows.first?.reasoningContent, "synthetic reasoning")
        XCTAssertEqual(rows.first?.assistanceMetadata.fallbackNotices, ["fallback"])
        XCTAssertEqual(rows.first?.modelID, "fallback-model")
        XCTAssertEqual(rows.first?.promptTokens, 19)
        XCTAssertEqual(rows.first?.latencyMs, 37)
        XCTAssertEqual(rows.first?.isStreaming, false)
    }

    func testRetryRecreatesRolledBackGroupBubbleAtOriginalPosition() throws {
        context.autosaveEnabled = false
        let conversation = Conversation()
        context.insert(conversation)
        let parent = ChatMessage(role: .assistant, content: "first", sortIndex: 1)
        context.insert(parent)
        parent.conversation = conversation
        conversation.activeLeafMessageID = parent.id
        try context.save()
        let bubbleID = UUID()
        let bubble = ChatMessage(id: bubbleID, role: .assistant, content: "second", sortIndex: 2)
        context.insert(bubble)
        bubble.parentMessageID = parent.id
        bubble.conversation = conversation
        conversation.activeLeafMessageID = bubbleID
        let sessions = ConversationSessionStore()
        var failSave = true
        let mutator = ConversationMutator(sessionStore: sessions, persistFinalTurn: { context in
            if failSave { throw CocoaError(.fileWriteOutOfSpace) }
            try context.save()
        })
        XCTAssertFalse(mutator.finishTurnLifecycle(conversation: conversation, context: context, replies: [parent, bubble]))
        context.rollback()
        XCTAssertEqual(conversation.messages.map(\.id), [parent.id])
        failSave = false
        XCTAssertTrue(sessions.session(for: conversation.id).retrySavingTurn())
        XCTAssertEqual(conversation.sortedMessages.map(\.content), ["first", "second"])
        XCTAssertEqual(conversation.activeLeafMessageID, bubbleID)
        XCTAssertEqual(conversation.messages.first { $0.id == bubbleID }?.parentMessageID, parent.id)
    }

    func testImmediateExpirationStopsTheGenerationBeingRegistered() {
        var events: [String] = []
        let lease = BackgroundExecutionLease(beginSystemTask: { _, callback in
            callback()
            return .init(rawValue: 43)
        }, endSystemTask: { _ in events.append("end") })
        let sessions = ConversationSessionStore(backgroundLease: lease)
        let chat = UUID()
        sessions.startGeneration(for: chat, context: context, onStop: { events.append("stop") }) { _ in }
        XCTAssertEqual(events, ["stop", "end"])
        XCTAssertEqual(sessions.activeGenerationTask(for: chat)?.isCancelled, true)
        XCTAssertEqual(lease.activeLeaseCount, 0)
    }

    func testExpirationFlushesStagedContentAndReasoningBeforeStopAndRelease() throws {
        var expire: (@Sendable () -> Void)?
        var events: [String] = []
        let lease = BackgroundExecutionLease(beginSystemTask: { _, callback in
            expire = callback
            return .init(rawValue: 42)
        }, endSystemTask: { _ in events.append("end") })
        let sessions = ConversationSessionStore(backgroundLease: lease)
        let chat = UUID()
        sessions.startGeneration(for: chat, context: context, onStop: { events.append("stop") }) { _ in }
        let slot = StreamingSlotState(messageID: UUID(), conversationID: chat, checkpointInterval: .seconds(3600),
                                      checkpointHandler: { text, reasoning, _ in events.append(text + reasoning) })
        sessions.registerSlot(slot)
        slot.appendReasoning("thought")
        slot.appendContent("answer")
        try XCTUnwrap(expire)()
        XCTAssertEqual(events, ["answerthought", "stop", "end"])
        XCTAssertEqual(slot.checkpointSaveCount, 1)
    }

    func testFailedCheckpointStaysDirtyWithoutAnAlert() {
        var writes = 0
        let slot = StreamingSlotState(messageID: UUID(), conversationID: UUID(),
                                      checkpointInterval: .seconds(3_600),
                                      checkpointHandler: { content, _, _ in
            writes += 1
            XCTAssertEqual(content, "fixture")
            if writes == 1 { throw CocoaError(.fileWriteOutOfSpace) }
        })
        slot.appendContent("fixture")
        slot.flushFrame(forceCheckpoint: true)
        XCTAssertEqual(slot.checkpointSaveCount, 0)
        XCTAssertEqual(slot.currentStagedContent, "fixture")
        slot.flushFrame() // Failure doesn't cause a retry for every new frame.
        XCTAssertEqual(writes, 1)
        slot.flushFrame(forceCheckpoint: true) // No new token needed to recover.
        XCTAssertEqual(slot.checkpointSaveCount, 1)
        slot.flushFrame(forceCheckpoint: true)
        XCTAssertEqual(writes, 2)
    }

    func testSaveFailureIsNotACompletedGeneration() {
        let failed = GenerationOutcome(statuses: [.succeeded], stopped: false, saveFailed: true)
        XCTAssertEqual(failed.completedTurns, 0)
        XCTAssertEqual(failed.phase, String(localized: "回复未保存", table: "TurnSaveStatus"))
        let stopped = GenerationOutcome(statuses: [.cancelled], stopped: true, saveFailed: true)
        XCTAssertEqual(stopped.phase, String(localized: "已停止生成"))
    }

    // MARK: - Fix 1: stop → resend race

    func testStoppedGenerationBlocksResendUntilUnwoundThenAllowsIt() async {
        let engine = ChatRuntime()
        let (conversation, providers) = makeConversationWithKeylessProvider()

        XCTAssertEqual(
            engine.turns.sendUserMessage(text: "第一条", attachments: [], in: conversation, providers: providers, context: context),
            .sent
        )
        XCTAssertTrue(engine.sessions.isGenerating(in: conversation.id))

        // Stopping must not immediately clear the state: the old task hasn't unwound yet.
        engine.stop(for: conversation.id)
        XCTAssertTrue(engine.sessions.isGenerating(in: conversation.id))
        XCTAssertEqual(
            engine.turns.sendUserMessage(text: "抢跑", attachments: [], in: conversation, providers: providers, context: context),
            .busy
        )

        await engine.stopAndWait(for: conversation.id)
        XCTAssertFalse(engine.sessions.isGenerating(in: conversation.id))

        // A new generation now registers cleanly and stays registered until it finishes itself.
        XCTAssertEqual(
            engine.turns.sendUserMessage(text: "第二条", attachments: [], in: conversation, providers: providers, context: context),
            .sent
        )
        XCTAssertTrue(engine.sessions.isGenerating(in: conversation.id))
        await engine.stopAndWait(for: conversation.id)
        XCTAssertFalse(engine.sessions.isGenerating(in: conversation.id))
        XCTAssertEqual(conversation.messages.filter { $0.role == .user }.count, 2)
    }

    // MARK: - Fix 2: deleting while generating

    func testDeletingConversationAfterAwaitedStopLeavesNoActiveGeneration() async throws {
        let engine = ChatRuntime()
        let (conversation, providers) = makeConversationWithKeylessProvider()
        let conversationID = conversation.id

        engine.turns.sendUserMessage(text: "删除测试", attachments: [], in: conversation, providers: providers, context: context)
        await engine.stopAndWait(for: conversationID)
        context.delete(conversation)
        try context.save()

        XCTAssertFalse(engine.sessions.isGenerating(in: conversationID))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ChatMessage>()), 0)
    }

    // MARK: - Fix 3: messages stuck in "streaming" after the app was killed

    func testRecoveryResetsMessagesLeftStreaming() throws {
        let stuckEmpty = ChatMessage(role: .assistant, isStreaming: true)
        let stuckPartial = ChatMessage(role: .assistant, content: "部分内容", isStreaming: true)
        let finished = ChatMessage(role: .assistant, content: "完整回答", isStreaming: false)
        [stuckEmpty, stuckPartial, finished].forEach(context.insert)
        try context.save()

        let repaired = InterruptedStreamRecovery.run(in: container)
        XCTAssertEqual(repaired, 2)

        let verifyContext = ModelContext(container)
        let all = try verifyContext.fetch(FetchDescriptor<ChatMessage>())
        XCTAssertTrue(all.allSatisfy { !$0.isStreaming })

        let partial = try XCTUnwrap(all.first { $0.content == "部分内容" })
        XCTAssertEqual(partial.errorMessage, InterruptedStreamRecovery.interruptedNotice)
        let complete = try XCTUnwrap(all.first { $0.content == "完整回答" })
        XCTAssertNil(complete.errorMessage)
    }

    // MARK: - Fix 5: duplicate model IDs

    func testProviderModelsAreAlwaysUniqueByID() {
        let provider = ProviderConfig(
            name: "Dup",
            protocolType: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            models: [ModelSpec(id: "a", displayName: "A1"), ModelSpec(id: "a", displayName: "A2"), ModelSpec(id: "b")]
        )
        XCTAssertEqual(provider.models.map(\.id), ["a", "b"])
        XCTAssertEqual(provider.models.first?.displayName, "A1")

        provider.models = provider.models + [ModelSpec(id: "b"), ModelSpec(id: "c")]
        XCTAssertEqual(provider.models.map(\.id), ["a", "b", "c"])

        // Previously this crashed with "Duplicate values for key".
        let byID = Dictionary(uniqueKeysWithValues: provider.models.map { ($0.id, $0) })
        XCTAssertEqual(byID.count, 3)
    }
}
