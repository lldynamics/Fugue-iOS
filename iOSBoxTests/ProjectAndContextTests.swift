import Observation
import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class ProjectAndContextTests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func note(_ text: String, id: UUID = UUID()) -> SavedLibraryItem {
        SavedLibraryItem(note: .init(id: UUID(), volumeID: id, bookTitle: "交接", chapterTitle: "第二天",
            chapterIndex: 1, utf16Offset: 23, excerpt: text, note: "复查", updatedAt: .now))
    }

    func testCombinedDraftRoundTripsSourcesWithoutSendingOrDroppingEnd() throws {
        let container = try database()
        let context = container.mainContext
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatDraftStore(directory: directory)
        let original = Conversation(title: "现场记录")
        let reply = ChatMessage(role: .assistant, content: String(repeating: "记录", count: 520) + "END")
        context.insert(original)
        reply.conversation = original
        reply.assistanceMetadata.isBookmarked = true
        context.insert(reply)
        try context.save()
        let first = note(String(repeating: "观察", count: 560))
        let second = try XCTUnwrap(SavedLibraryItem(message: reply))
        let chat = try SavedLibraryDraft.create(for: [first, second], in: context, store: store)
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertFalse(chat.assistanceSettings.usePersonalMemory)
        let loaded = try store.load(chat.id)
        XCTAssertEqual(loaded.quotedMaterials?.map(\.origin), [first.origin, second.origin])
        XCTAssertNil(loaded.quoteOrigin)
        let data = try JSONEncoder().encode(loaded)
        XCTAssertEqual(try JSONDecoder().decode(ChatDraft.self, from: data), loaded)
        let request = ComposerRequestOptions().forSend(in: chat, quote: loaded.quotedText,
                                                       materials: loaded.quotedMaterials)
        let result = ConversationMutator().appendUserTurn(trimmedText: "compare", attachments: [], in: chat,
                                                          context: context, options: request)
        guard case .success(let turn) = result else { return XCTFail("Could not store turn") }
        let payload = try JSONEncoder().encode(turn.userMessage.assistanceMetadata)
        let persisted = try JSONDecoder().decode(AssistanceMetadata.self, from: payload)
        XCTAssertEqual(persisted.quotedMaterials, loaded.quotedMaterials)
        let prompt = PromptAssembler.buildPromptHistory(messages: [turn.userMessage], limit: 20)
        XCTAssertTrue(prompt.first?.content.contains("END") == true)
        XCTAssertFalse(prompt.first?.content.contains(original.id.uuidString) == true)
        XCTAssertThrowsError(try SavedLibraryDraft.create(for: Array(repeating: first, count: 9), in: context, store: store))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Conversation>()), 2)
    }

    func testReorderingAndClearingQuotesRetainEditedBodyAndRejectOverflow() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatDraftStore(directory: directory)
        let id = UUID()
        let draft = store.state(for: id)
        draft.load()
        draft.text = "do not replace"
        let a = note("A").material, b = note("B").material
        try draft.replaceMaterials([a, b])
        try draft.appendMaterial(a)
        XCTAssertEqual(draft.materials, [a, b])
        try draft.replaceMaterials([b, a])
        XCTAssertEqual(try store.load(id).quotedMaterials, [b, a])
        XCTAssertThrowsError(try draft.replaceMaterials(Array(repeating: a, count: 9)))
        XCTAssertEqual(draft.materials, [b, a])
        try draft.replaceMaterials([b])
        XCTAssertEqual(draft.quoteOrigin, b.origin)
        XCTAssertNil(draft.quotedMaterials)
        try draft.replaceMaterials([])
        XCTAssertNil(try store.load(id).quotedText)
        XCTAssertEqual(draft.text, "do not replace")
        XCTAssertEqual(ChatMaterial.excerpt(String(repeating: "a", count: 2000), items: [a,b]).count, 1600)
    }

    func testCurrentTurnScopeHonorsDividerExclusionsAndNextTurnResets() throws {
        let chat = Conversation()
        let old = ChatMessage(role: .user, content: "before divider")
        let divider = ChatMessage(role: .user, content: "divider")
        divider.assistanceMetadata.isContextDivider = true
        let keep = ChatMessage(role: .user, content: "keep")
        let reject = ChatMessage(role: .assistant, content: "private")
        reject.assistanceMetadata.isExcludedFromContext = true
        let other = ChatMessage(role: .assistant, content: "other")
        let now = ChatMessage(role: .user, content: "new")
        let timeline = [old, divider, keep, reject, other, now]
        func history() -> [String] { PromptAssembler.buildPromptHistory(messages: timeline, limit: 20).map(\.content) }
        now.assistanceMetadata.historySelection = .selected([old.id, keep.id, reject.id])
        XCTAssertEqual(history(), ["keep", "new"])
        now.assistanceMetadata.historySelection = .question
        XCTAssertEqual(history(), ["new"])
        let continuation = ChatMessage(role: .assistant, content: "partial")
        XCTAssertEqual(PromptAssembler.buildPromptHistory(messages: timeline + [continuation], limit: 20).map(\.content), ["new", "partial"])
        let next = ChatMessage(role: .user, content: "next")
        XCTAssertEqual(PromptAssembler.buildPromptHistory(messages: timeline + [next], limit: 20).map(\.content), ["keep", "other", "new", "next"])
        var options = ComposerRequestOptions(historySelection: .question)
        XCTAssertEqual(options.forSend(in: chat, quote: nil).historySelection, .question)
        options.finishSend(.sent, draftUnchanged: true)
        XCTAssertNil(options.historySelection)
    }

    func testContextPreviewDoesNotInvalidateComposerEstimateUntilHistoryChanges() {
        let chat = Conversation()
        let message = ChatMessage(role: .user, content: "earlier")
        chat.messages = [message]
        func estimate(_ scope: TurnHistorySelection?) -> Int {
            TokenEstimator.estimateUpcomingInput(conversation: chat, providers: [], draftText: "new",
                attachments: [], quotedText: nil, target: nil, historySelection: scope).inputTokens
        }
        let observed = ObservedCacheValidity()
        let normal = withObservationTracking { estimate(nil) } onChange: { observed.invalidate() }
        XCTAssertGreaterThan(normal, estimate(.question))
        XCTAssertEqual(estimate(.selected([message.id])), normal)
        XCTAssertEqual(estimate(.recent), normal)
        XCTAssertTrue(observed.isValid)
        message.content = String(repeating: "more", count: 100)
        XCTAssertFalse(observed.isValid)
        XCTAssertGreaterThan(estimate(nil), normal)
    }

    func testQuoteAndHistoryEstimatesChangeWithCurrentTurnOnly() throws {
        let chat = Conversation()
        let msg = ChatMessage(role: .user, content: String(repeating: "history", count: 200))
        chat.messages = [msg]
        let parts = [note(String(repeating: "甲", count: 1000)).material, note(String(repeating: "乙", count: 1000)).material]
        let text = try XCTUnwrap(ChatMaterial.composed(parts))
        func cost(_ scope: TurnHistorySelection?) -> TokenEstimator.Estimate {
            TokenEstimator.estimateUpcomingInput(conversation: chat, providers: [], draftText: "today", attachments: [],
                quotedText: text, target: nil, quotedMaterials: parts, historySelection: scope)
        }
        let normal = cost(nil), once = cost(.question)
        XCTAssertGreaterThan(normal.history, once.history)
        XCTAssertGreaterThan(once.references, 2_000)
        XCTAssertEqual(once.inputTokens, once.instructions + once.history + once.memory + once.question + once.attachments + once.references)
        XCTAssertEqual(cost(nil).inputTokens, normal.inputTokens)
    }

    func testProjectDefaultsAreScopedAndSurviveBackupWithoutChangingEarlierChats() throws {
        let container = try database()
        let target = container.mainContext
        var first = ChatProject(name: "Project A", instruction: "First", notes: "Opt-in notes")
        let original = try XCTUnwrap(first.save(replacing: nil, in: [], context: target, providers: [], books: [], startChat: true))
        first = try XCTUnwrap(original.assistanceSettings.project)
        XCTAssertEqual(original.systemPrompt, "First")
        XCTAssertFalse(original.assistanceSettings.usePersonalMemory)
        XCTAssertEqual(original.assistanceSettings.scopedMemoryIDs, [])
        XCTAssertFalse(PromptAssembler.prepareMemory(conversation: original, omitMemory: false, context: target).systemPrompt.contains("Opt-in"))
        var revision = first
        revision.instruction = "Second"
        revision.notes = "Revised"
        _ = try revision.save(replacing: first, in: [original], context: target, providers: [], books: [], startChat: false)
        XCTAssertThrowsError(try first.save(replacing: first, in: [original], context: target, providers: [], books: [], startChat: false))
        let saved = try XCTUnwrap(original.assistanceSettings.project)
        let second = try XCTUnwrap(saved.save(replacing: saved, in: [original], context: target, providers: [], books: [], startChat: true))
        XCTAssertEqual(second.systemPrompt, "Second")
        XCTAssertEqual(original.systemPrompt, "First")
        XCTAssertEqual(ChatProject.profiles(in: [original, second]).count, 1)
        XCTAssertTrue(RelatedMaterials.allows(original, for: second))
        XCTAssertFalse(RelatedMaterials.allows(original, for: Conversation()))
        XCTAssertFalse(RelatedMaterials.allows(Conversation(), for: original))
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now, appVersion: "test", providers: [],
            presets: [], conversations: [BackupService.snapshot(original, forExport: true)], requests: [])
        let restored = try database()
        _ = try BackupService.apply(.full(archive), to: restored.mainContext)
        let loaded = try XCTUnwrap(restored.mainContext.fetch(FetchDescriptor<Conversation>()).first)
        XCTAssertEqual(loaded.assistanceSettings.project, saved)
        var oldArchive = archive
        oldArchive.exportedAt = Date.now.addingTimeInterval(10)
        oldArchive.conversations[0].updatedAt = oldArchive.exportedAt
        oldArchive.conversations[0].assistanceSettings?.project = first
        _ = try BackupService.apply(.full(oldArchive), to: restored.mainContext)
        XCTAssertEqual(loaded.assistanceSettings.project, saved)
        XCTAssertEqual(ChatProject.merged(saved, nil), saved)
        XCTAssertEqual(ChatProject.merged(saved, ChatProject(name: "B")), saved)
    }

    func testLocalHistoryOffersOnlyVisibleMaterialFromOtherConversationsInTheSameProject() async throws {
        let container = try database()
        let context = container.mainContext
        let project = ChatProject(name: "A")
        let keyword = "ArborQA37"
        func seed(_ content: String, in workspace: ChatProject?, excluded: Bool = false) -> (Conversation, ChatMessage) {
            let chat = Conversation(title: "Field notes")
            chat.assistanceSettings.project = workspace
            context.insert(chat)
            let message = ChatMessage(role: .assistant, content: content, reasoningContent: "Reasoning " + keyword)
            message.assistanceMetadata.isExcludedFromContext = excluded
            message.conversation = chat
            chat.activeLeafMessageID = message.id
            context.insert(message)
            return (chat, message)
        }
        let (target, _) = seed(keyword, in: project)
        let (source, original) = seed("Visible " + keyword, in: project)
        _ = seed("Hidden " + keyword, in: project, excluded: true)
        _ = seed("No match in the reply", in: project)
        _ = seed("Another project " + keyword, in: ChatProject(name: "B"))
        _ = seed("Outside " + keyword, in: nil)
        try context.save()
        let matches = try await RelatedMaterials.priorMessages(for: target, keyword: keyword, context: context)
        XCTAssertEqual(matches.map(\.origin), [.message(conversationID: source.id, messageID: original.id)])
        let material = try XCTUnwrap(matches.first)
        XCTAssertTrue(material.text.contains("Visible " + keyword))
        XCTAssertFalse(material.text.contains("Reasoning"))
    }

    func testRelatedSourcesPreferDirectMatchesAndSupportCancellation() async throws {
        let target = note("现场观察")
        let matches = try await RelatedMaterials.rank([note("unrelated"), target], terms: ["现场"])
        XCTAssertEqual(matches.map(\.id), [target.id])
        XCTAssertFalse(RelatedMaterials.terms("What about engineering?").isEmpty)
        let task = Task { try await RelatedMaterials.rank(Array(repeating: target, count: 1000), terms: ["现场"]) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
    }

    func testProjectSavePreservesMemberUpdatedAtRecordsTagEditAndToleratesMissingBooks() throws {
        let container = try database()
        let context = container.mainContext
        let localBook = BookVolume(id: UUID(), title: "Local Book", chapterManifest: [])
        let remoteOnlyBookID = UUID()
        context.insert(localBook)
        var project = ChatProject(name: "Alpha", instruction: "Keep concise", notes: "Notes", bookIDs: [localBook.id])
        let first = try XCTUnwrap(project.save(replacing: nil, in: [], context: context, providers: [], books: [localBook], startChat: true))
        let coldDate = Date(timeIntervalSinceNow: -40 * 86_400)
        first.updatedAt = coldDate
        try context.save()

        let saved = try XCTUnwrap(first.assistanceSettings.project)
        var edited = saved
        edited.name = "Beta"
        edited.notes = "Updated notes"
        edited.bookIDs = [localBook.id, remoteOnlyBookID]
        let second = try XCTUnwrap(edited.save(replacing: saved, in: [first], context: context, providers: [], books: [localBook], startChat: true))

        XCTAssertEqual(first.updatedAt, coldDate)
        XCTAssertEqual(first.folderTag, "Beta")
        XCTAssertNotNil(first.backupState.organizationEdits?.tag)
        XCTAssertEqual(second.assistanceSettings.project?.bookIDs, [localBook.id, remoteOnlyBookID])
        XCTAssertEqual(second.assistanceSettings.knowledgeVolumeIDs, [localBook.id])
    }

    func testRelatedMaterialsFindsMultiWordNonContiguousMatches() async throws {
        let container = try database()
        let context = container.mainContext
        let project = ChatProject(name: "SearchProj")
        let target = Conversation(title: "Current")
        target.assistanceSettings.project = project
        let source = Conversation(title: "Earlier")
        source.assistanceSettings.project = project
        context.insert(target)
        context.insert(source)
        let msg = ChatMessage(role: .assistant, content: "SwiftData handles complex schema migration reliably.")
        msg.conversation = source
        source.activeLeafMessageID = msg.id
        context.insert(msg)
        try context.save()

        let matches = try await RelatedMaterials.priorMessages(for: target, keyword: "SwiftData migration", context: context)
        XCTAssertEqual(matches.map(\.origin), [.message(conversationID: source.id, messageID: msg.id)])
    }
}
