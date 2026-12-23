import Foundation
import FugueCore
import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class LedgerPriceRecoveryTests: XCTestCase {
    private func database(at url: URL? = nil) throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let configuration = url.map { ModelConfiguration(schema: schema, url: $0, cloudKitDatabase: .none) }
            ?? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: configuration)
    }

    private func makeRow(in context: ModelContext, kind: RequestKind = .answer) -> (ProviderConfig, RequestRecord) {
        let model = ModelSpec(id: "example")
        let provider = ProviderConfig(name: "Acceptance", protocolType: .openAICompatible,
                                      baseURL: "https://example.test", models: [model])
        let row = RequestRecord(target: provider.makeTarget(for: model), spec: nil,
                                conversationID: UUID(), messageID: UUID(), kind: kind)
        context.insert(provider)
        context.insert(row)
        return (provider, row)
    }

    private func archive(_ record: RequestRecord.Snapshot) -> BackupService.DecodedBackup {
        .full(BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now, appVersion: "test",
                            providers: [], presets: [], conversations: [], requests: [record]))
    }

    private func pending(_ db: ModelContainer) throws -> [UUID: CachePriceSnapshotStore.Pair] {
        try PracticeMeterRecord.lookup(PracticeMeterRecord.priceJournalID, in: ModelContext(db))?.priceJournal()?.entries ?? [:]
    }

    func testCommittedPricesSurviveSidecarWriteFailureRestartAndRepair() throws {
        let folder = try TestStoreDirectory.make()
        let dbURL = folder.appendingPathComponent("ledger.store")
        let blocked = folder.appendingPathComponent("blocked")
        try Data("original blocker".utf8).write(to: blocked)
        let pricesFile = blocked.appendingPathComponent("prices.json")
        let id: UUID = try autoreleasepool {
            let db = try database(at: dbURL)
            let (provider, row) = makeRow(in: db.mainContext)
            try db.mainContext.save()
            var model = provider.models[0]
            model.priceCurrency = "USD"
            model.inputPricePerMillion = 2
            model.outputPricePerMillion = 5
            model.cacheReadPricePerMillion = 0.25
            let unavailable = CachePriceSnapshotStore(fileURL: pricesFile)
            XCTAssertEqual(try RequestLedger.savePricing([.init(provider: provider, models: [model], backfill: [model])],
                                                         in: db.mainContext, priceStore: unavailable), 1)
            XCTAssertEqual(unavailable.entry(for: row.id)?.read, 0.25)
            XCTAssertEqual(try pending(db)[row.id]?.read, 0.25)
            return row.id
        }
        let reopened = try database(at: dbURL)
        let restarted = CachePriceSnapshotStore(fileURL: pricesFile)
        XCTAssertNil(restarted.entry(for: id))
        try LedgerPriceRecovery.prepareForRead(in: reopened, store: restarted)
        XCTAssertEqual(restarted.entry(for: id)?.read, 0.25)
        XCTAssertEqual(try Data(contentsOf: blocked), Data("original blocker".utf8))
        XCTAssertNotNil(try pending(reopened)[id])
        try FileManager.default.removeItem(at: blocked)
        try LedgerPriceRecovery.publish(in: reopened, store: restarted)
        let disk = CachePriceSnapshotStore(fileURL: pricesFile)
        XCTAssertEqual(disk.entry(for: id)?.read, 0.25)
        XCTAssertTrue(try pending(reopened).isEmpty)
        try LedgerPriceRecovery.publish(in: reopened, store: disk)
        XCTAssertEqual(disk.entry(for: id)?.read, 0.25)
    }

    func testExportReplaysDatabasePriceReceiptBeforeCapturingRequest() throws {
        let db = try database()
        let (_, row) = makeRow(in: db.mainContext)
        try LedgerPriceRecovery.stage([row.id: .init(longContextInput: 9)], in: db.mainContext)
        try db.mainContext.save()
        let exported = try BackupService.makeArchive(context: db.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        XCTAssertEqual(exported.requests?.first?.longContextInputPricePerMillion, 9)
        XCTAssertTrue(try pending(db).isEmpty)
    }

    func testSameRequestOnlyFillsCompatibleMissingPricesAndNeverDuplicates() throws {
        let db = try database()
        let (_, row) = makeRow(in: db.mainContext)
        row.promptTokens = 1_000_000
        try db.mainContext.save()
        var peer = row.snapshot
        peer.currency = "USD"
        peer.inputPricePerMillion = 2
        peer.outputPricePerMillion = 5
        peer.cacheReadPricePerMillion = 0.75
        peer.promptTokens = 7
        let bindings = PresetKnowledgeStore(fileURL: nil)
        let policy = SyncTombstonePolicy.enforce(SyncTombstoneStore(fileURL: nil))
        let first = try BackupService.apply(archive(peer), to: db.mainContext, knowledgeStore: bindings, tombstonePolicy: policy)
        XCTAssertEqual(first.requests, 1)
        XCTAssertEqual(row.cacheReadPricePerMillion, 0.75)
        XCTAssertEqual(row.outputPricePerMillion, 5)
        XCTAssertEqual(row.promptTokens, 1_000_000)
        let repeatMerge = try BackupService.apply(archive(peer), to: db.mainContext, knowledgeStore: bindings, tombstonePolicy: policy)
        XCTAssertEqual(repeatMerge.requests, 0)
        XCTAssertEqual(try db.mainContext.fetchCount(FetchDescriptor<RequestRecord>()), 1)
        peer.providerID = UUID()
        peer.cacheWritePricePerMillion = 8
        XCTAssertEqual(try BackupService.apply(archive(peer), to: db.mainContext, knowledgeStore: bindings).requests, 0)
        XCTAssertNil(row.cacheWritePricePerMillion)
        peer.providerID = row.providerID
        peer.currency = "CNY"
        XCTAssertEqual(try BackupService.apply(archive(peer), to: db.mainContext, knowledgeStore: bindings).requests, 0)
        XCTAssertNil(row.cacheWritePricePerMillion)
    }

    func testAudioReceiptRetainsOriginalUnitsAndOldReadersCanDecodePendingRow() throws {
        let db = try database()
        let (_, row) = makeRow(in: db.mainContext, kind: .practiceVoice)
        let source = PracticeMeter(seconds: 60, rates: .init(input: 3))
        let meter = try PracticeMeterRecord(requestID: row.id, meter: source)
        db.mainContext.insert(meter)
        try db.mainContext.save()
        var peer = row.snapshot
        peer.currency = "USD"
        peer.practiceMeter = PracticeMeter(seconds: 600, rates: .init(input: 9, perMinute: 2))
        peer.cacheReadPricePerMillion = 0.5
        XCTAssertEqual(try BackupService.apply(archive(peer), to: db.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil)).requests, 1)
        let isolated = ModelContext(db)
        let updated = try XCTUnwrap(try PracticeMeterRecord.find(row.id, in: isolated))
        var stored = try JSONDecoder().decode(PracticeMeter.self, from: updated.data)
        XCTAssertEqual(stored.seconds, 60)
        XCTAssertEqual(stored.rates?.input, 3)
        XCTAssertEqual(stored.rates?.perMinute, 2)
        try LedgerPriceRecovery.stage([row.id: .init(write: 0.8)], in: isolated)
        XCTAssertEqual(try JSONDecoder().decode(PracticeMeter.self, from: updated.data), stored)
        stored.seconds = 65
        try updated.setMeter(stored)
        try isolated.save()
        try LedgerPriceRecovery.publish(in: db)
        let final = try XCTUnwrap(try PracticeMeterRecord.find(row.id, in: ModelContext(db)))
        XCTAssertEqual(try JSONDecoder().decode(PracticeMeter.self, from: final.data), stored)
        XCTAssertTrue(try pending(db).isEmpty)
    }

    func testPriceMergeKeepsStagedRatesAndDoesNotInventUsageOrUSDCost() throws {
        let db = try database()
        let (_, row) = makeRow(in: db.mainContext, kind: .practiceVoice)
        row.promptTokens = 7
        row.currency = "CNY"
        try db.mainContext.save()
        var peer = row.snapshot
        peer.reportedCostUSD = 99
        peer.cacheWritePricePerMillion = 8
        peer.practiceMeter = PracticeMeter(input: 400, seconds: 500, rates: .init(input: 2))
        var pending = [row.id: CachePriceSnapshotStore.Pair(read: 5)]
        XCTAssertTrue(try RequestLedger.mergeMissingPrices(from: peer, into: row, in: db.mainContext, supplemental: &pending))
        XCTAssertEqual(pending[row.id]?.read, 5)
        XCTAssertEqual(pending[row.id]?.write, 8)
        XCTAssertNil(pending[row.id]?.reportedCostUSD)
        XCTAssertNil(row.practiceMeter?.seconds)
        XCTAssertNil(row.practiceMeter?.input)
        XCTAssertEqual(row.practiceMeter?.rates?.input, 2)
        XCTAssertEqual(row.promptTokens, 7)
    }

    func testSameAudioRequestCanRestoreMissingMeterOnce() throws {
        let db = try database()
        let (_, row) = makeRow(in: db.mainContext, kind: .practiceTranscription)
        try db.mainContext.save()
        var peer = row.snapshot
        peer.currency = "USD"
        peer.practiceMeter = PracticeMeter(seconds: 13, rates: .init(perMinute: 2))
        let bindings = PresetKnowledgeStore(fileURL: nil)
        XCTAssertEqual(try BackupService.apply(archive(peer), to: db.mainContext, knowledgeStore: bindings).requests, 1)
        XCTAssertEqual(row.practiceMeter, peer.practiceMeter)
        XCTAssertEqual(try BackupService.apply(archive(peer), to: db.mainContext, knowledgeStore: bindings).requests, 0)
    }

    func testJournalKeyCanCoexistWithImportedVoiceMeter() throws {
        let db = try database()
        let key = PracticeMeterRecord.priceJournalID
        let (provider, source) = makeRow(in: db.mainContext, kind: .practiceVoice)
        try db.mainContext.save()
        var peer = source.snapshot
        peer.id = key
        peer.providerID = provider.id
        peer.practiceMeter = PracticeMeter(seconds: 13, rates: .init(perMinute: 2))
        let secondary = UUID()
        try LedgerPriceRecovery.stage([secondary: .init(read: 2)], in: db.mainContext)
        XCTAssertNil(try PracticeMeterRecord.find(key, in: db.mainContext))
        try PracticeMeterRecord.restoreMeter(try XCTUnwrap(peer.practiceMeter), for: key, in: db.mainContext)
        let shared = try XCTUnwrap(try PracticeMeterRecord.find(key, in: db.mainContext))
        XCTAssertEqual(try JSONDecoder().decode(PracticeMeter.self, from: shared.data), peer.practiceMeter)
        try db.mainContext.save()
        let disk = CachePriceSnapshotStore(fileURL: nil)
        try LedgerPriceRecovery.publish(in: db, store: disk)
        XCTAssertTrue(try pending(db).isEmpty)
        XCTAssertEqual(disk.entry(for: secondary)?.read, 2)
        let real = try XCTUnwrap(try PracticeMeterRecord.find(key, in: ModelContext(db)))
        XCTAssertEqual(try JSONDecoder().decode(PracticeMeter.self, from: real.data), peer.practiceMeter)
    }
}
