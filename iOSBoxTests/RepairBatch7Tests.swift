import SwiftData
import XCTest
import FugueCore
import FuguePersistence
import ZIPFoundation
@testable import iOSBox

@MainActor
final class RepairBatch7Tests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func testTwelveBoundVolumesStayWarmWithByteBudgetAndEvictOldestAtThirteen() {
        let ids = (0..<13).map { _ in UUID() }
        let cache = KnowledgeChunkCache(maxCachedTextBytes: 120)
        func store(_ id: UUID) {
            cache.store([KnowledgeChunk(chunkID: id.uuidString, volumeID: id, documentTitle: "T",
                sectionIndex: 0, sectionTitle: "S", text: "123456789", utf16Offset: 0)],
                for: id, ifCurrent: cache.captureEpoch(for: id))
        }
        for id in ids.prefix(12) { store(id) }
        for id in ids.prefix(12) { XCTAssertNotNil(cache.chunks(for: id)) }
        XCTAssertEqual(cache.cachedVolumeCount, 12)
        store(ids[12])
        XCTAssertNil(cache.chunks(for: ids[0]))
        XCTAssertEqual(cache.totalCachedBytes, 120)
    }

    func testLiveSpeakerReasoningFollowsFirstStreamedTextWithoutWaitingForSave() {
        XCTAssertTrue(MessageRowView.reasoningPrecedesBody(hasSpeaker: true, isStreaming: true, content: ""))
        XCTAssertFalse(MessageRowView.reasoningPrecedesBody(hasSpeaker: true, isStreaming: true, content: "partial"))
        XCTAssertFalse(MessageRowView.reasoningPrecedesBody(hasSpeaker: true, isStreaming: false, content: "saved"))
        XCTAssertTrue(MessageRowView.reasoningPrecedesBody(hasSpeaker: false, isStreaming: true, content: "partial"))
    }

    func testPreviewPreservesExtendedGraphemesAndFullCopy() {
        let text = String(repeating: "🎙️文e\u{301}\n", count: 4_100)
        let chunks = SentDocumentPreviewSheet.textChunks(text)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 4096 })
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(SentDocumentPreviewSheet.textChunks("").isEmpty)
    }

    func testZipEntryLimitsAreCheckedBeforeReadingInputAndArchiveStillWorks() throws {
        let zip = try Archive(data: Data(), accessMode: .create)
        XCTAssertThrowsError(try zip.addEntry(with: String(repeating: "文", count: 22_000),
                                              type: .file, uncompressedSize: Int64(1)) { _, _ in
            XCTFail("Invalid paths must not consume data")
            return Data()
        })
        XCTAssertThrowsError(try zip.addEntry(with: "large-link", type: .symlink, uncompressedSize: Int64(16_385)) { _, _ in
            XCTFail("Oversized links must not consume data")
            return Data()
        })
        let target = Data("relative.txt".utf8)
        try zip.addEntry(with: "link", type: .symlink, uncompressedSize: Int64(target.count)) { _, _ in target }
        let read = try Archive(data: XCTUnwrap(zip.data), accessMode: .read)
        let link = try XCTUnwrap(read["link"])
        var result = Data()
        _ = try read.extract(link) { result.append($0) }
        XCTAssertEqual(result, target)
    }

    func testBackgroundEstimateEqualsSendReviewAcrossProtocols() async {
        let attachment = MessageAttachment(kind: .document, fileName: "a.pdf", mimeType: "application/pdf",
                                            dataBase64: "AA==", extractedText: "fixture", byteSize: 1)
        let chat = Conversation(title: "Test")
        let draft = TokenEstimator.DraftInput(text: String(repeating: " 输入 👋 ", count: 500), attachments: [attachment],
                                             quote: "quote", materials: nil, group: false, windowAPI: .openAICompatible)
        let measured = await draft.measureInBackground(for: Set(APIProtocolType.allCases))
        for api in APIProtocolType.allCases {
            let model = ModelSpec(id: "unit")
            let provider = ProviderConfig(name: "Test", protocolType: api, baseURL: "https://example.com", models: [model])
            func estimate(_ input: TokenEstimator.DraftMeasurement?) -> TokenEstimator.Estimate {
                TokenEstimator.estimateUpcomingInput(conversation: chat, providers: [provider], draftText: draft.text,
                    attachments: draft.attachments, quotedText: draft.quote, target: provider.makeTarget(for: model),
                    omitMemory: true, measuredDraft: input)
            }
            let expected = estimate(nil)
            let result = estimate(measured)
            XCTAssertEqual(result.inputTokens, expected.inputTokens)
            XCTAssertEqual(result.question, expected.question)
            XCTAssertEqual(result.attachments, expected.attachments)
            XCTAssertEqual(result.references, expected.references)
        }
    }

    func testMonthlyProjectionAndPartialProjectBudgetRemainDistinct() async throws {
        let db = try database()
        let ctx = db.mainContext
        let project = ChatProject(name: "Test", spendingLimit: 8, currency: "USD")
        let chat = Conversation(title: "Test")
        chat.assistanceSettings.project = project
        ctx.insert(chat)
        var spec = ModelSpec(id: "fixture")
        spec.priceCurrency = "USD"
        spec.inputPricePerMillion = 2
        spec.outputPricePerMillion = 0
        let provider = ProviderConfig(name: "Model", protocolType: .openAICompatible,
                                      baseURL: "https://example.com", models: [spec])
        let month = try XCTUnwrap(LedgerPeriod.month.dateInterval())
        for date in [month.start.addingTimeInterval(-1), month.start, month.end, month.start] {
            let record = RequestRecord(target: provider.makeTarget(for: spec), spec: spec, conversationID: chat.id,
                                       messageID: UUID(), kind: .answer, now: date)
            if date != month.end {
                record.promptTokens = 1_000_000
                record.completionTokens = 0
            }
            record.finish(.succeeded, elapsedMs: 1)
            ctx.insert(record)
        }
        try ctx.save()
        let usage = try await RequestLedger.tokenUsage(in: db, month: month)
        XCTAssertEqual(usage.first?.input, 2_000_000)
        XCTAssertEqual(usage.first?.requests, 2)
        let totals = try TurnCostReview.spending(project: project, currency: "USD", context: ctx)
        XCTAssertFalse(totals.complete)
        XCTAssertEqual(totals.known, 6)
        let review = TurnCostReview(targets: [provider.makeTarget(for: spec)], providers: [provider],
                                    conversation: chat, turnBudget: nil, context: ctx)
        XCTAssertNil(review.limits.first?.spent)
        XCTAssertEqual(review.limits.first?.knownSubtotal, 6)
        XCTAssertNotNil(review.evaluate([]).spendingNotice)
    }
}
