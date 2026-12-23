import Foundation
import FugueCore
import SwiftData

// Keep the price journal in the existing database so its commit is atomic with request
// edits. Looking up this one unique key is independent of the size of the voice ledger.
extension PracticeMeterRecord {
    static let priceJournalID = UUID(uuid: (0x8D, 0xAE, 0xB9, 0x55, 0x68, 0x2B, 0x00, 0x00,
                                          0x80, 0x00, 0x23, 0xB1, 0xB7, 0x82, 0x4A, 0x15))
    struct PriceJournal: Codable {
        var entries: [UUID: CachePriceSnapshotStore.Pair]
        var sharesAudioMeter: Bool
    }
    private struct JournalFields: Decodable {
        var fuguePendingPrices: PriceJournal?
    }
    private static let journalKey = "fuguePendingPrices"

    func priceJournal() throws -> PriceJournal? {
        guard requestID == Self.priceJournalID else { return nil }
        return try JSONDecoder().decode(JournalFields.self, from: data).fuguePendingPrices
    }

    func setJournal(_ journal: PriceJournal?, in meterBytes: Data) throws {
        guard var fields = try JSONSerialization.jsonObject(with: meterBytes) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let journal {
            fields[Self.journalKey] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(journal))
        } else { fields.removeValue(forKey: Self.journalKey) }
        data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    }

    func setMeter(_ meter: PracticeMeter) throws {
        let encoded = try JSONEncoder().encode(meter)
        if var journal = try priceJournal() {
            journal.sharesAudioMeter = true
            try setJournal(journal, in: encoded)
        } else { data = encoded }
    }

    // Local requests use version-four UUIDs. A backup may contain any UUID, including
    // the journal key. In that case both payloads can share the same flat JSON object.
    static func restoreMeter(_ meter: PracticeMeter, for id: UUID, in context: ModelContext) throws {
        if id == priceJournalID, let existing = try lookup(id, in: context) {
            try existing.setMeter(meter)
        } else {
            context.insert(try PracticeMeterRecord(requestID: id, meter: meter))
        }
    }
}

@MainActor
enum LedgerPriceRecovery {
    static func stage(_ entries: [UUID: CachePriceSnapshotStore.Pair], in context: ModelContext) throws {
        let staged = entries.filter { $0.value.hasAnyValue }
        guard !staged.isEmpty else { return }
        let key = PracticeMeterRecord.priceJournalID
        let existing = try PracticeMeterRecord.lookup(key, in: context)
        let row = try existing ?? PracticeMeterRecord(requestID: key, meter: PracticeMeter(rates: nil))
        var journal = try row.priceJournal() ?? .init(entries: [:], sharesAudioMeter: existing != nil)
        journal.entries.merge(staged) { saved, new in new.fillingMissing(from: saved) }
        try row.setJournal(journal, in: row.data)
        if existing == nil { context.insert(row) }
    }

    private struct DeferredFileWrite: Error {}

    static func prepareForRead(in container: ModelContainer, store: CachePriceSnapshotStore = .shared) throws {
        do { try publish(in: container, store: store) }
        catch is DeferredFileWrite { /* Prices remain readable in memory and durable in SwiftData. */ }
    }

    /// A crash before the file is committed or the journal is acknowledged replays the
    /// same per-request values next time. A clean launch performs one indexed lookup.
    static func publish(in container: ModelContainer, store: CachePriceSnapshotStore = .shared,
                        notify: Bool = true) throws {
        let reader = ModelContext(container)
        reader.autosaveEnabled = false
        guard PersistenceController.canCommitUserData(in: reader),
              container.schema.entitiesByName["PracticeMeterRecord"] != nil,
              let row = try PracticeMeterRecord.lookup(PracticeMeterRecord.priceJournalID, in: reader),
              let journal = try row.priceJournal() else { return }
        defer {
            if notify { NotificationCenter.default.post(name: .fugueLedgerPricesCommitted, object: container) }
        }
        do { try store.persistBatch(journal.entries) }
        catch { throw DeferredFileWrite() }
        if journal.sharesAudioMeter {
            try row.setJournal(nil, in: row.data)
        } else {
            reader.delete(row)
        }
        try reader.save()
    }
}

extension RequestLedger {
    /// Merge prices only across copies of the same immutable request attempt. Unit counts,
    /// status and valid local price snapshots remain owned by the original recording.
    @MainActor
    static func mergeMissingPrices(from peer: RequestRecord.Snapshot, into row: RequestRecord,
                                   in context: ModelContext, supplemental: inout [UUID: CachePriceSnapshotStore.Pair]) throws -> Bool {
        guard row.id == peer.id, row.operationID == peer.operationID, row.attempt == peer.attempt,
              row.providerID == peer.providerID, row.modelID == peer.modelID, row.kindRaw == peer.kindRaw,
              row.protocolRaw == peer.protocolRaw, row.conversationID == peer.conversationID, row.messageID == peer.messageID,
              floor(row.startedAt.timeIntervalSince1970) == floor(peer.startedAt.timeIntervalSince1970),
              let currency = peer.currency ?? (peer.cachePricePair?.reportedCostUSD == nil ? nil : "USD"),
              RequestRecord.currencies.contains(currency), row.currency == nil || row.currency == currency else { return false }

        let input = RequestRecord.validPrice(peer.inputPricePerMillion)
        let output = RequestRecord.validPrice(peer.outputPricePerMillion)
        if let local = row.inputPricePerMillion, let input, local != input { return false }
        if let local = row.outputPricePerMillion, let output, local != output { return false }

        var changed = false
        if row.inputPricePerMillion == nil, let input { row.inputPricePerMillion = input; changed = true }
        if row.outputPricePerMillion == nil, let output { row.outputPricePerMillion = output; changed = true }
        if var incoming = peer.cachePricePair {
            if currency != "USD" { incoming.reportedCostUSD = nil }
            let current = supplemental[row.id] ?? CachePriceSnapshotStore.shared.entry(for: row.id) ?? .init()
            let merged = current.fillingMissing(from: incoming)
            if merged != current { supplemental[row.id] = merged; changed = true }
        }
        if row.kind.usesAudioPricing, let incoming = peer.practiceMeter, let rates = incoming.rates {
            let existing = try PracticeMeterRecord.find(row.id, in: context)
            var meter = try existing.map { try JSONDecoder().decode(PracticeMeter.self, from: $0.data) } ?? PracticeMeter(rates: nil)
            // A missing transcription meter can recover its duration once. Peer token
            // counts never replace recorded usage or supply units for another kind.
            if existing == nil, row.kind == .practiceTranscription, row.promptTokens == nil,
               row.completionTokens == nil, row.cachedTokens == nil, row.cacheWriteTokens == nil {
                meter.seconds = PracticeMeter.validSeconds(incoming.seconds)
            }
            let current = existing != nil ? (meter.rates ?? .init()) : .init()
            let merged = PracticeAudioRates(input: current.input ?? RequestRecord.validPrice(rates.input),
                                            output: current.output ?? RequestRecord.validPrice(rates.output),
                                            cachedInput: current.cachedInput ?? RequestRecord.validPrice(rates.cachedInput),
                                            perMinute: current.perMinute ?? RequestRecord.validPrice(rates.perMinute))
            if merged != current {
                meter.rates = merged
                if let existing { try existing.setMeter(meter) }
                else { try PracticeMeterRecord.restoreMeter(meter, for: row.id, in: context) }
                changed = true
            }
        }
        if row.currency == nil, changed || input != nil || output != nil || (currency == "USD" && peer.cachePricePair?.reportedCostUSD != nil) {
            row.currency = currency
            changed = true
        }
        return changed
    }
}
