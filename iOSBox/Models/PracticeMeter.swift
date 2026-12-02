import Foundation
import FugueCore
import SwiftData

extension PracticeMeter {
    func cost(for record: RequestRecord) -> Double? {
        cost(
            currency: record.currency,
            inputPricePerMillion: record.inputPricePerMillion,
            outputPricePerMillion: record.outputPricePerMillion,
            cacheReadPricePerMillion: record.cacheReadPricePerMillion
        )
    }
}

/// Written in the same SwiftData transaction as its ledger row.
@Model final class PracticeMeterRecord {
    @Attribute(.unique) var requestID: UUID
    var data: Data

    init(requestID: UUID, meter: PracticeMeter) throws {
        self.requestID = requestID
        data = try JSONEncoder().encode(meter)
    }

    static func find(_ id: UUID, in context: ModelContext) throws -> PracticeMeterRecord? {
        guard let row = try lookup(id, in: context) else { return nil }
        if let journal = try row.priceJournal(), !journal.sharesAudioMeter { return nil }
        return row
    }

    static func lookup(_ id: UUID, in context: ModelContext) throws -> PracticeMeterRecord? {
        var query = FetchDescriptor<PracticeMeterRecord>(predicate: #Predicate { $0.requestID == id })
        query.fetchLimit = 1
        return try context.fetch(query).first
    }
}
