import Foundation
import SwiftData

/// Provider-reported units for one response or one independently billed transcription/TTS call.
struct PracticeMeter: Codable, Equatable {
    var input: Int?
    var output: Int?
    var audioInput: Int?
    var audioOutput: Int?
    var cached: Int?
    var cachedAudio: Int?
    var seconds: Double?
    var characters: Int? = nil
    var rates: PracticeAudioRates?

    init(
        input: Int? = nil,
        output: Int? = nil,
        audioInput: Int? = nil,
        audioOutput: Int? = nil,
        cached: Int? = nil,
        cachedAudio: Int? = nil,
        seconds: Double? = nil,
        characters: Int? = nil,
        rates: PracticeAudioRates?
    ) {
        self.input = input.flatMap(LLMUsage.valid)
        self.output = output.flatMap(LLMUsage.valid)
        self.audioInput = audioInput.flatMap(LLMUsage.valid)
        self.audioOutput = audioOutput.flatMap(LLMUsage.valid)
        self.cached = cached.flatMap(LLMUsage.valid)
        self.cachedAudio = cachedAudio.flatMap(LLMUsage.valid)
        self.seconds = (seconds.map { $0.isFinite && (0...86_400).contains($0) } == true) ? seconds : nil
        self.characters = characters.flatMap(LLMUsage.valid)
        self.rates = rates
    }

    init(usage: [String: Any]?, kind: RequestKind, rates: PracticeAudioRates?) {
        self.rates = rates
        guard let usage else { return }
        let usageType = usage["type"] as? String
        if usageType == "duration" {
            if let n = usage["seconds"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
               n.doubleValue.isFinite, (0...86_400).contains(n.doubleValue) { seconds = n.doubleValue }
            return
        }
        func count(_ value: Any?) -> Int? {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  Double(n.intValue) == n.doubleValue else { return nil }
            return LLMUsage.valid(n.intValue)
        }
        func dict(_ value: Any?) -> [String: Any]? {
            if let d = value as? [String: Any] { return d }
            if let ints = value as? [String: Int] { return ints.mapValues { $0 as Any } }
            if let ns = value as? NSDictionary {
                var out: [String: Any] = [:]
                for (k, v) in ns {
                    if let ks = k as? String { out[ks] = v }
                }
                return out
            }
            return nil
        }
        let isASR = kind == .practiceTranscription || kind == .audioTranscription
        let incoming = dict(usage["input_token_details"]) ?? dict(usage["input_tokens_details"])
        let outgoing = dict(usage["output_token_details"]) ?? dict(usage["output_tokens_details"])
        input = count(usage["input_tokens"])
        output = count(usage["output_tokens"])
        audioInput = count(incoming?["audio_tokens"])
        audioOutput = isASR ? 0 : count(outgoing?["audio_tokens"])
        cached = isASR ? 0 : count(incoming?["cached_tokens"])
        cachedAudio = isASR ? 0 : count(dict(incoming?["cached_tokens_details"])?["audio_tokens"])
    }

    func cost(for record: RequestRecord) -> Double? {
        guard let currency = record.currency, RequestRecord.currencies.contains(currency) else { return nil }
        if let chars = LLMUsage.valid(characters) {
            guard let rate = RequestRecord.validPrice(record.inputPricePerMillion) else { return nil }
            return Double(chars) * rate / 1_000_000
        }
        if let seconds, seconds.isFinite, (0...86_400).contains(seconds),
           let rate = RequestRecord.validPrice(rates?.perMinute) {
            return seconds * rate / 60
        }
        let cached = LLMUsage.valid(cached) ?? 0
        guard let input = LLMUsage.valid(input), let output = LLMUsage.valid(output),
              let audioIn = LLMUsage.valid(audioInput) ?? (input == 0 ? 0 : nil),
              let audioOut = LLMUsage.valid(audioOutput) ?? (output == 0 ? 0 : nil),
              audioIn <= input, audioOut <= output,
              cached <= input else { return nil }
        let inferredCachedAudio = cached == 0 || audioIn == 0 ? 0 : (audioIn == input ? cached : nil)
        guard let audioRead = LLMUsage.valid(cachedAudio) ?? inferredCachedAudio, audioRead <= min(cached, audioIn),
              cached - audioRead <= input - audioIn else { return nil }
        let buckets: [(Int, Double?)] = [
            (audioIn - audioRead, rates?.input),
            (audioRead, rates?.cachedInput ?? rates?.input),
            (input - audioIn - cached + audioRead, record.inputPricePerMillion),
            (cached - audioRead, record.cacheReadPricePerMillion ?? record.inputPricePerMillion),
            (audioOut, rates?.output),
            (output - audioOut, record.outputPricePerMillion)
        ]
        var amount = 0.0
        for (units, price) in buckets where units > 0 {
            guard let rate = RequestRecord.validPrice(price) else { return nil }
            amount += Double(units) * rate
        }
        return amount / 1_000_000
    }
}

/// Written in the same SwiftData transaction as its ledger row. Older schema versions stay frozen.
@Model final class PracticeMeterRecord {
    @Attribute(.unique) var requestID: UUID
    var data: Data

    init(requestID: UUID, meter: PracticeMeter) throws {
        self.requestID = requestID
        data = try JSONEncoder().encode(meter)
    }

    static func find(_ id: UUID, in context: ModelContext) throws -> PracticeMeterRecord? {
        var query = FetchDescriptor<PracticeMeterRecord>(predicate: #Predicate { $0.requestID == id })
        query.fetchLimit = 1
        return try context.fetch(query).first
    }
}
