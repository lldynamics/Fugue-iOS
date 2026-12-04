import Foundation
import SwiftData

/// Public facade orchestrating cloud TTS synthesis across sentence chunking,
/// key-rotated HTTP transport, and ledger metering.
enum CloudSpeechSynthesizer {
    static let maxInputCharacters = CloudSpeechTextChunker.maxInputCharacters
    static let maxAudioResponseBytes = 16 * 1024 * 1024

    static let presetModels = ["tts-1", "tts-1-hd", "gpt-4o-mini-tts"]
    static let presetVoices = ["alloy", "nova", "shimmer", "echo", "fable", "onyx", "coral", "sage", "ash", "ballad", "verse"]

    static func splitForStreaming(
        _ cleanedSpeechText: String,
        firstChunkMax: Int = 520,
        subsequentMax: Int = 3200
    ) -> [String] {
        CloudSpeechTextChunker.splitForStreaming(
            cleanedSpeechText,
            firstChunkMax: firstChunkMax,
            subsequentMax: subsequentMax
        )
    }

    static func prepareInputText(_ cleanedSpeechText: String, maxCharacters: Int = maxInputCharacters) -> String {
        CloudSpeechTextChunker.prepareInputText(cleanedSpeechText, maxCharacters: maxCharacters)
    }

    static func buildRequestBody(model: String, voice: String, input: String) throws -> Data {
        try CloudSpeechTextChunker.buildRequestBody(model: model, voice: voice, input: input)
    }

    static func synthesize(
        _ request: CloudTTSRequest,
        keyRouter: APIKeyPoolRouter = .shared,
        session: URLSession? = nil,
        consentDefaults: UserDefaults = AppCompliance.consentDefaults,
        ledgerContainer: ModelContainer? = nil
    ) async throws -> Data {
        let prepared = CloudSpeechTextChunker.prepareInputText(request.input)
        guard !prepared.isEmpty else {
            throw LLMError.emptyResponse
        }
        let endpoint = try EndpointResolver.audioSpeechEndpoint(baseURL: request.baseURL)
        let body = try CloudSpeechTextChunker.buildRequestBody(model: request.model, voice: request.voice, input: prepared)

        let shouldRecordLedger = ledgerContainer != nil || session == nil
        let startInstant = ContinuousClock.now
        do {
            let (data, _) = try await AudioHTTPExecutor.executeWithKeyRotation(
                baseURL: request.baseURL,
                primaryKey: request.apiKey,
                extraKeys: request.apiKeys,
                keyRouter: keyRouter,
                session: session ?? AudioHTTPExecutor.defaultSession,
                maxResponseBytes: maxAudioResponseBytes,
                consentDefaults: consentDefaults,
                validateBeforeSending: request.validateBeforeSending
            ) { activeKey in
                var req = URLRequest(url: endpoint)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("audio/mpeg, audio/*", forHTTPHeaderField: "Accept")
                if !activeKey.isEmpty {
                    req.setValue("Bearer \(activeKey)", forHTTPHeaderField: "Authorization")
                }
                LLMHTTPPolicy.applyCustomHeaders(request.customHeaders, to: &req)
                req.httpBody = body
                return req
            }
            guard !data.isEmpty else {
                throw LLMError.emptyResponse
            }
            if shouldRecordLedger {
                let d = startInstant.duration(to: .now)
                let elapsedMs = Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
                await MainActor.run {
                    _ = AudioLedgerRecorder.recordAudioLedgerEntry(
                        providerID: request.providerID, baseURL: request.baseURL,
                        modelID: request.model,
                        isSpeechSynthesis: true,
                        status: .succeeded,
                        httpStatus: 200,
                        elapsedMs: elapsedMs,
                        characterCount: prepared.count,
                        context: ledgerContainer?.mainContext
                    )
                }
            }
            return data
        } catch {
            if shouldRecordLedger, !(error is AppCompliance.ConsentRequired) {
                let d = startInstant.duration(to: .now)
                let elapsedMs = Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
                let status: RequestStatus = (error is CancellationError) ? .cancelled : .failed
                let httpCode: Int? = {
                    if case let LLMError.httpError(code, _) = error { return code }
                    return nil
                }()
                await MainActor.run {
                    _ = AudioLedgerRecorder.recordAudioLedgerEntry(
                        providerID: request.providerID, baseURL: request.baseURL,
                        modelID: request.model,
                        isSpeechSynthesis: true,
                        status: status,
                        httpStatus: httpCode,
                        elapsedMs: elapsedMs,
                        context: ledgerContainer?.mainContext
                    )
                }
            }
            throw error
        }
    }
}
