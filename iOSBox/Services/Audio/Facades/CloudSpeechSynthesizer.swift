import Foundation
import SwiftData
import FugueCore
import FugueLLM

/// Public facade orchestrating cloud TTS synthesis across sentence chunking,
/// key-rotated HTTP transport, and ledger metering.
enum CloudSpeechSynthesizer {
    private static let maxAudioResponseBytes = 16 * 1024 * 1024

    static let presetModels = ["tts-1", "tts-1-hd", "gpt-4o-mini-tts"]
    static let presetVoices = ["alloy", "nova", "shimmer", "echo", "fable", "onyx", "coral", "sage", "ash", "ballad", "verse"]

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
                AudioHTTPExecutor.makeAuthorizedPOSTRequest(
                    url: endpoint,
                    contentType: "application/json",
                    accept: "audio/mpeg, audio/*",
                    apiKey: activeKey,
                    customHeaders: request.customHeaders,
                    body: body
                )
            }
            guard !data.isEmpty else {
                throw LLMError.emptyResponse
            }
            if shouldRecordLedger {
                let elapsedMs = AudioLedgerRecorder.elapsedMilliseconds(since: startInstant)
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
            await AudioLedgerRecorder.recordFailureIfNeeded(
                shouldRecord: shouldRecordLedger,
                error: error,
                providerID: request.providerID,
                baseURL: request.baseURL,
                modelID: request.model,
                isSpeechSynthesis: true,
                startInstant: startInstant,
                ledgerContainer: ledgerContainer
            )
            throw error
        }
    }
}
