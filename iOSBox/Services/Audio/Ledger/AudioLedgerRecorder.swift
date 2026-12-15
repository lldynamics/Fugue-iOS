import Foundation
import SwiftData
import FugueCore

/// Records ASR and Cloud TTS requests and practice metering into the SwiftData request ledger.
@MainActor
enum AudioLedgerRecorder {
    @discardableResult
    static func recordAudioLedgerEntry(
        providerID: UUID? = nil,
        baseURL: String,
        modelID: String,
        isSpeechSynthesis: Bool,
        status: RequestStatus,
        httpStatus: Int? = nil,
        elapsedMs: Int,
        usage: [String: Any]? = nil,
        durationSeconds: Double? = nil,
        characterCount: Int? = nil,
        context suppliedContext: ModelContext? = nil
    ) -> RequestRecord? {
        let context: ModelContext
        let allowFallbackTarget: Bool
        if let suppliedContext {
            context = suppliedContext
            allowFallbackTarget = true
        } else {
            let mainContext = AppRuntime.persistence.container.mainContext
            guard PersistenceController.canCommitUserData(in: mainContext),
                  mainContext.container.configurations.allSatisfy({ !$0.isStoredInMemoryOnly }) else {
                return nil
            }
            context = mainContext
            allowFallbackTarget = false
        }

        let providers = (try? context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        let matches = providers.filter { provider in
            !provider.isDeleted && provider.isEnabled && provider.baseURL == baseURL
                && (providerID == nil || provider.id == providerID)
        }
        let matchedProvider = matches.count == 1 ? matches.first : nil

        guard matchedProvider != nil || allowFallbackTarget else {
            return nil
        }

        let cleanModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = cleanModel.isEmpty ? (isSpeechSynthesis ? "tts-1" : "whisper-1") : cleanModel
        let badge = isSpeechSynthesis ? "TTS" : "ASR"
        let recordProviderID = matchedProvider?.id ?? providerID ?? UUID()
        let providerName = matchedProvider?.name ?? AudioEndpointPolicy.normalizedHostAndPath(from: baseURL)?.host ?? "OpenAI Audio"
        let protocolType = matchedProvider?.protocolType ?? .openAICompatible
        let spec = matchedProvider?.models.first(where: { $0.id == effectiveModel })
        let kind: RequestKind = isSpeechSynthesis ? .speechSynthesis : .audioTranscription

        let target = ResolvedModelTarget(
            providerID: recordProviderID,
            providerName: providerName,
            protocolType: protocolType,
            modelID: effectiveModel,
            modelDisplayName: "\(effectiveModel) (\(badge))",
            accentHex: "#3F6EF6",
            supportsVision: false,
            supportsReasoning: false
        )
        let ended = Date()
        let clampedMs = max(0, elapsedMs)
        let started = ended.addingTimeInterval(-Double(clampedMs) / 1000.0)
        let record = RequestRecord(
            target: target,
            spec: spec,
            conversationID: UUID(),
            messageID: UUID(),
            kind: kind,
            now: started
        )
        record.isStreamed = false
        record.httpStatus = httpStatus
        record.finish(status, elapsedMs: clampedMs, now: ended)
        context.insert(record)

        let effectiveMeter: PracticeMeter? = {
            if isSpeechSynthesis {
                guard let chars = characterCount.flatMap(LLMUsage.valid) else { return nil }
                return PracticeMeter(characters: chars, rates: spec?.audioRates)
            }
            if let usage {
                let parsed = PracticeMeter(usage: usage, kind: kind, rates: spec?.audioRates)
                if let secs = parsed.seconds, secs > 0 {
                    return parsed
                }
                if let inp = parsed.input, let out = parsed.output, parsed.audioInput != nil, (inp > 0 || out > 0) {
                    return parsed
                }
            }
            if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0, durationSeconds <= 86_400 {
                return PracticeMeter(seconds: durationSeconds, rates: spec?.audioRates)
            }
            return nil
        }()
        if let meter = effectiveMeter {
            record.promptTokens = meter.input
            record.completionTokens = meter.output
            record.cachedTokens = meter.cached
            if let row = try? PracticeMeterRecord(requestID: record.id, meter: meter) {
                context.insert(row)
            }
        }
        try? context.save()
        return record
    }

    nonisolated static func elapsedMilliseconds(since startInstant: ContinuousClock.Instant) -> Int {
        let d = startInstant.duration(to: .now)
        return Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    static func recordFailureIfNeeded(
        shouldRecord: Bool,
        error: Error,
        providerID: UUID?,
        baseURL: String,
        modelID: String,
        isSpeechSynthesis: Bool,
        startInstant: ContinuousClock.Instant,
        ledgerContainer: ModelContainer?
    ) {
        guard shouldRecord, !(error is AppCompliance.ConsentRequired) else { return }
        let elapsedMs = elapsedMilliseconds(since: startInstant)
        let status: RequestStatus = (error is CancellationError) ? .cancelled : .failed
        let httpCode: Int? = if case let LLMError.httpError(code, _) = error { code } else { nil }
        _ = recordAudioLedgerEntry(
            providerID: providerID,
            baseURL: baseURL,
            modelID: modelID,
            isSpeechSynthesis: isSpeechSynthesis,
            status: status,
            httpStatus: httpCode,
            elapsedMs: elapsedMs,
            context: ledgerContainer?.mainContext
        )
    }
}
