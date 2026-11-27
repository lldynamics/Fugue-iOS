import Foundation
import FugueCore
import FuguePersistence
import SwiftData

/// One entry per attempt. No prompt, answer, credentials or cascading conversation relationship.
/// Deleting a conversation or regenerating its answer must not erase historical spending.
@Model
final class RequestRecord {
    typealias Snapshot = RequestRecordSnapshot

    @Attribute(.unique) var id: UUID
    var operationID: UUID
    var attempt: Int
    var conversationID: UUID
    var messageID: UUID
    var providerID: UUID
    var providerName: String
    var modelID: String
    var modelDisplayName: String
    var protocolRaw: String
    var kindRaw: String
    var statusRaw: String
    var startedAt: Date
    var endedAt: Date?
    var firstReasoningMs: Int?
    var firstContentMs: Int?
    var lastOutputMs: Int?
    var durationMs: Int?
    var outputChunkCount: Int
    var isStreamed: Bool
    var promptTokens: Int?
    var completionTokens: Int?
    var cachedTokens: Int?
    var cacheWriteTokens: Int?
    var httpStatus: Int?
    var inputPricePerMillion: Double?
    var outputPricePerMillion: Double?
    var currency: String?

    init(target: ResolvedModelTarget, spec: ModelSpec?, conversationID: UUID, messageID: UUID,
         kind: RequestKind, operationID: UUID = UUID(), attempt: Int = 1, now: Date = Date()) {
        id = UUID()
        self.operationID = operationID
        self.attempt = attempt
        self.conversationID = conversationID
        self.messageID = messageID
        providerID = target.providerID
        providerName = target.providerName
        modelID = target.modelID
        modelDisplayName = target.modelDisplayName
        protocolRaw = target.protocolType.rawValue
        kindRaw = kind.rawValue
        statusRaw = RequestStatus.running.rawValue
        startedAt = now
        outputChunkCount = 0
        isStreamed = true
        inputPricePerMillion = Self.validPrice(spec?.inputPricePerMillion)
        outputPricePerMillion = Self.validPrice(spec?.outputPricePerMillion)
        currency = spec?.priceCurrency
        let readPrice = Self.validPrice(spec?.cacheReadPricePerMillion)
        let writePrice = Self.validPrice(spec?.cacheWritePricePerMillion)
        let lcIn = Self.validPrice(spec?.longContextInputPricePerMillion)
        let lcOut = Self.validPrice(spec?.longContextOutputPricePerMillion)
        let lcCached = Self.validPrice(spec?.longContextCachedInputPricePerMillion)
        let priceSource = spec?.priceSource
        if readPrice != nil || writePrice != nil || priceSource != nil || lcIn != nil || lcOut != nil || lcCached != nil {
            CachePriceSnapshotStore.shared.set(
                read: readPrice,
                write: writePrice,
                priceSource: priceSource,
                longContextInput: lcIn,
                longContextOutput: lcOut,
                longContextCachedInput: lcCached,
                for: id
            )
        }
    }

    var status: RequestStatus {
        get { RequestStatus(rawValue: statusRaw) ?? .interrupted }
        set { statusRaw = newValue.rawValue }
    }

    var kind: RequestKind { RequestKind(rawValue: kindRaw) ?? .answer }

    var firstOutputMs: Int? {
        [firstReasoningMs, firstContentMs].compactMap(LLMUsage.valid).min()
    }

    var tokensPerSecond: Double? {
        guard status == .succeeded, isStreamed, outputChunkCount >= 2,
              let tokens = LLMUsage.valid(completionTokens), tokens > 0,
              let first = firstOutputMs, let last = LLMUsage.valid(lastOutputMs), last > first else { return nil }
        return Double(tokens) * 1000 / Double(last - first)
    }

    var cacheReadPricePerMillion: Double? {
        Self.validPrice(CachePriceSnapshotStore.shared.entry(for: id)?.read)
    }

    var cacheWritePricePerMillion: Double? {
        Self.validPrice(CachePriceSnapshotStore.shared.entry(for: id)?.write)
    }

    var reportedCostUSD: Double? {
        Self.validPrice(CachePriceSnapshotStore.shared.entry(for: id)?.reportedCostUSD)
    }

    var hasModelPricing: Bool {
        if kind.usesAudioPricing { return estimatedCost != nil }
        if Self.validPrice(inputPricePerMillion) != nil && Self.validPrice(outputPricePerMillion) != nil
            && Self.currencies.contains(currency ?? "") {
            return true
        }
        return reportedCostUSD != nil && (currency == nil || currency == "USD")
    }

    var estimatedCost: Double? {
        if kind.usesAudioPricing { return practiceMeter?.cost(for: self) }
        let snapshotEntry = CachePriceSnapshotStore.shared.entry(for: id)
        guard let input = LLMUsage.valid(promptTokens), let output = LLMUsage.valid(completionTokens),
              let inPriceRaw = Self.validPrice(inputPricePerMillion),
              let outPriceRaw = Self.validPrice(outputPricePerMillion),
              let currency, Self.currencies.contains(currency) else {
            return (currency == nil || currency == "USD") ? Self.validPrice(snapshotEntry?.reportedCostUSD) : nil
        }
        let useLongContext = snapshotEntry?.priceSource == .openAIShortContext && input > 272_000
        let inPrice = useLongContext ? (Self.validPrice(snapshotEntry?.longContextInput) ?? inPriceRaw) : inPriceRaw
        let outPrice = useLongContext ? (Self.validPrice(snapshotEntry?.longContextOutput) ?? outPriceRaw) : outPriceRaw
        let readPrice = useLongContext
            ? (Self.validPrice(snapshotEntry?.longContextCachedInput) ?? Self.validPrice(snapshotEntry?.read))
            : Self.validPrice(snapshotEntry?.read)
        let writePrice = Self.validPrice(snapshotEntry?.write)
        let value: Double
        if readPrice != nil || writePrice != nil {
            let cachedRead = min(max(cachedTokens ?? 0, 0), input)
            let cacheWrite = min(max(cacheWriteTokens ?? 0, 0), max(0, input - cachedRead))
            let uncachedInput = max(0, input - cachedRead - cacheWrite)
            let inCost = Double(uncachedInput) * inPrice
                + Double(cachedRead) * (readPrice ?? inPrice)
                + Double(cacheWrite) * (writePrice ?? inPrice)
            value = (inCost + Double(output) * outPrice) / 1_000_000
        } else {
            value = (Double(input) * inPrice + Double(output) * outPrice) / 1_000_000
        }
        return value.isFinite ? value : nil
    }

    var estimatedCacheSavings: Double? {
        guard !kind.usesAudioPricing else { return nil }
        let snapshotEntry = CachePriceSnapshotStore.shared.entry(for: id)
        guard let input = LLMUsage.valid(promptTokens),
              let inPriceRaw = Self.validPrice(inputPricePerMillion),
              let cachedRead = LLMUsage.valid(cachedTokens), cachedRead > 0 else { return nil }
        let useLongContext = snapshotEntry?.priceSource == .openAIShortContext && input > 272_000
        let inPrice = useLongContext ? (Self.validPrice(snapshotEntry?.longContextInput) ?? inPriceRaw) : inPriceRaw
        guard let readPrice = useLongContext
            ? (Self.validPrice(snapshotEntry?.longContextCachedInput) ?? Self.validPrice(snapshotEntry?.read))
            : Self.validPrice(snapshotEntry?.read),
              inPrice > readPrice else { return nil }
        let effectiveCached = min(cachedRead, input)
        let grossSaved = Double(effectiveCached) * (inPrice - readPrice)
        let cacheWrite = max(LLMUsage.valid(cacheWriteTokens) ?? 0, 0)
        let writePrice = Self.validPrice(snapshotEntry?.write)
        let writeSurchargeRate = max(0, (writePrice ?? inPrice) - inPrice)
        let writeSurcharge = Double(cacheWrite) * writeSurchargeRate
        let saved = (grossSaved - writeSurcharge) / 1_000_000
        return saved > 0 && saved.isFinite ? saved : nil
    }

    static let currencies = PricingValidation.currencies

    static func validPrice(_ value: Double?) -> Double? {
        PricingValidation.validPrice(value)
    }

    func observeOutput(reasoning: Bool, elapsedMs: Int) {
        if reasoning {
            if firstReasoningMs == nil { firstReasoningMs = elapsedMs }
        } else if firstContentMs == nil {
            firstContentMs = elapsedMs
        }
        lastOutputMs = elapsedMs
        outputChunkCount += 1
    }

    func finish(_ status: RequestStatus, elapsedMs: Int, now: Date = Date(), summaryStore: UsageSummaryStore? = .shared) {
        self.status = status
        durationMs = elapsedMs
        endedAt = now
        if status != .running, status != .blocked {
            summaryStore?.recordCompletedRequest(
                startedAt: startedAt,
                providerID: providerID,
                succeeded: status == .succeeded,
                promptTokens: LLMUsage.valid(promptTokens),
                completionTokens: LLMUsage.valid(completionTokens),
                cost: estimatedCost,
                currency: currency,
                firstOutputMs: firstOutputMs,
                tokensPerSecond: tokensPerSecond
            )
        }
    }

    func applyBufferedMetrics(_ metrics: PendingRequestMetrics) {
        isStreamed = metrics.isStreamed
        if let firstReasoning = metrics.firstReasoningMs, firstReasoningMs == nil {
            firstReasoningMs = firstReasoning
        }
        if let firstContent = metrics.firstContentMs, firstContentMs == nil {
            firstContentMs = firstContent
        }
        if let lastOutput = metrics.lastOutputMs {
            lastOutputMs = max(lastOutputMs ?? 0, lastOutput)
        }
        if metrics.outputChunkCount > outputChunkCount {
            outputChunkCount = metrics.outputChunkCount
        }
        if let p = metrics.promptTokens { promptTokens = p }
        if let c = metrics.completionTokens { completionTokens = c }
        if let cached = metrics.cachedTokens { cachedTokens = cached }
        if let write = metrics.cacheWriteTokens { cacheWriteTokens = write }
        if let validUSD = metrics.reportedCostUSD {
            CachePriceSnapshotStore.shared.setReportedCost(validUSD, for: id)
            if currency == nil { currency = "USD" }
        }
        if let status = metrics.httpStatus { httpStatus = status }
    }

    func observe(_ event: LLMStreamEvent, elapsedMs: Int) {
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
            if let validUSD = Self.validPrice(usd) {
                CachePriceSnapshotStore.shared.setReportedCost(validUSD, for: id)
                if currency == nil {
                    currency = "USD"
                }
            }
        default:
            break
        }
    }

    func startRetry(after status: Int, elapsedMs: Int, target: ResolvedModelTarget, spec: ModelSpec?,
                    in context: ModelContext) -> RequestRecord {
        httpStatus = status
        finish(.failed, elapsedMs: elapsedMs)
        let next = RequestRecord(target: target, spec: spec, conversationID: conversationID,
                                 messageID: messageID, kind: kind, operationID: operationID, attempt: attempt + 1)
        next.inputPricePerMillion = inputPricePerMillion
        next.outputPricePerMillion = outputPricePerMillion
        next.currency = currency
        let existingEntry = CachePriceSnapshotStore.shared.entry(for: id)
        if let existingEntry {
            CachePriceSnapshotStore.shared.set(
                read: Self.validPrice(existingEntry.read),
                write: Self.validPrice(existingEntry.write),
                priceSource: existingEntry.priceSource,
                longContextInput: Self.validPrice(existingEntry.longContextInput),
                longContextOutput: Self.validPrice(existingEntry.longContextOutput),
                longContextCachedInput: Self.validPrice(existingEntry.longContextCachedInput),
                for: next.id
            )
        }
        context.insert(next)
        return next
    }

    var practiceMeter: PracticeMeter? {
        guard kind.usesAudioPricing, let context = modelContext,
              let row = try? PracticeMeterRecord.find(id, in: context) else { return nil }
        return try? JSONDecoder().decode(PracticeMeter.self, from: row.data)
    }

    var snapshot: Snapshot {
        let entry = CachePriceSnapshotStore.shared.entry(for: id)
        return Snapshot(
            id: id, operationID: operationID, attempt: attempt, conversationID: conversationID,
            messageID: messageID, providerID: providerID, providerName: providerName,
            modelID: modelID, modelDisplayName: modelDisplayName, protocolRaw: protocolRaw,
            kindRaw: kindRaw, statusRaw: statusRaw, startedAt: startedAt, endedAt: endedAt,
            firstReasoningMs: firstReasoningMs, firstContentMs: firstContentMs,
            lastOutputMs: lastOutputMs, durationMs: durationMs, outputChunkCount: outputChunkCount,
            isStreamed: isStreamed, promptTokens: promptTokens, completionTokens: completionTokens,
            cachedTokens: cachedTokens, cacheWriteTokens: cacheWriteTokens,
            httpStatus: httpStatus, inputPricePerMillion: inputPricePerMillion,
            outputPricePerMillion: outputPricePerMillion,
            cacheReadPricePerMillion: Self.validPrice(entry?.read),
            cacheWritePricePerMillion: Self.validPrice(entry?.write),
            reportedCostUSD: Self.validPrice(entry?.reportedCostUSD),
            priceSource: entry?.priceSource,
            longContextInputPricePerMillion: Self.validPrice(entry?.longContextInput),
            longContextOutputPricePerMillion: Self.validPrice(entry?.longContextOutput),
            longContextCachedInputPricePerMillion: Self.validPrice(entry?.longContextCachedInput),
            currency: currency, practiceMeter: practiceMeter
        )
    }

    convenience init(snapshot s: Snapshot, persistCachePrices: Bool = true) {
        let target = ResolvedModelTarget(providerID: s.providerID, providerName: s.providerName,
                                        protocolType: APIProtocolType(rawValue: s.protocolRaw) ?? .openAICompatible,
                                        modelID: s.modelID, modelDisplayName: s.modelDisplayName,
                                        accentHex: "#3F6EF6", supportsVision: false, supportsReasoning: false)
        self.init(target: target, spec: nil, conversationID: s.conversationID, messageID: s.messageID,
                  kind: RequestKind(rawValue: s.kindRaw) ?? .answer, operationID: s.operationID,
                  attempt: s.attempt, now: s.startedAt)
        id = s.id
        protocolRaw = s.protocolRaw
        kindRaw = s.kindRaw
        statusRaw = s.statusRaw == RequestStatus.running.rawValue ? RequestStatus.interrupted.rawValue : s.statusRaw
        endedAt = s.endedAt
        firstReasoningMs = LLMUsage.valid(s.firstReasoningMs)
        firstContentMs = LLMUsage.valid(s.firstContentMs)
        lastOutputMs = LLMUsage.valid(s.lastOutputMs)
        if let first = firstOutputMs, let last = lastOutputMs, last < first { lastOutputMs = nil }
        durationMs = LLMUsage.valid(s.durationMs)
        outputChunkCount = LLMUsage.valid(s.outputChunkCount) ?? 0
        isStreamed = s.isStreamed
        promptTokens = LLMUsage.valid(s.promptTokens)
        completionTokens = LLMUsage.valid(s.completionTokens)
        cachedTokens = LLMUsage.valid(s.cachedTokens)
        cacheWriteTokens = LLMUsage.valid(s.cacheWriteTokens)
        httpStatus = s.httpStatus
        inputPricePerMillion = Self.validPrice(s.inputPricePerMillion)
        outputPricePerMillion = Self.validPrice(s.outputPricePerMillion)
        currency = s.currency ?? (Self.validPrice(s.reportedCostUSD) != nil ? "USD" : nil)
        if persistCachePrices, let pair = s.cachePricePair {
            CachePriceSnapshotStore.shared.set(
                read: pair.read,
                write: pair.write,
                reportedCostUSD: pair.reportedCostUSD,
                priceSource: pair.priceSource,
                longContextInput: pair.longContextInput,
                longContextOutput: pair.longContextOutput,
                longContextCachedInput: pair.longContextCachedInput,
                for: s.id
            )
        }
    }
}
