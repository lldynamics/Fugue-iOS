import CoreFoundation
import Foundation
import Synchronization

public enum RequestStatus: String, Codable, CaseIterable, Sendable {
    case running, succeeded, failed, cancelled, interrupted, incomplete, blocked

    public var title: String {
        switch self {
        case .running: return String(localized: "进行中")
        case .succeeded: return String(localized: "已完成")
        case .failed: return String(localized: "失败")
        case .cancelled: return String(localized: "已取消")
        case .interrupted: return String(localized: "已中断")
        case .incomplete: return String(localized: "输出不完整")
        case .blocked: return String(localized: "未发出")
        }
    }
}

public enum RequestKind: String, Codable, Sendable {
    case answer, regeneration, synthesis, sharedReading, modelTask, shortcut, webSearch, mcpTool, continuation, agentTool, titleGeneration, studyGeneration
    case rollingSummary, friendMemoryExtraction, personalMemoryExtraction
    case practiceVoice, practiceTranscription, practiceReview
    case audioTranscription, speechSynthesis, connectivityProbe

    public var usesAudioPricing: Bool {
        self == .practiceVoice || self == .practiceTranscription || self == .audioTranscription || self == .speechSynthesis
    }

    public var isNonModelRequest: Bool {
        self == .webSearch || self == .mcpTool
    }

    public var title: String {
        switch self {
        case .answer: return String(localized: "对话")
        case .regeneration: return String(localized: "重答")
        case .rollingSummary: return String(localized: "滚动摘要")
        case .personalMemoryExtraction: return String(localized: "个人记忆提炼")
        case .friendMemoryExtraction: return String(localized: "好友记忆提取")
        case .synthesis: return String(localized: "裁判汇总")
        case .sharedReading: return String(localized: "分享精读")
        case .modelTask: return String(localized: "模型任务")
        case .shortcut: return String(localized: "快捷指令")
        case .webSearch: return String(localized: "联网搜索")
        case .mcpTool: return String(localized: "MCP 工具")
        case .continuation: return String(localized: "续写")
        case .agentTool: return String(localized: "工具调用")
        case .titleGeneration: return String(localized: "智能标题")
        case .studyGeneration: return String(localized: "学习辅导")
        case .practiceVoice: return String(localized: "陪练语音")
        case .practiceTranscription: return String(localized: "陪练转写")
        case .practiceReview: return String(localized: "课后复盘")
        case .audioTranscription: return String(localized: "语音转写")
        case .speechSynthesis: return String(localized: "语音朗读")
        case .connectivityProbe: return String(localized: "连通测速")
        }
    }
}

/// Provider-reported units for one response or one independently billed transcription/TTS call.
public struct PracticeMeter: Codable, Equatable, Sendable {
    public var input: Int?
    public var output: Int?
    public var audioInput: Int?
    public var audioOutput: Int?
    public var cached: Int?
    public var cachedAudio: Int?
    public var seconds: Double?
    public var characters: Int? = nil
    public var rates: PracticeAudioRates?

    public init(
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
        self.seconds = Self.validSeconds(seconds)
        self.characters = characters.flatMap(LLMUsage.valid)
        self.rates = rates
    }

    public static func validSeconds(_ seconds: Double?) -> Double? {
        guard let seconds, seconds.isFinite, (0...86_400).contains(seconds) else { return nil }
        return seconds
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(input: fields.decodeIfPresent(Int.self, forKey: .input),
                      output: fields.decodeIfPresent(Int.self, forKey: .output),
                      audioInput: fields.decodeIfPresent(Int.self, forKey: .audioInput),
                      audioOutput: fields.decodeIfPresent(Int.self, forKey: .audioOutput),
                      cached: fields.decodeIfPresent(Int.self, forKey: .cached),
                      cachedAudio: fields.decodeIfPresent(Int.self, forKey: .cachedAudio),
                      seconds: fields.decodeIfPresent(Double.self, forKey: .seconds),
                      characters: fields.decodeIfPresent(Int.self, forKey: .characters),
                      rates: fields.decodeIfPresent(PracticeAudioRates.self, forKey: .rates))
    }

    public init(usage: [String: Any]?, kind: RequestKind, rates: PracticeAudioRates?) {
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

    public func cost(
        currency: String?,
        inputPricePerMillion: Double?,
        outputPricePerMillion: Double?,
        cacheReadPricePerMillion: Double?
    ) -> Double? {
        guard let currency, PricingValidation.currencies.contains(currency) else { return nil }
        if let chars = LLMUsage.valid(characters) {
            guard let rate = PricingValidation.validPrice(inputPricePerMillion) else { return nil }
            return Double(chars) * rate / 1_000_000
        }
        if let seconds, seconds.isFinite, (0...86_400).contains(seconds),
           let rate = PricingValidation.validPrice(rates?.perMinute) {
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
            (input - audioIn - cached + audioRead, inputPricePerMillion),
            (cached - audioRead, cacheReadPricePerMillion ?? inputPricePerMillion),
            (audioOut, rates?.output),
            (output - audioOut, outputPricePerMillion)
        ]
        var amount = 0.0
        for (units, price) in buckets where units > 0 {
            guard let rate = PricingValidation.validPrice(price) else { return nil }
            amount += Double(units) * rate
        }
        return amount / 1_000_000
    }
}

/// Persists optional cache read/write price snapshots per RequestRecord ID.
public final class CachePriceSnapshotStore: Sendable {
    public struct Pair: Codable, Equatable, Sendable {
        public var read: Double?
        public var write: Double?
        public var reportedCostUSD: Double? = nil
        public var priceSource: ModelPriceSource? = nil
        public var longContextInput: Double? = nil
        public var longContextOutput: Double? = nil
        public var longContextCachedInput: Double? = nil

        public init(
            read: Double? = nil,
            write: Double? = nil,
            reportedCostUSD: Double? = nil,
            priceSource: ModelPriceSource? = nil,
            longContextInput: Double? = nil,
            longContextOutput: Double? = nil,
            longContextCachedInput: Double? = nil
        ) {
            self.read = read
            self.write = write
            self.reportedCostUSD = reportedCostUSD
            self.priceSource = priceSource
            self.longContextInput = longContextInput
            self.longContextOutput = longContextOutput
            self.longContextCachedInput = longContextCachedInput
        }

        public func fillingMissing(from other: Pair) -> Pair {
            Pair(read: read ?? other.read, write: write ?? other.write,
                 reportedCostUSD: reportedCostUSD ?? other.reportedCostUSD, priceSource: priceSource ?? other.priceSource,
                 longContextInput: longContextInput ?? other.longContextInput, longContextOutput: longContextOutput ?? other.longContextOutput,
                 longContextCachedInput: longContextCachedInput ?? other.longContextCachedInput)
        }

        public var hasAnyValue: Bool {
            read != nil || write != nil || reportedCostUSD != nil || priceSource != nil
                || longContextInput != nil || longContextOutput != nil || longContextCachedInput != nil
        }
    }

    public static let maximumEntries = 10_000

    private struct State: Sendable {
        var cache: [String: Pair]
        var touchOrder: [String: UInt64] = [:]
        var nextOrder: UInt64 = 1
        var writeScheduled = false
        var needsInitialRead = false
    }

    public static let shared = CachePriceSnapshotStore()

    private let state: Mutex<State>
    private let fileURL: URL?
    private let entryLimit: Int
    private let writeQueue = DispatchQueue(label: "com.iosbox.cache-price-snapshots", qos: .utility)

    private convenience init() {
        self.init(fileURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("cache-price-snapshots.json"))
    }

    public convenience init(fileURL: URL?) {
        self.init(fileURL: fileURL, maximumEntries: Self.maximumEntries)
    }

    init(fileURL: URL?, maximumEntries: Int) {
        self.fileURL = fileURL
        self.entryLimit = max(1, maximumEntries)
        var loaded = State(cache: [:])
        if let fileURL {
            do {
                loaded.cache = try Self.read(fileURL)
                Self.trimIfNeeded(&loaded, limit: self.entryLimit)
            }
            catch is DecodingError { loaded.needsInitialRead = false }
            catch { loaded.needsInitialRead = true }
        }
        state = Mutex(loaded)
    }

    private static func trimIfNeeded(_ state: inout State, limit: Int) {
        guard state.cache.count > limit else { return }
        let overflow = state.cache.count - limit
        let victims = state.cache.keys.sorted { lhs, rhs in
            let lo = state.touchOrder[lhs] ?? 0
            let ro = state.touchOrder[rhs] ?? 0
            if lo != ro { return lo < ro }
            return lhs < rhs
        }.prefix(overflow)
        for key in victims {
            state.cache.removeValue(forKey: key)
            state.touchOrder.removeValue(forKey: key)
        }
    }

    private static func record(_ entries: [UUID: Pair], into state: inout State, limit: Int) -> Bool {
        var mutated = false
        for (id, pair) in entries where pair.hasAnyValue {
            let key = id.uuidString
            let existing = state.cache[key] ?? Pair()
            let merged = pair.fillingMissing(from: existing)
            state.touchOrder[key] = state.nextOrder
            state.nextOrder &+= 1
            if merged != existing {
                state.cache[key] = merged
                mutated = true
            }
        }
        if mutated {
            trimIfNeeded(&state, limit: limit)
        }
        return mutated
    }

    private static func read(_ url: URL) throws -> [String: Pair] {
        do { return try JSONDecoder().decode([String: Pair].self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
    }

    public func entry(for id: UUID) -> Pair? {
        state.withLock { $0.cache[id.uuidString] }
    }

    public func set(
        read: Double?,
        write: Double?,
        reportedCostUSD: Double? = nil,
        priceSource: ModelPriceSource? = nil,
        longContextInput: Double? = nil,
        longContextOutput: Double? = nil,
        longContextCachedInput: Double? = nil,
        for id: UUID
    ) {
        let incoming = Pair(
            read: read,
            write: write,
            reportedCostUSD: reportedCostUSD,
            priceSource: priceSource,
            longContextInput: longContextInput,
            longContextOutput: longContextOutput,
            longContextCachedInput: longContextCachedInput
        )
        setBatch([id: incoming])
    }

    public func setReportedCost(_ costUSD: Double, for id: UUID) {
        set(read: nil, write: nil, reportedCostUSD: costUSD, for: id)
    }

    public func setBatch(_ entries: [UUID: Pair]) {
        guard !entries.isEmpty else { return }
        let limit = entryLimit
        let shouldSchedule = state.withLock { s -> Bool in
            let mutated = Self.record(entries, into: &s, limit: limit)
            guard mutated, fileURL != nil, !s.writeScheduled else { return false }
            s.writeScheduled = true
            return true
        }
        if shouldSchedule { schedulePersist() }
    }

    /// Acknowledge database price receipts only after this atomic file write succeeds.
    public func persistBatch(_ entries: [UUID: Pair]) throws {
        guard !entries.isEmpty else { return }
        let limit = entryLimit
        try writeQueue.sync {
            state.withLock { s in
                _ = Self.record(entries, into: &s, limit: limit)
            }
            try persist()
        }
    }

    private func persist() throws {
        guard let fileURL else { return }
        let limit = entryLimit
        if state.withLock({ $0.needsInitialRead }) {
            do {
                let disk = try Self.read(fileURL)
                state.withLock { s in
                    s.cache = s.cache.merging(disk) { edited, saved in edited.fillingMissing(from: saved) }
                    Self.trimIfNeeded(&s, limit: limit)
                    s.needsInitialRead = false
                }
            } catch is DecodingError {
                state.withLock { $0.needsInitialRead = false }
            }
        }
        let snapshot = state.withLock { $0.cache }
        let data = try JSONEncoder().encode(snapshot)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func schedulePersist() {
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.state.withLock { $0.writeScheduled = false }
            try? self.persist()
        }
    }
}

/// Pure Sendable archive & extension-safe representation of a RequestRecord, independent of SwiftData.
public struct RequestRecordSnapshot: Codable, Equatable, Sendable {
    public var id: UUID
    public var operationID: UUID
    public var attempt: Int
    public var conversationID: UUID
    public var messageID: UUID
    public var providerID: UUID
    public var providerName: String
    public var modelID: String
    public var modelDisplayName: String
    public var protocolRaw: String
    public var kindRaw: String
    public var statusRaw: String
    public var startedAt: Date
    public var endedAt: Date?
    public var firstReasoningMs: Int?
    public var firstContentMs: Int?
    public var lastOutputMs: Int?
    public var durationMs: Int?
    public var outputChunkCount: Int
    public var isStreamed: Bool
    public var promptTokens: Int?
    public var completionTokens: Int?
    public var cachedTokens: Int?
    public var cacheWriteTokens: Int?
    public var httpStatus: Int?
    public var inputPricePerMillion: Double?
    public var outputPricePerMillion: Double?
    public var cacheReadPricePerMillion: Double? = nil
    public var cacheWritePricePerMillion: Double? = nil
    public var reportedCostUSD: Double? = nil
    public var priceSource: ModelPriceSource? = nil
    public var longContextInputPricePerMillion: Double? = nil
    public var longContextOutputPricePerMillion: Double? = nil
    public var longContextCachedInputPricePerMillion: Double? = nil
    public var currency: String?
    public var practiceMeter: PracticeMeter?

    public init(
        id: UUID,
        operationID: UUID,
        attempt: Int,
        conversationID: UUID,
        messageID: UUID,
        providerID: UUID,
        providerName: String,
        modelID: String,
        modelDisplayName: String,
        protocolRaw: String,
        kindRaw: String,
        statusRaw: String,
        startedAt: Date,
        endedAt: Date? = nil,
        firstReasoningMs: Int? = nil,
        firstContentMs: Int? = nil,
        lastOutputMs: Int? = nil,
        durationMs: Int? = nil,
        outputChunkCount: Int = 0,
        isStreamed: Bool = true,
        promptTokens: Int? = nil,
        completionTokens: Int? = nil,
        cachedTokens: Int? = nil,
        cacheWriteTokens: Int? = nil,
        httpStatus: Int? = nil,
        inputPricePerMillion: Double? = nil,
        outputPricePerMillion: Double? = nil,
        cacheReadPricePerMillion: Double? = nil,
        cacheWritePricePerMillion: Double? = nil,
        reportedCostUSD: Double? = nil,
        priceSource: ModelPriceSource? = nil,
        longContextInputPricePerMillion: Double? = nil,
        longContextOutputPricePerMillion: Double? = nil,
        longContextCachedInputPricePerMillion: Double? = nil,
        currency: String? = nil,
        practiceMeter: PracticeMeter? = nil
    ) {
        self.id = id
        self.operationID = operationID
        self.attempt = attempt
        self.conversationID = conversationID
        self.messageID = messageID
        self.providerID = providerID
        self.providerName = providerName
        self.modelID = modelID
        self.modelDisplayName = modelDisplayName
        self.protocolRaw = protocolRaw
        self.kindRaw = kindRaw
        self.statusRaw = statusRaw
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.firstReasoningMs = firstReasoningMs
        self.firstContentMs = firstContentMs
        self.lastOutputMs = lastOutputMs
        self.durationMs = durationMs
        self.outputChunkCount = outputChunkCount
        self.isStreamed = isStreamed
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.httpStatus = httpStatus
        self.inputPricePerMillion = inputPricePerMillion
        self.outputPricePerMillion = outputPricePerMillion
        self.cacheReadPricePerMillion = cacheReadPricePerMillion
        self.cacheWritePricePerMillion = cacheWritePricePerMillion
        self.reportedCostUSD = reportedCostUSD
        self.priceSource = priceSource
        self.longContextInputPricePerMillion = longContextInputPricePerMillion
        self.longContextOutputPricePerMillion = longContextOutputPricePerMillion
        self.longContextCachedInputPricePerMillion = longContextCachedInputPricePerMillion
        self.currency = currency
        self.practiceMeter = practiceMeter
    }

    public init(
        target: ResolvedModelTarget,
        spec: ModelSpec?,
        conversationID: UUID,
        messageID: UUID,
        kind: RequestKind,
        operationID: UUID = UUID(),
        attempt: Int = 1,
        now: Date = Date()
    ) {
        self.id = UUID()
        self.operationID = operationID
        self.attempt = attempt
        self.conversationID = conversationID
        self.messageID = messageID
        self.providerID = target.providerID
        self.providerName = target.providerName
        self.modelID = target.modelID
        self.modelDisplayName = target.modelDisplayName
        self.protocolRaw = target.protocolType.rawValue
        self.kindRaw = kind.rawValue
        self.statusRaw = RequestStatus.running.rawValue
        self.startedAt = now
        self.outputChunkCount = 0
        self.isStreamed = true
        self.inputPricePerMillion = PricingValidation.validPrice(spec?.inputPricePerMillion)
        self.outputPricePerMillion = PricingValidation.validPrice(spec?.outputPricePerMillion)
        self.cacheReadPricePerMillion = PricingValidation.validPrice(spec?.cacheReadPricePerMillion)
        self.cacheWritePricePerMillion = PricingValidation.validPrice(spec?.cacheWritePricePerMillion)
        self.priceSource = spec?.priceSource
        self.longContextInputPricePerMillion = PricingValidation.validPrice(spec?.longContextInputPricePerMillion)
        self.longContextOutputPricePerMillion = PricingValidation.validPrice(spec?.longContextOutputPricePerMillion)
        self.longContextCachedInputPricePerMillion = PricingValidation.validPrice(spec?.longContextCachedInputPricePerMillion)
        self.currency = spec?.priceCurrency
    }

    public var status: RequestStatus {
        get { RequestStatus(rawValue: statusRaw) ?? .interrupted }
        set { statusRaw = newValue.rawValue }
    }

    public var kind: RequestKind { RequestKind(rawValue: kindRaw) ?? .answer }

    public var cachePricePair: CachePriceSnapshotStore.Pair? {
        let pair = CachePriceSnapshotStore.Pair(
            read: PricingValidation.validPrice(cacheReadPricePerMillion),
            write: PricingValidation.validPrice(cacheWritePricePerMillion),
            reportedCostUSD: PricingValidation.validPrice(reportedCostUSD),
            priceSource: priceSource,
            longContextInput: PricingValidation.validPrice(longContextInputPricePerMillion),
            longContextOutput: PricingValidation.validPrice(longContextOutputPricePerMillion),
            longContextCachedInput: PricingValidation.validPrice(longContextCachedInputPricePerMillion)
        )
        return pair.hasAnyValue ? pair : nil
    }

    public mutating func observeOutput(reasoning: Bool, elapsedMs: Int) {
        if reasoning {
            if firstReasoningMs == nil { firstReasoningMs = elapsedMs }
        } else if firstContentMs == nil {
            firstContentMs = elapsedMs
        }
        lastOutputMs = elapsedMs
        outputChunkCount += 1
    }

    public mutating func finish(_ status: RequestStatus, elapsedMs: Int, now: Date = Date()) {
        self.status = status
        durationMs = elapsedMs
        endedAt = now
    }

    public mutating func observe(_ event: LLMStreamEvent, elapsedMs: Int) {
        switch event {
        case .nonStreamingResponse:
            isStreamed = false
        case .reasoningDelta(let text) where !text.isEmpty:
            observeOutput(reasoning: true, elapsedMs: elapsedMs)
        case .contentDelta(let text) where !text.isEmpty:
            observeOutput(reasoning: false, elapsedMs: elapsedMs)
        case .attachmentDelta:
            observeOutput(reasoning: false, elapsedMs: elapsedMs)
        case .usage(let prompt, let completion):
            if let prompt = LLMUsage.valid(prompt) { promptTokens = prompt }
            if let completion = LLMUsage.valid(completion) { completionTokens = completion }
        case .cacheUsage(let read, let write):
            if let read = LLMUsage.valid(read) { cachedTokens = read }
            if let write = LLMUsage.valid(write) { cacheWriteTokens = write }
        case .providerCost(let usd):
            if let validUSD = PricingValidation.validPrice(usd) {
                reportedCostUSD = validUSD
                if currency == nil {
                    currency = "USD"
                }
            }
        default:
            break
        }
    }
}
