import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class TokenSavingsTests: XCTestCase {
    func testSettingsRoundTrip() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = AppPreferences(defaults: defaults)
        XCTAssertEqual(first.historyTextBudget, 0)
        XCTAssertTrue(first.excerptHistoricalDocuments)
        XCTAssertFalse(first.batchRollingSummaries || first.relevantMemoryOnly || first.deduplicateToolResults)
        XCTAssertEqual(first.friendMemoryInterval, 4)
        XCTAssertEqual(first.toolRoundLimit, 6)
        XCTAssertEqual(first.mediaMessageLimit, 2)
        XCTAssertEqual(first.automaticPassageLimit, 4)
        XCTAssertEqual(first.toolPassageLimit, 5)
        first.friendMemoryInterval = 0
        first.toolRoundLimit = 3
        first.mediaMessageLimit = 0
        first.compactKnowledgeReferences = true
        first.historyTextBudget = 2048
        first.excerptHistoricalDocuments = false
        first.batchRollingSummaries = true
        first.relevantMemoryOnly = true
        first.deduplicateToolResults = true
        let next = AppPreferences(defaults: defaults)
        XCTAssertEqual(next.friendMemoryInterval, 0)
        XCTAssertEqual(next.toolRoundLimit, 3)
        XCTAssertEqual(next.mediaMessageLimit, 0)
        XCTAssertEqual(next.automaticPassageLimit, 2)
        XCTAssertEqual(next.toolPassageLimit, 2)
        XCTAssertEqual(next.historyTextBudget, 2048)
        XCTAssertFalse(next.excerptHistoricalDocuments)
        XCTAssertTrue(next.batchRollingSummaries && next.relevantMemoryOnly && next.deduplicateToolResults)
    }

    func testBudgetProtectsCurrentQuestionAndPendingSummaryMessages() {
        let p = AppPreferences.shared
        let previous = (p.historyTextBudget, p.batchRollingSummaries, p.autoRollingSummaryEnabled)
        defer { (p.historyTextBudget, p.batchRollingSummaries, p.autoRollingSummaryEnabled) = previous }
        let chat = Conversation()
        let messages = (0..<8).map { ChatMessage(role: $0.isMultiple(of: 2) ? .user : .assistant,
                                                   content: "turn \($0)", sortIndex: $0) }
        p.historyTextBudget = 0
        p.autoRollingSummaryEnabled = true
        p.batchRollingSummaries = true
        XCTAssertEqual(PromptHistoryWindow.messages(messages, limit: 4, conversation: chat).count, 8)
        p.batchRollingSummaries = false
        XCTAssertEqual(PromptHistoryWindow.messages(messages, limit: 4, conversation: chat).count, 4)
        p.historyTextBudget = 2048
        messages[5].content = String(repeating: "甲", count: 4_000)
        messages[6].content = String(repeating: "乙", count: 4_000)
        XCTAssertEqual(PromptHistoryWindow.messages(messages, limit: 4).map(\.id), messages.suffix(2).map(\.id))
        XCTAssertEqual(PromptHistoryWindow.messages(messages, limit: 0).count, 8)
    }

    func testRelevantMemoryHonorsExplicitSelection() throws {
        let container = try ModelContainer(for: PersonalMemory.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let relevant = PersonalMemory(content: "喜欢足球比赛")
        let unrelated = PersonalMemory(content: "爱喝红茶")
        context.insert(relevant)
        context.insert(unrelated)
        let p = AppPreferences.shared
        let previous = p.relevantMemoryOnly
        defer { p.relevantMemoryOnly = previous }
        p.relevantMemoryOnly = true
        XCTAssertEqual(try PersonalMemory.entries(in: context, topic: "聊聊足球").map(\.id), [relevant.id])
        XCTAssertEqual(try PersonalMemory.entries(in: context, allowedIDs: [unrelated.id], topic: "足球").map(\.id), [unrelated.id])
        XCTAssertTrue(try PersonalMemory.entries(in: context, topic: "旅行").isEmpty)
    }

    func testCompactContinuationLimitsSavedEvidenceWithoutChangingCitations() {
        let prefs = AppPreferences.shared
        let previous = prefs.compactKnowledgeReferences
        defer { prefs.compactKnowledgeReferences = previous }
        let volumeID = UUID()
        let passages = (1...6).map {
            KnowledgePassage(id: $0, volumeID: volumeID, documentTitle: "Book", sectionTitle: "Section", excerpt: "Excerpt \($0)")
        }
        let saved = KnowledgeEvidence(query: "Topic", passages: passages)
        prefs.compactKnowledgeReferences = true
        XCTAssertEqual(saved.forAutomaticPrompt.passages, Array(passages.prefix(2)))
        prefs.compactKnowledgeReferences = false
        XCTAssertEqual(saved.forAutomaticPrompt, saved)
    }

    func testOnlyIdenticalToolContentIsReplaced() {
        let page = LLMToolCall(id: "first", name: "read_webpage", argumentsJSON: "{}")
        let record = ToolCallRecord(id: page.id, name: page.name, argumentsSummary: "", resultSummary: "", succeeded: true)
        var refs = ToolResultReferences()
        let result = AgentToolRunner.ExecutionOutput(toolOutputJSON: "full page", record: record)
        XCTAssertEqual(refs.content(for: result, call: page), "full page")
        XCTAssertTrue(refs.content(for: result, call: page).contains("first"))
        let updated = AgentToolRunner.ExecutionOutput(toolOutputJSON: "updated page", record: record)
        XCTAssertEqual(refs.content(for: updated, call: page), "updated page")
        let passage = KnowledgePassage(id: 1, volumeID: UUID(), documentTitle: "A", sectionTitle: "B", excerpt: "original passage")
        var other = passage
        other.excerpt = "new passage"
        let evidence = KnowledgeEvidence(query: "B", passages: [passage, other])
        let text = evidence.promptText(previousPassages: [passage])
        XCTAssertFalse(text.contains(passage.excerpt))
        XCTAssertTrue(text.contains(other.excerpt))
        XCTAssertTrue(text.contains(ReadingCitation(passage).marker))
    }
}
