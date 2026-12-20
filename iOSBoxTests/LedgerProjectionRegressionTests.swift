import Combine
import SwiftData
import UIKit
import XCTest
@testable import iOSBox
import FugueCore

@MainActor
final class LedgerProjectionRegressionTests: XCTestCase {
    private func database() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func testWorkspaceDateChangesArriveOnMainThreadWhenPostedInBackground() async {
        let center = NotificationCenter()
        let day = expectation(description: "Calendar day changed")
        let clock = expectation(description: "Significant time change")
        let significantChange = UIApplication.significantTimeChangeNotification
        let subscription = center.workspaceDateChanges.sink { @Sendable notification in
            XCTAssertTrue(Thread.isMainThread, notification.name.rawValue)
            switch notification.name {
            case .NSCalendarDayChanged: day.fulfill()
            case significantChange: clock.fulfill()
            default: XCTFail("Unexpected date change")
            }
        }
        defer { subscription.cancel() }
        DispatchQueue.global().async {
            center.post(name: .NSCalendarDayChanged, object: nil)
            center.post(name: significantChange, object: nil)
        }
        await fulfillment(of: [day, clock], timeout: 5)
    }

    func testAllTimeReportAndFilteredPagesIncludeRowsPastFiveHundred() async throws {
        let db = try database()
        let ctx = db.mainContext
        let now = Date()
        let boundary = try XCTUnwrap(Calendar.current.dateInterval(of: .month, for: now)).start
        let providers = ["recent", "old"].map { name in
            ProviderConfig(name: name, protocolType: .openAICompatible, baseURL: "https://example.test", models: [ModelSpec(id: name)])
        }
        for index in 0...500 {
            let provider = providers[index == 500 ? 1 : 0]
            let row = RequestRecord(target: provider.makeTarget(for: provider.models[0]), spec: nil,
                                    conversationID: UUID(), messageID: UUID(), kind: .answer)
            row.startedAt = index == 500 ? boundary.addingTimeInterval(-1) : boundary.addingTimeInterval(Double(index))
            row.inputPricePerMillion = index == 500 ? 10 : 1
            row.outputPricePerMillion = 0
            row.currency = "USD"
            row.promptTokens = 1_000_000
            row.completionTokens = 10
            row.isStreamed = true
            row.outputChunkCount = 2
            row.firstContentMs = 100
            row.lastOutputMs = 1100
            row.finish(.succeeded, elapsedMs: 1150)
            ctx.insert(row)
        }
        try ctx.save()
        var scope = LedgerScope(period: .all, referenceDate: now, monthAnchor: now)
        let report = try await LedgerReport.load(scope: scope, container: db)
        XCTAssertEqual(report.count, 501)
        XCTAssertEqual(report.charges.totals, ["USD": 510])
        XCTAssertEqual(report.monthlyCosts, ["USD": 500])
        XCTAssertEqual(report.trend.map(\.requestCount), [1, 500])
        XCTAssertEqual(report.speedSummary?.count, 501)
        XCTAssertEqual(report.speedSummary?.tps, 10)
        XCTAssertEqual(report.groups.count, 2)
        XCTAssertEqual(report.modelOptions, ["old", "recent"])
        XCTAssertEqual(try ctx.fetch(scope.descriptor(detailLimit: 50)).count, 50)
        scope.providerID = providers[1].id
        scope.modelID = "old"
        let filtered = try await LedgerReport.load(scope: scope, container: db)
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered.charges.totals, ["USD": 10])
        XCTAssertEqual(filtered.monthlyCosts, report.monthlyCosts)
        XCTAssertEqual(filtered.modelOptions, ["old"])
        XCTAssertEqual(try ctx.fetch(scope.descriptor(detailLimit: 50)).map(\.modelID), ["old"])
    }

    func testReviewBudgetSeparatesProjectFromMonthAndInvalidatesOnChanges() throws {
        let db = try database()
        let context = db.mainContext
        let reference = Date()
        let month = try XCTUnwrap(Calendar.current.dateInterval(of: .month, for: reference))
        let project = ChatProject(name: "A", spendingLimit: 9, currency: "USD")
        let chat = Conversation(), other = Conversation()
        chat.assistanceSettings.project = project
        context.insert(chat)
        context.insert(other)
        var spec = ModelSpec(id: "unit")
        spec.priceCurrency = "USD"
        spec.inputPricePerMillion = 2
        spec.outputPricePerMillion = 0
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAICompatible,
                                      baseURL: "https://example.test", models: [spec])
        let target = provider.makeTarget(for: spec)
        func add(_ owner: Conversation, _ date: Date, _ kind: RequestKind = .answer) -> RequestRecord {
            let row = RequestRecord(target: target, spec: spec, conversationID: owner.id,
                                    messageID: UUID(), kind: kind, now: date)
            row.promptTokens = 1_000_000
            row.completionTokens = 0
            row.finish(.succeeded, elapsedMs: 1)
            context.insert(row)
            return row
        }
        let first = add(chat, month.start)
        _ = add(chat, month.start.addingTimeInterval(-1))
        _ = add(other, month.start)
        _ = add(other, month.start)
        _ = add(chat, reference, .webSearch)
        try context.save()
        func projection(_ now: Date) -> TurnCostReview {
            TurnCostReview(targets: [target], providers: [provider], conversation: chat, turnBudget: nil,
                           context: context, monthly: .init(limit: 10, currency: "USD", alertRatio: 0.8, context: context, now: now))
        }
        let before = projection(reference)
        XCTAssertEqual(before.limits.first?.spent, 4)
        XCTAssertEqual(before.monthly?.spent, 6)
        XCTAssertEqual(projection(month.end).monthly?.spent, 0)
        XCTAssertNotNil(before.monthly?.notice([]))
        first.inputPricePerMillion = 2.000001
        try context.save()
        let after = projection(reference)
        XCTAssertNotEqual(before.monthly, after.monthly)
        XCTAssertNotEqual(before.limits, after.limits)
        first.currency = "CNY"
        try context.save()
        let mixed = projection(reference)
        XCTAssertNil(mixed.limits.first?.spent)
        XCTAssertEqual(mixed.monthly?.spent, 4)
        XCTAssertNotNil(mixed.evaluate([]).spendingNotice)
    }

    func testMonthlySpendUsesCommittedRowsAndSurvivesBackfillRemovalAndMonthChange() async throws {
        let db = try database()
        let ctx = db.mainContext
        let spec = ModelSpec(id: "fixture")
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAICompatible,
                                      baseURL: "https://example.test", models: [spec])
        let record = RequestRecord(target: provider.makeTarget(for: spec), spec: spec, conversationID: UUID(),
                                   messageID: UUID(), kind: .answer)
        record.promptTokens = 1_000_000
        record.completionTokens = 0
        record.finish(.succeeded, elapsedMs: 1)
        ctx.insert(provider)
        ctx.insert(record)
        try ctx.save()
        let reader = MonthlySpendProjection()
        let id = record.persistentModelID
        let first = try await reader.text(in: db)
        XCTAssertNotNil(first)
        XCTAssertFalse(first?.contains("USD") == true)
        var priced = spec
        priced.priceCurrency = "USD"
        priced.inputPricePerMillion = 2
        priced.outputPricePerMillion = 3
        XCTAssertEqual(try RequestLedger.savePricing([.init(provider: provider, models: [priced], backfill: [priced])], in: ctx), 1)
        let after = try await reader.text(in: db, changed: [id])
        XCTAssertTrue(after?.contains("USD 2") == true, after ?? "nil")
        let otherMonth = try XCTUnwrap(Calendar.current.date(byAdding: .month, value: 1, to: .now))
        let next = try await reader.text(in: db, changed: [], now: otherMonth)
        XCTAssertNil(next)
        let restored = try await reader.text(in: db)
        XCTAssertEqual(restored, after)
        ctx.delete(record)
        try ctx.save()
        let removed = try await reader.text(in: db, changed: [id])
        XCTAssertNil(removed)
    }

    func testPricingFailureRollsBackModelAndLedgerWithoutPublishingSidecar() throws {
        let db = try database()
        let ctx = db.mainContext
        let initial = ModelSpec(id: "fixture")
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAICompatible,
                                      baseURL: "https://example.test", models: [initial])
        let item = RequestRecord(target: provider.makeTarget(for: initial), spec: initial,
                                 conversationID: UUID(), messageID: UUID(), kind: .answer)
        ctx.insert(provider)
        ctx.insert(item)
        try ctx.save()
        provider.name = "Unrelated edit"
        var price = initial
        price.priceCurrency = "USD"
        price.inputPricePerMillion = 2
        price.outputPricePerMillion = 8
        price.cacheReadPricePerMillion = 1
        let plan = RequestLedger.PricingChange(provider: provider, models: [price], backfill: [price])
        XCTAssertThrowsError(try RequestLedger.savePricing([plan], in: ctx) { _ in throw CocoaError(.fileWriteOutOfSpace) })
        let verify = ModelContext(db)
        XCTAssertNil(try verify.fetch(FetchDescriptor<RequestRecord>()).first?.inputPricePerMillion)
        let saved = try XCTUnwrap(try verify.fetch(FetchDescriptor<ProviderConfig>()).first)
        XCTAssertEqual(saved.name, "Unrelated edit")
        XCTAssertNil(saved.models.first?.inputPricePerMillion)
        XCTAssertNil(item.cacheReadPricePerMillion)
        XCTAssertEqual(try RequestLedger.savePricing([plan], in: ctx), 1)
        XCTAssertEqual(item.cacheReadPricePerMillion, 1)
    }

    func testPricedRowWithoutUsageAndSwitchingToAnotherDatabase() async throws {
        let first = try database()
        let second = try database()
        var spec = ModelSpec(id: "fixture")
        spec.priceCurrency = "USD"
        spec.inputPricePerMillion = 2
        spec.outputPricePerMillion = 4
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAICompatible,
                                      baseURL: "https://example.test", models: [spec])
        let row = RequestRecord(target: provider.makeTarget(for: spec), spec: spec, conversationID: UUID(),
                                messageID: UUID(), kind: .answer)
        row.finish(.succeeded, elapsedMs: 1)
        first.mainContext.insert(row)
        try first.mainContext.save()
        let reader = MonthlySpendProjection()
        let original = try await reader.text(in: first)
        XCTAssertTrue(original?.contains(String(localized: "缺少用量")) == true)
        let other = try await reader.text(in: second, changed: [])
        XCTAssertNil(other)
        let again = try await reader.text(in: first, changed: [])
        XCTAssertEqual(again, original)
    }

    func testImportedMonthlySpendSurvivesReopeningTheDatabase() async throws {
        let source = try database()
        var spec = ModelSpec(id: "fixture")
        spec.priceCurrency = "USD"
        spec.inputPricePerMillion = 2
        spec.outputPricePerMillion = 4
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAICompatible,
                                      baseURL: "https://example.test", models: [spec])
        let row = RequestRecord(target: provider.makeTarget(for: spec), spec: spec, conversationID: UUID(),
                                messageID: UUID(), kind: .answer)
        row.promptTokens = 1_000_000
        row.completionTokens = 500_000
        row.finish(.succeeded, elapsedMs: 1)
        source.mainContext.insert(row)
        try source.mainContext.save()
        let bindings = PresetKnowledgeStore(fileURL: nil)
        let archive = try BackupService.makeArchive(context: source.mainContext, knowledgeStore: bindings)
        let folder = try TestStoreDirectory.make()
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let config = ModelConfiguration(schema: schema, url: folder.appendingPathComponent("monthly.store"), cloudKitDatabase: .none)
        do {
            let target = try ModelContainer(for: schema, configurations: config)
            let reader = MonthlySpendProjection()
            let before = try await reader.text(in: target)
            XCTAssertNil(before)
            _ = try BackupService.apply(.full(archive), to: target.mainContext, knowledgeStore: bindings)
            let after = try await reader.text(in: target)
            XCTAssertTrue(after?.contains("USD 4") == true, after ?? "nil")
        }
        let reopened = try ModelContainer(for: schema, configurations: config)
        let restored = try await MonthlySpendProjection().text(in: reopened)
        XCTAssertTrue(restored?.contains("USD 4") == true, restored ?? "nil")
    }
}
