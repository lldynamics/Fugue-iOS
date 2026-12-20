import SwiftData
import XCTest
import FugueCore
@testable import iOSBox

@MainActor
final class TurnReviewPromptTests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func insert(_ chat: Conversation, _ rows: [ChatMessage], in context: ModelContext) throws {
        context.insert(chat)
        for (index, row) in rows.enumerated() {
            row.sortIndex = index
            context.insert(row)
            row.conversation = chat
        }
        try context.save()
    }

    func testDraftEditRetryAndContinuationRespectWindowQuotesAndAttachments() throws {
        let db = try database()
        let chat = Conversation()
        chat.assistanceSettings.enableAgentTools = true
        chat.assistanceSettings.knowledgeVolumeIDs = [UUID()]
        let attachment = MessageAttachment(kind: .document, fileName: "notes.txt", mimeType: "text/plain",
                                           extractedText: "one source", byteSize: 10)
        let question = ChatMessage(role: .user, content: "This question", attachments: [attachment])
        let answer = ChatMessage(role: .assistant, content: "Original answer")
        let later = ChatMessage(role: .user, content: "Later question")
        let items = ["Source A", "Source B"].map { ChatMaterial(text: $0, origin: nil) }
        var meta = AssistanceMetadata()
        meta.quotedExcerpt = ChatMaterial.composed(items)
        meta.quotedMaterials = items
        meta.historySelection = .question
        meta.omittedKnowledge = true
        question.assistanceMetadata = meta
        answer.assistanceMetadata.originalQuestionID = question.id
        let rows = [ChatMessage(role: .user, content: "Hidden history"), question, answer, later]
        try insert(chat, rows, in: db.mainContext)
        let original = ConversationTree.reviewSnapshot(in: chat)
        let retry = try TurnReviewPrompt.reply(answer, continuing: false, in: chat)
        let continuation = try TurnReviewPrompt.reply(answer, continuing: true, in: chat)
        let edit = try TurnReviewPrompt.draft(text: "Updated question", attachments: question.attachments,
                                              options: .init(), in: chat, replacing: question)
        for review in [edit, retry, continuation] {
            XCTAssertEqual(review.attachmentCount, 1)
            XCTAssertEqual(review.quoteCount, 2)
            XCTAssertTrue(review.knowledgeIDs.isEmpty)
            XCTAssertFalse(review.tools.contains { $0.name == "search_documents" })
            XCTAssertFalse(review.messages.contains { $0.content.contains("Hidden history") || $0.content.contains("Later question") })
            XCTAssertTrue(review.messages[0].content.contains("Source A"))
            XCTAssertEqual(review.options.historySelection, .question)
        }
        XCTAssertTrue(edit.messages[0].content.hasSuffix("Updated question"))
        XCTAssertEqual(retry.messageCount, 1)
        XCTAssertTrue(retry.tools.contains { $0.name == "propose_memory" })
        XCTAssertEqual(continuation.messageCount, 2)
        XCTAssertTrue(continuation.tools.isEmpty)
        XCTAssertEqual(continuation.messages.last?.content, PromptAssembler.continuationCue)
        let actual = PromptAssembler.buildPromptHistory(messages: Array(rows.prefix(3)), limit: chat.contextMessageLimit,
                                                        conversation: chat, loadBinaryPayloads: false)
        XCTAssertEqual(continuation.messages.dropLast().map(\.content), actual.map(\.content))
        let estimate = TokenEstimator.estimateUpcomingInput(conversation: chat, providers: [], draftText: continuation.topic,
            attachments: [], quotedText: nil, target: nil, historySelection: .question, review: continuation)
        let cost = continuation.messages.reduce(0) {
            $0 + TokenEstimator.estimateTokens(for: $1.content, attachments: $1.attachments,
                                              role: $1.role, estimateStoredDocumentText: true) + 4
        }
        XCTAssertEqual(estimate.history, cost)
        let draft = try TurnReviewPrompt.draft(text: "New question", attachments: [], options: .init(historySelection: .question), in: chat)
        XCTAssertEqual(draft.messages.map(\.content), ["New question"])
        XCTAssertEqual(draft.quoteCount, 0)
        XCTAssertEqual(draft.knowledgeIDs.count, 1)
        XCTAssertEqual(original, ConversationTree.reviewSnapshot(in: chat))
        XCTAssertFalse(db.mainContext.hasChanges)
    }

    func testReplySelectionCanNarrowButNeverAddAnotherQuestionsMemory() throws {
        let db = try database()
        let chat = Conversation()
        chat.assistanceSettings.usePersonalMemory = true
        let memories = (0..<3).map { PersonalMemory(content: "Fact \($0)") }
        for item in memories { db.mainContext.insert(item) }
        let first = ChatMessage(role: .user, content: "First")
        let second = ChatMessage(role: .user, content: "Second")
        let answer = ChatMessage(role: .assistant, content: "Reply to second")
        second.assistanceMetadata.selectedMemoryIDs = [memories[0].id, memories[1].id]
        answer.assistanceMetadata.selectedMemoryIDs = [memories[1].id, memories[2].id]
        try insert(chat, [first, second, answer], in: db.mainContext)
        let edit = try TurnReviewPrompt.draft(text: "New first", attachments: [], options: .init(), in: chat, replacing: first)
        XCTAssertNil(edit.options.selectedMemoryIDs)
        let retry = try TurnReviewPrompt.reply(answer, continuing: false, in: chat)
        XCTAssertEqual(retry.options.selectedMemoryIDs, [memories[1].id])
        XCTAssertEqual(try retry.reviewedMemories(in: chat, context: db.mainContext).map(\.id), [memories[1].id])
        let meta = SendTargetPlanner.replyMetadata(for: answer, prior: [first, second], reviewedMemoryIDs: [memories[2].id])
        XCTAssertEqual(meta.selectedMemoryIDs, [])
    }

    func testMissingOriginalQuestionPreventsDraftRecoveryFromEditingAnotherTurn() throws {
        let question = ChatMessage(role: .user, content: "Unrelated")
        let error = ChatMessage(role: .assistant)
        error.errorMessage = "Failed"
        error.assistanceMetadata.originalQuestionID = UUID()
        XCTAssertNil(TurnRetry.question(in: [question, error], replyID: error.id))
        error.assistanceMetadata.originalQuestionID = question.id
        XCTAssertEqual(TurnRetry.question(in: [question, error], replyID: error.id)?.id, question.id)
        question.assistanceMetadata.isExcludedFromContext = true
        XCTAssertNil(TurnRetry.question(in: [question, error], replyID: error.id))
    }
}
