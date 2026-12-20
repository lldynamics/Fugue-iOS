import SwiftData
import XCTest
@testable import iOSBox
import FugueCore

@MainActor
final class ChatInteractionTests: XCTestCase {
    private func database() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func arena(in context: ModelContext) throws -> (Conversation, ChatMessage, ChatMessage) {
        let group = UUID()
        let chat = Conversation(title: "Comparisons", isArenaMode: true)
        context.insert(chat)
        let replies = ["A", "B"].enumerated().map { index, name in
            let msg = ChatMessage(role: .assistant, content: "Answer " + name, comparisonGroupID: group,
                                  isSelectedInGroup: index == 0, sortIndex: index)
            msg.modelID = name
            msg.modelDisplayName = "Model " + name
            msg.providerName = "Provider"
            msg.conversation = chat
            context.insert(msg)
            return msg
        }
        try context.save()
        return (chat, replies[0], replies[1])
    }

    func testReusedComparisonIDKeepsBothTurnsAndUsesLatestAnchor() {
        let chat = Conversation()
        let group = UUID()
        let question = ChatMessage(role: .user, content: "first question", sortIndex: 0)
        let answer = ChatMessage(role: .assistant, content: "first answer", comparisonGroupID: group,
                                 isSelectedInGroup: true, sortIndex: 1)
        let next = ChatMessage(role: .user, content: "next question", sortIndex: 2)
        let last = ChatMessage(role: .assistant, content: "next answer", comparisonGroupID: group,
                               isSelectedInGroup: true, sortIndex: 3)
        question.parentMessageID = ConversationTree.virtualRootID
        answer.parentMessageID = question.id
        next.parentMessageID = answer.id
        last.parentMessageID = next.id
        chat.messages = [question, answer, next, last]
        chat.activeLeafMessageID = last.id
        XCTAssertEqual(ConversationTree.currentAnchorID(in: chat), last.id)
        let card = ConversationExporter.shareCardContent(for: chat, selectedIDs: nil)
        XCTAssertEqual(card.entries.map(\.message.id), [question.id, answer.id, next.id, last.id])
    }

    func testHistoricalComparisonRowsHaveSafeMessageActionsAndKeepPromptSelection() throws {
        let db = try database(), context = db.mainContext
        let (chat, selected, alternate) = try arena(in: context)
        let view = ChatDetailView(conversation: chat)

        for reply in [selected, alternate] {
            let actions = view.messageActions(for: reply, isGenerating: false)
            XCTAssertNotNil(actions.onOpenCitation)
            XCTAssertNotNil(actions.onQuote)
            XCTAssertNotNil(actions.onToggleBookmark)
            XCTAssertNotNil(actions.onDeleteMessage)
            XCTAssertNotNil(actions.onToggleSpeak)
            XCTAssertNil(actions.onSwitchBranch)
            XCTAssertNil(actions.onSelectRevision)
            XCTAssertNil(actions.onRegenerate)
            XCTAssertNil(actions.onRegenerateWithCurrentModel)
            XCTAssertNil(actions.onRegenerateWithOverride)
            XCTAssertNil(actions.onContinueGeneration)
            XCTAssertNil(actions.onEditAndResend)
        }

        let ordinary = ChatMessage(role: .assistant, content: "Ordinary reply")
        let actions = view.messageActions(for: ordinary, isGenerating: false)
        XCTAssertNotNil(actions.onRegenerate)
        XCTAssertNotNil(actions.onMarkStageConclusion)
        XCTAssertNil(view.messageActions(for: ordinary, isGenerating: true).onMarkStageConclusion)
        XCTAssertEqual(PromptAssembler.eligiblePromptContext([selected, alternate]).map(\.id), [selected.id])
    }

    func testSearchHighlightsOriginalSpellingAndFindsEveryMatchingMessage() throws {
        let db = try database(), context = db.mainContext
        let (chat, a, b) = try arena(in: context)
        chat.folderTag = "Café"
        a.modelDisplayName = "Model Alpha"
        a.assistanceMetadata.groupMemberName = "Persona Alpha"
        a.content = String(repeating: "🍎", count: 60) + "Café" + String(repeating: "文", count: 100)
        b.content = "Older CAFE reply"
        let latest = ChatMessage(role: .user, content: "unrelated latest message")
        latest.conversation = chat
        context.insert(latest)
        let result = try XCTUnwrap(ConversationSearchResult(conversation: chat, query: "  cafe\n"))
        XCTAssertTrue(result.matchesDetails)
        XCTAssertEqual(Set(result.hits.map(\.id)), [a.id, b.id])
        let hit = try XCTUnwrap(result.hits.first { $0.id == a.id })
        XCTAssertEqual(hit.excerpt.match, "Café")
        XCTAssertEqual(hit.excerpt.before, "…" + String(repeating: "🍎", count: 24))
        XCTAssertEqual(hit.excerpt.after, String(repeating: "文", count: 64) + "…")
        XCTAssertEqual(hit.speaker, ArenaSynthesis.visibleSpeakerName(for: a))
        XCTAssertNil(ConversationSearchResult(conversation: chat, query: "   "))
        XCTAssertNil(ConversationSearchResult(conversation: chat, query: "no match"))
    }

    func testSearchOpensHiddenArenaCandidateWithoutSwitchingTheWorkingBranch() throws {
        let db = try database(), context = db.mainContext
        let (chat, a, b) = try arena(in: context)
        let old = ChatMessage(role: .user, content: "Old question")
        let current = ChatMessage(role: .user, content: "Current question")
        for message in [old, current] {
            message.parentMessageID = ConversationTree.virtualRootID
            message.conversation = chat
            context.insert(message)
        }
        a.parentMessageID = old.id
        b.parentMessageID = old.id
        chat.activeLeafMessageID = current.id
        let hit = try XCTUnwrap(ConversationSearchResult(conversation: chat, query: "Answer B")?.hits.first)
        XCTAssertEqual(hit.id, b.id)
        XCTAssertTrue(hit.isOtherBranch)
        let path = ConversationTree.activeMessages(in: chat, endingAt: hit.id)
        XCTAssertEqual(path.map(\.id), [old.id, a.id, b.id])
        XCTAssertEqual(chat.activeLeafMessageID, current.id)
        ConversationTree.switchBranch(to: b, in: chat)
        XCTAssertFalse(try XCTUnwrap(ConversationSearchResult(conversation: chat, query: "Answer B")?.hits.first).isOtherBranch)
    }

    func testSendOptionsSurviveFailureAndResetOnlyForAnAcceptedUnchangedDraft() throws {
        let chat = Conversation()
        chat.assistanceSettings.enableAgentTools = true
        chat.assistanceSettings.usePersonalMemory = true
        let provider = ProviderConfig(name: "Local", protocolType: .openAICompatible, baseURL: "http://localhost",
                                      models: [ModelSpec(id: "one")])
        let target = provider.makeTarget(for: provider.models[0])
        var options = ComposerRequestOptions()
        options.omitMemory = true
        options.temporaryTarget = target
        options.setSearch(true, draft: String(repeating: "x", count: 450))
        XCTAssertEqual(options.searchQuery.count, 400)
        options.searchQuery = "edited query"
        options.setSearch(false, draft: "")
        XCTAssertNil(options.forSend(in: chat, quote: nil).searchQuery)
        options.setSearch(true, draft: "new contents")
        let captured = options.forSend(in: chat, quote: "quote")
        XCTAssertEqual(captured.searchQuery, "edited query")
        XCTAssertEqual(captured.quotedExcerpt, "quote")
        XCTAssertEqual(captured.overrideTarget, target)
        XCTAssertTrue(captured.omitMemory)
        let snapshot = options
        options.finishSend(.invalidSearch, draftUnchanged: true)
        XCTAssertEqual(options, snapshot)
        options.finishSend(.sent, draftUnchanged: false)
        XCTAssertEqual(options, snapshot)
        options.finishSend(.sent, draftUnchanged: true)
        XCTAssertEqual(options, ComposerRequestOptions())
        XCTAssertTrue(chat.assistanceSettings.enableAgentTools)
        XCTAssertTrue(chat.assistanceSettings.usePersonalMemory)
        chat.isArenaMode = true
        XCTAssertEqual(snapshot.forSend(in: chat, quote: nil).overrideTarget, target)
        chat.isGroupMode = true
        XCTAssertNil(snapshot.forSend(in: chat, quote: nil).overrideTarget)
        chat.assistanceSettings.usePersonalMemory = false
        XCTAssertFalse(snapshot.forSend(in: chat, quote: nil).omitMemory)
    }
}
