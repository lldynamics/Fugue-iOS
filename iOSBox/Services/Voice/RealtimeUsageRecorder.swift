import Foundation
import FugueCore
import FugueLLM
import SwiftData

/// Unified usage and audio-rate ledger writer for OpenAI Realtime and Google Gemini Live calls.
@MainActor
final class RealtimeUsageRecorder {
    private weak var activeProviderRef: ProviderConfig?
    private var activeModelID: String = ""
    private var activeConversationID: UUID = UUID()
    private var isCoachingSession: Bool = false

    private var openAIRequests: [String: RequestRecord] = [:]
    private var openAIMeterRows: [UUID: PracticeMeterRecord] = [:]

    private var activeGeminiRecord: RequestRecord?
    private var activeGeminiMeterRow: PracticeMeterRecord?
    private var closedGeminiTurnStatus: RequestStatus?

    init() {}

    func configure(
        provider: ProviderConfig,
        modelID: String,
        conversationID: UUID,
        isCoaching: Bool = false
    ) {
        activeProviderRef = provider
        activeModelID = modelID
        activeConversationID = conversationID
        isCoachingSession = isCoaching
        openAIRequests.removeAll()
        openAIMeterRows.removeAll()
        activeGeminiRecord = nil
        activeGeminiMeterRow = nil
        closedGeminiTurnStatus = nil
    }

    var activeAudioRates: PracticeAudioRates? {
        activeProviderRef?.models.first { $0.id == activeModelID }?.audioRates
    }

    func meterOpenAI(
        _ key: String,
        kind: RequestKind,
        usage: [String: Any]? = nil,
        preparsedMeter: PracticeMeter? = nil,
        status: RequestStatus = .running
    ) {
        guard let provider = activeProviderRef,
              !provider.isDeleted,
              let context = provider.modelContext,
              PersistenceController.canCommitUserData(in: context) else {
            return
        }
        let id = kind.rawValue + "/" + key
        let record: RequestRecord
        if let existing = openAIRequests[id] {
            guard existing.status == .running, status != .running else { return }
            record = existing
        } else {
            let transcriptionModel = isCoachingSession
                ? RealtimeVoiceHostPolicy.openAIPracticeTranscriptionModel
                : RealtimeVoiceHostPolicy.openAIChatTranscriptionModel
            let modelID = kind == .practiceTranscription ? transcriptionModel : activeModelID
            let spec = provider.models.first { $0.id == modelID } ?? ModelSpec(id: modelID)
            record = RequestRecord(
                target: provider.makeTarget(for: spec),
                spec: spec,
                conversationID: activeConversationID,
                messageID: UUID(),
                kind: kind
            )
            record.isStreamed = false
            context.insert(record)
            openAIRequests[id] = record
            if let row = try? PracticeMeterRecord(requestID: record.id, meter: .init(usage: nil, kind: kind, rates: spec.audioRates)) {
                context.insert(row)
                openAIMeterRows[record.id] = row
            }
        }

        if status != .running {
            if let row = openAIMeterRows[record.id] {
                let rates = (try? JSONDecoder().decode(PracticeMeter.self, from: row.data))?.rates
                let meter: PracticeMeter
                if var preparsedMeter {
                    preparsedMeter.rates = rates
                    meter = preparsedMeter
                } else {
                    meter = PracticeMeter(usage: usage, kind: kind, rates: rates)
                }
                record.promptTokens = meter.input
                record.completionTokens = meter.output
                record.cachedTokens = meter.cached
                if let encoded = try? JSONEncoder().encode(meter) {
                    row.data = encoded
                }
            }
            record.finish(status, elapsedMs: max(0, Int(Date().timeIntervalSince(record.startedAt) * 1000)))
        }
        try? context.save()
    }

    func rotateClosedGeminiTurnIfNeeded(startsNewTurnActivity: Bool) {
        guard let closedStatus = closedGeminiTurnStatus, startsNewTurnActivity else { return }
        if let record = activeGeminiRecord, record.status == .running {
            record.finish(closedStatus, elapsedMs: max(1, Int(Date().timeIntervalSince(record.startedAt) * 1000)))
            if let ctx = activeProviderRef?.modelContext, PersistenceController.canCommitUserData(in: ctx) {
                try? ctx.save()
            }
        }
        activeGeminiRecord = nil
        activeGeminiMeterRow = nil
        closedGeminiTurnStatus = nil
    }

    func recordGeminiUsage(_ usageMeta: [String: Any]) {
        let specRates = activeProviderRef?.models.first { $0.id == activeModelID }?.audioRates
        guard let meter = GeminiLiveVoiceAdapter.parseGeminiMeter(usageMeta, rates: specRates) else { return }
        recordGeminiMeter(meter)
    }

    func recordGeminiMeter(_ incomingMeter: PracticeMeter) {
        guard let provider = activeProviderRef,
              !provider.isDeleted,
              let context = provider.modelContext,
              PersistenceController.canCommitUserData(in: context) else {
            return
        }
        let spec = provider.models.first { $0.id == activeModelID } ?? ModelSpec(id: activeModelID)
        let record: RequestRecord
        if let existing = activeGeminiRecord {
            record = existing
        } else {
            let created = RequestRecord(
                target: provider.makeTarget(for: spec),
                spec: spec,
                conversationID: activeConversationID,
                messageID: UUID(),
                kind: .practiceVoice
            )
            created.isStreamed = false
            context.insert(created)
            activeGeminiRecord = created
            record = created
            if let row = try? PracticeMeterRecord(requestID: created.id, meter: PracticeMeter(rates: spec.audioRates)) {
                context.insert(row)
                activeGeminiMeterRow = row
            }
        }

        var meter = incomingMeter
        meter.rates = spec.audioRates
        record.promptTokens = meter.input
        record.completionTokens = meter.output
        record.cachedTokens = meter.cached
        if let row = activeGeminiMeterRow, let encoded = try? JSONEncoder().encode(meter) {
            row.data = encoded
        }
        if let closedStatus = closedGeminiTurnStatus, record.status == .running {
            record.finish(closedStatus, elapsedMs: max(1, Int(Date().timeIntervalSince(record.startedAt) * 1000)))
        }
        try? context.save()
    }

    func finishGeminiTurn(status: RequestStatus) {
        closedGeminiTurnStatus = status
        guard let record = activeGeminiRecord, record.status == .running else { return }
        record.finish(status, elapsedMs: max(1, Int(Date().timeIntervalSince(record.startedAt) * 1000)))
        if let ctx = activeProviderRef?.modelContext, PersistenceController.canCommitUserData(in: ctx) {
            try? ctx.save()
        }
    }

    func finalizeActiveRecords(now: Date = Date()) {
        var mutated = false
        for request in openAIRequests.values where request.status == .running {
            request.finish(.interrupted, elapsedMs: max(0, Int(now.timeIntervalSince(request.startedAt) * 1000)), now: now)
            mutated = true
        }
        if let gemini = activeGeminiRecord, gemini.status == .running {
            gemini.finish(closedGeminiTurnStatus ?? .interrupted, elapsedMs: max(1, Int(now.timeIntervalSince(gemini.startedAt) * 1000)), now: now)
            mutated = true
        }
        if mutated, let ctx = activeProviderRef?.modelContext, PersistenceController.canCommitUserData(in: ctx) {
            try? ctx.save()
        }
        openAIRequests.removeAll()
        openAIMeterRows.removeAll()
        activeGeminiRecord = nil
        activeGeminiMeterRow = nil
        closedGeminiTurnStatus = nil
    }
}
