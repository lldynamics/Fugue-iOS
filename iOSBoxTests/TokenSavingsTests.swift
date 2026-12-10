import SwiftData
import XCTest
@testable import iOSBox

/// These integration tests exercise the shared engine with explicitly chosen defaults.
@MainActor
func useStandardTokenSavingsForTest() -> () -> Void {
    let prefs = AppPreferences.shared
    let preset = prefs.tokenSavingsPreset
    let options = TokenSavingsOptions(prefs)
    let customKey = "iosbox.pref.customTokenSavings"
    let savedCustom = UserDefaults.standard.data(forKey: customKey)
    prefs.selectTokenSavingsPreset(.standard)
    return {
        prefs.selectTokenSavingsPreset(preset)
        if preset == .custom { options.apply(to: prefs) }
        UserDefaults.standard.set(savedCustom, forKey: customKey)
    }
}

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

    func testPresetSwitchingAndCustomRestoreAcrossLaunches() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertEqual(prefs.tokenSavingsPreset, .standard)
        XCTAssertEqual(TokenSavingsOptions(prefs), .standard)

        prefs.selectTokenSavingsPreset(.economy)
        XCTAssertEqual(prefs.tokenSavingsPreset, .economy)
        XCTAssertEqual(TokenSavingsOptions(prefs), .economy)
        prefs.defaultUtilityTargetID = "chosen-provider/model"
        prefs.imageUploadQuality = .high
        XCTAssertEqual(prefs.tokenSavingsPreset, .economy)

        prefs.selectTokenSavingsPreset(.custom)
        XCTAssertEqual(prefs.tokenSavingsPreset, .custom)
        XCTAssertEqual(TokenSavingsOptions(prefs), .economy)
        prefs.historyTextBudget = 8192
        prefs.autoRollingSummaryEnabled = true
        let custom = TokenSavingsOptions(prefs)
        prefs.selectTokenSavingsPreset(.standard)
        XCTAssertEqual(TokenSavingsOptions(prefs), .standard)

        let reopened = AppPreferences(defaults: defaults)
        XCTAssertEqual(reopened.tokenSavingsPreset, .standard)
        reopened.selectTokenSavingsPreset(.economy)
        reopened.selectTokenSavingsPreset(.custom)
        XCTAssertEqual(TokenSavingsOptions(reopened), custom)
        XCTAssertEqual(reopened.defaultUtilityTargetID, "chosen-provider/model")
        XCTAssertEqual(reopened.imageUploadQuality, .high)
        reopened.selectTokenSavingsPreset(.economy)
        reopened.toolRoundLimit = 3
        XCTAssertEqual(reopened.tokenSavingsPreset, .custom)
        XCTAssertEqual(AppPreferences(defaults: defaults).toolRoundLimit, 3)
        XCTAssertEqual(AppPreferences(defaults: defaults).tokenSavingsPreset, .custom)
    }

    func testExistingIndividualSettingsBecomeCustomWithoutReapplyingDefaults() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(8, forKey: "iosbox.pref.friendMemoryInterval")
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertEqual(prefs.tokenSavingsPreset, .custom)
        XCTAssertEqual(prefs.friendMemoryInterval, 8)
        XCTAssertEqual(prefs.historyTextBudget, 0)
        prefs.selectTokenSavingsPreset(.standard)
        XCTAssertEqual(prefs.friendMemoryInterval, 4)
        prefs.selectTokenSavingsPreset(.custom)
        XCTAssertEqual(prefs.friendMemoryInterval, 8)
        XCTAssertEqual(prefs.historyTextBudget, 0)
    }

    func testLaunchArgumentStringBooleansAndIntChoicesAreParsed() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("YES", forKey: "iosbox.pref.moduleEnglishCoachEnabled")
        defaults.set("YES", forKey: "iosbox.pref.moduleGroupChatEnabled")
        defaults.set("NO", forKey: "iosbox.pref.moduleArenaEnabled")
        defaults.set("8192", forKey: "iosbox.pref.historyTextBudget")
        defaults.set("bad", forKey: "iosbox.pref.friendMemoryInterval")

        let prefs = AppPreferences(defaults: defaults)
        XCTAssertTrue(prefs.moduleEnglishCoachEnabled)
        XCTAssertTrue(prefs.moduleGroupChatEnabled)
        XCTAssertFalse(prefs.moduleArenaEnabled)
        XCTAssertEqual(prefs.historyTextBudget, 8192)
        XCTAssertEqual(prefs.friendMemoryInterval, FriendMemoryStore.autoExtractMinNewMessages)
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
        XCTAssertEqual(PromptHistoryWindow.messages(messages, limit: 0).map(\.id), messages.suffix(2).map(\.id))
        messages[5].content = "short"
        messages[6].content = "read"
        messages[6].attachments = [.init(kind: .document, fileName: "fixture", mimeType: "text/plain",
                                         extractedText: String(repeating: "甲", count: 4_000), byteSize: 12_000)]
        XCTAssertEqual(PromptHistoryWindow.messages(messages, limit: 0).map(\.id), messages.suffix(2).map(\.id))
        p.historyTextBudget = 0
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

    func testOldToolOutputIsRestoredOnlyWhenReferenced() {
        var refs = ToolResultReferences()
        let page = String(repeating: "page ", count: 1_200)
        let passage = KnowledgePassage(id: 1, volumeID: UUID(), documentTitle: "Book", sectionTitle: "Part",
                                      excerpt: String(repeating: "excerpt ", count: 700))
        let evidence = KnowledgeEvidence(query: "topic", passages: [passage])
        func result(_ id: String, _ text: String, evidence: KnowledgeEvidence? = nil) -> LLMPromptMessage {
            let name = evidence == nil ? "read_webpage" : "search_documents"
            let call = LLMToolCall(id: id, name: name, argumentsJSON: "{}")
            let record = ToolCallRecord(id: id, name: name, argumentsSummary: "", resultSummary: "", succeeded: true)
            let output = AgentToolRunner.ExecutionOutput(toolOutputJSON: text, record: record, knowledgeEvidence: evidence)
            return LLMPromptMessage(role: .tool, content: refs.content(for: output, call: call), toolCallID: id, toolName: name)
        }
        let round = LLMPromptMessage(role: .assistant, content: "")
        let original = result("original", page), document = result("document", "", evidence: evidence)
        let other = result("unrelated", String(repeating: "other ", count: 1_200))
        var history = [round, original, document, other, round, result("latest", "last")]
        let before = refs.compactHistory(history)
        XCTAssertLessThan(before[1].content.count, original.content.count)
        XCTAssertLessThan(before[2].content.count, document.content.count)
        history += [round, result("repeatPage", page), result("repeatDocument", "", evidence: evidence)]
        let after = refs.compactHistory(history)
        XCTAssertEqual(after[1].content, original.content)
        XCTAssertEqual(after[2].content, document.content)
        XCTAssertLessThan(after[3].content.count, other.content.count)
        XCTAssertTrue(after[7].content.contains("original"))
        XCTAssertTrue(after[8].content.contains("excerpt_previously_supplied"))
        XCTAssertFalse(after[8].content.contains(passage.excerpt))
    }

    func testPDFEstimateFollowsFileExtractedTextAndPlaceholderAcrossProtocols() {
        var pdf = MessageAttachment(kind: .document, fileName: "report.pdf", mimeType: "application/pdf",
                                    dataBase64: "AA==", extractedText: nil, byteSize: 900_000,
                                    textCoverage: .init(totalPages: 20, pagesWithText: 0, ocrPages: 0, isTruncated: false))
        func estimate(_ api: APIProtocolType) -> Int {
            TokenEstimator.estimateTokens(for: "", attachments: [pdf], api: api)
        }
        let placeholder = LLMMessagePreprocessor.composeTextWithDocuments(text: "", attachments: [pdf], includePDFText: true)
        XCTAssertEqual(estimate(.openAICompatible), TokenEstimator.estimateTokens(for: placeholder))
        pdf.sendOriginalPDF = true
        for api in APIProtocolType.allCases { XCTAssertEqual(estimate(api), 30_000) }
        pdf.dataBase64 = nil
        pdf.blobDigest = String(repeating: "a", count: 64)
        for api in APIProtocolType.allCases { XCTAssertEqual(estimate(api), 30_000) }
        pdf.blobDigest = nil
        for api in APIProtocolType.allCases {
            XCTAssertGreaterThan(estimate(api), 0)
            XCTAssertLessThan(estimate(api), 100)
        }
        pdf.extractedText = String(repeating: "报告", count: 150)
        for api in APIProtocolType.allCases {
            XCTAssertGreaterThan(estimate(api), 350)
            XCTAssertLessThan(estimate(api), 500)
        }
        pdf.dataBase64 = "AA=="
        pdf.sendOriginalPDF = false
        XCTAssertLessThan(estimate(.openAICompatible), 500)
        for api in [APIProtocolType.openAIResponses, .anthropic, .gemini] { XCTAssertEqual(estimate(api), 30_000) }
    }
}
