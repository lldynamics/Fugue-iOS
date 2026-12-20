import SwiftData
import XCTest
@testable import iOSBox
import FugueCore

@MainActor
final class ModelRecommendationTests: XCTestCase {
    private func account(_ specs: [ModelSpec], api: APIProtocolType = .openAICompatible) -> ProviderConfig {
        ProviderConfig(name: "Local", protocolType: api, baseURL: "http://127.0.0.1/v1", models: specs)
    }

    private func attempt(_ spec: ModelSpec, _ provider: ProviderConfig, _ status: RequestStatus,
                         kind: RequestKind = .answer, ms: Int? = nil, at: TimeInterval = 0) -> RequestRecord {
        let row = RequestRecord(target: provider.makeTarget(for: spec), spec: nil, conversationID: UUID(), messageID: UUID(),
                                kind: kind, now: Date(timeIntervalSince1970: at))
        row.firstContentMs = ms
        row.finish(status, elapsedMs: 100)
        return row
    }

    func testReliabilityUsesRecentComparableAttemptsAndSeparatesAccounts() throws {
        let fast = ModelSpec(id: "fast"), steady = ModelSpec(id: "steady")
        let provider = account([fast, steady]), other = account([fast])
        var rows = [
            attempt(fast, provider, .succeeded, ms: 20),
            attempt(fast, provider, .incomplete, kind: .regeneration, at: 1),
            attempt(fast, provider, .failed, kind: .continuation, at: 2),
            attempt(fast, provider, .failed, kind: .modelTask),
            attempt(fast, provider, .cancelled),
            attempt(fast, provider, .running),
            attempt(fast, provider, .blocked),
            attempt(fast, other, .succeeded, ms: 30),
            attempt(steady, provider, .succeeded, ms: 400),
            attempt(steady, provider, .succeeded, ms: 200)
        ]
        rows[2].httpStatus = 504
        let oldProtocol = attempt(steady, provider, .failed)
        oldProtocol.protocolRaw = APIProtocolType.gemini.rawValue
        rows.append(oldProtocol)
        let reliable = ModelRecommendation.rank(providers: [provider], recent: rows, requirement: "全部",
                                                preference: "稳定优先", currency: "USD", budget: "", estimate: 900)
        XCTAssertEqual(reliable.map(\.model.spec.id), ["steady", "fast"])
        let sample = try XCTUnwrap(reliable.last?.performance)
        XCTAssertEqual(sample.attempts, 3)
        XCTAssertEqual(sample.successes, 1)
        XCTAssertTrue(sample.lastFailure?.contains("504") == true)
        XCTAssertEqual(sample.medianMS, 20)
        XCTAssertEqual(reliable.first?.performance.medianMS, 300)
        let quickest = ModelRecommendation.rank(providers: [provider], recent: rows, requirement: "全部",
                                                preference: "速度优先", currency: "USD", budget: "", estimate: 900)
        XCTAssertEqual(quickest.first?.model.spec.id, fast.id)
        let newer = (1...20).map { attempt(fast, provider, .succeeded, at: TimeInterval(100 + $0)) }
        let refreshed = ModelRecommendation.rank(providers: [provider], recent: rows + newer, requirement: "全部",
                                                 preference: "稳定优先", currency: "USD", budget: "", estimate: 900)
        XCTAssertEqual(refreshed.first?.performance.successes, 20)
        XCTAssertNil(refreshed.first?.performance.lastFailure)
    }

    func testBudgetUnknownAndLongTierFollowQuotedCurrency() throws {
        var spec = ModelSpec(id: "priced")
        spec.priceCurrency = "USD"
        spec.inputPricePerMillion = 1
        spec.outputPricePerMillion = 3
        spec.priceSource = .openAIShortContext
        spec.longContextInputPricePerMillion = 2
        spec.longContextOutputPricePerMillion = 4
        let other = ModelSpec(id: "unknown")
        let provider = account([other, spec])
        func ranked(_ budget: String) -> [String] {
            ModelRecommendation.rank(providers: [provider], recent: [], requirement: "全部", preference: "省钱优先",
                                     currency: "USD", budget: budget, estimate: 1_000).map(\.model.spec.id)
        }
        XCTAssertEqual(ranked(""), ["priced", "unknown"])
        XCTAssertEqual(ranked("0,004"), ["priced"])
        XCTAssertTrue(ranked("0.0039").isEmpty)
        XCTAssertTrue(ranked("NaN").isEmpty)
        XCTAssertTrue(ranked("inf").isEmpty)
        XCTAssertEqual(try XCTUnwrap(ModelRecommendation.cost(spec, currency: "USD", input: 300_000, output: 1_000)),
                       0.604, accuracy: 0.000_001)
        XCTAssertNil(ModelRecommendation.cost(spec, currency: "CNY", input: 10, output: 5))
        spec.priceSource = .variableRoute
        XCTAssertNil(ModelRecommendation.cost(spec, currency: "USD", input: 10, output: 5))
    }

    func testSelectedMemoriesRecomputeInputAndBudgetAgainstTheSamePrompt() throws {
        let db = try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                                    configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let chat = Conversation()
        chat.assistanceSettings.usePersonalMemory = true
        db.mainContext.insert(chat)
        var spec = ModelSpec(id: "priced")
        spec.priceCurrency = "USD"
        spec.inputPricePerMillion = 20
        spec.outputPricePerMillion = 2
        let provider = account([spec])
        let target = provider.makeTarget(for: spec)
        chat.primaryTarget = target
        let memories = (0..<60).map { PersonalMemory(content: String(repeating: "record \($0) ", count: 80)) }
        for memory in memories { db.mainContext.insert(memory) }
        try db.mainContext.save()
        func estimate(_ selected: Set<UUID>) -> TokenEstimator.Estimate {
            TokenEstimator.estimateUpcomingInput(conversation: chat, providers: [provider], draftText: "record",
                attachments: [], quotedText: nil, target: target, selectedMemoryIDs: selected)
        }
        let some = estimate(Set(memories.prefix(4).map(\.id)))
        let all = estimate(Set(memories.map(\.id)))
        let none = estimate([])
        XCTAssertGreaterThan(all.memory, some.memory)
        XCTAssertEqual(none.memory, 0)
        let output = chat.maxOutputTokens > 0 ? chat.maxOutputTokens : 1000
        let limit = try XCTUnwrap(ModelRecommendation.cost(spec, currency: "USD", input: some.inputTokens + 5, output: output))
        let review = TurnCostReview(targets: [target], providers: [provider], conversation: chat,
                                    turnBudget: .init(currency: "USD", amount: limit), context: db.mainContext)
        XCTAssertNil(review.evaluate([some]).spendingNotice)
        XCTAssertNotNil(review.evaluate([all]).spendingNotice)
        XCTAssertNil(review.evaluate([none]).spendingNotice)
        XCTAssertEqual(review.evaluate([all]).inputs.first?.tokens, all.inputTokens)
    }

    func testEstimatesUseCandidateProtocolMultipleReferencesAndCurrentHistoryChoice() throws {
        let db = try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                                    configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let chat = Conversation()
        db.mainContext.insert(chat)
        let message = ChatMessage(role: .user, content: String(repeating: "历史", count: 1_000))
        message.conversation = chat
        db.mainContext.insert(message)
        let spec = ModelSpec(id: "shared-id")
        let providers = [account([spec]), account([spec], api: .anthropic)]
        let file = MessageAttachment(kind: .document, fileName: "a.pdf", mimeType: "application/pdf", dataBase64: "AQ==",
                                     extractedText: "sample", byteSize: 1)
        let materials = ["A", "B"].map { ChatMaterial(text: String(repeating: $0, count: 1_200), origin: nil) }
        let draft = ChatDraft(text: "compare", attachments: [file], quotedText: ChatMaterial.composed(materials), quotedMaterials: materials)
        func results(_ options: ComposerRequestOptions) -> [ModelRecommendation.Candidate] {
            ModelRecommendation.rank(providers: providers, recent: [], requirement: "全部", preference: "稳定优先",
                                     currency: "USD", budget: "", conversation: chat, draft: draft, options: options)
        }
        let candidates = results(.init(historySelection: .question))
        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(Set(candidates.map(\.input)).count, 2)
        for item in candidates {
            let expected = TokenEstimator.estimateUpcomingInput(conversation: chat, providers: providers,
                draftText: draft.text, attachments: [file], quotedText: draft.quotedText,
                target: item.model.provider.makeTarget(for: spec), quotedMaterials: materials, historySelection: .question)
            XCTAssertEqual(item.input, expected.inputTokens)
            XCTAssertGreaterThan(expected.references, 600)
        }
        XCTAssertGreaterThan(try XCTUnwrap(results(.init()).map(\.input).min()), try XCTUnwrap(candidates.map(\.input).min()))
        XCTAssertNil(chat.primaryTarget)
        XCTAssertEqual(try db.mainContext.fetchCount(FetchDescriptor<RequestRecord>()), 0)
    }

    func testDraftCombinesProbeNeedsAndLongInputDefersSmallWindow() {
        let image = MessageAttachment(kind: .image, fileName: "photo.png", mimeType: "image/png", byteSize: 1)
        let pdf = MessageAttachment(kind: .document, fileName: "reference.pdf", mimeType: "application/pdf",
                                    dataBase64: "AQ==", byteSize: 1)
        XCTAssertEqual(ModelRecommendation.needs("当前草稿", attachments: [image, pdf], api: .anthropic, tools: true),
                       [.image, .pdf, .tool])
        XCTAssertEqual(ModelRecommendation.needs("当前草稿", attachments: [image, pdf], api: .openAICompatible, tools: false),
                       [.image])
        XCTAssertEqual(ModelRecommendation.needs("全部", attachments: [image, pdf], api: .gemini, tools: true), [])
        let small = ModelSpec(id: "gpt-3.5"), large = ModelSpec(id: "gpt-4.1")
        let provider = account([small, large])
        let ranked = ModelRecommendation.rank(providers: [provider], recent: [attempt(small, provider, .succeeded, ms: 1)],
                                              requirement: "全部", preference: "速度优先", currency: "USD", budget: "", estimate: 80_000)
        XCTAssertEqual(ranked.first?.model.spec.id, large.id)
        XCTAssertTrue(ranked.last?.exceedsWindow == true)
    }
}
