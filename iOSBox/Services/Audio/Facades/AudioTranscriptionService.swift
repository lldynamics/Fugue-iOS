import Foundation
import SwiftData
import FugueCore
import FugueLLM

/// Public facade orchestrating cloud audio transcription across endpoint routing, multipart encoding,
/// key-rotated HTTP transport, response parsing, and ledger recording.
enum AudioTranscriptionService {
    static let maxResponseBytes = 4 * 1024 * 1024

    static let presetModels = [
        "whisper-1",
        "gpt-4o-mini-transcribe",
        "whisper-large-v3-turbo",
        "FunAudioLLM/SenseVoiceSmall"
    ]

    static var presetLanguages: [(code: String, label: String)] {
        [
            ("", String(localized: "自动识别")),
            ("zh", "中文"),
            ("en", "English"),
            ("ja", "日本語")
        ]
    }

    static func transcribe(
        _ request: AudioTranscriptionRequest,
        keyRouter: APIKeyPoolRouter = .shared,
        session: URLSession? = nil,
        consentDefaults: UserDefaults = AppCompliance.consentDefaults,
        ledgerContainer: ModelContainer? = nil
    ) async throws -> String {
        guard !request.audioData.isEmpty else {
            throw LLMError.apiError(String(localized: "音频内容为空，无法转写。"))
        }
        guard request.audioData.count <= AudioMultipartCodec.maxAudioBytes else {
            throw LLMError.apiError(String(localized: "音频文件超过 25 MB 上限，请剪辑后分段转写。"))
        }

        let endpoint = try EndpointResolver.audioTranscriptionsEndpoint(baseURL: request.baseURL)
        let boundary = "FugueBoundary-\(UUID().uuidString)"
        let safeMime = AudioMultipartCodec.mimeType(forFileName: request.fileName)
        let body = AudioMultipartCodec.buildMultipartBody(
            boundary: boundary,
            fileName: request.fileName,
            mimeType: request.mimeType.isEmpty ? safeMime : request.mimeType,
            audioData: request.audioData,
            model: request.model,
            language: request.language
        )

        let shouldRecordLedger = ledgerContainer != nil || session == nil
        let startInstant = ContinuousClock.now
        do {
            let (data, contentType) = try await AudioHTTPExecutor.executeWithKeyRotation(
                baseURL: request.baseURL,
                primaryKey: request.apiKey,
                extraKeys: request.apiKeys,
                keyRouter: keyRouter,
                session: session ?? AudioHTTPExecutor.defaultSession,
                maxResponseBytes: maxResponseBytes,
                consentDefaults: consentDefaults,
                validateBeforeSending: request.validateBeforeSending
            ) { activeKey in
                AudioHTTPExecutor.makeAuthorizedPOSTRequest(
                    url: endpoint,
                    contentType: "multipart/form-data; boundary=\(boundary)",
                    accept: "application/json, text/plain",
                    apiKey: activeKey,
                    customHeaders: request.customHeaders,
                    body: body
                )
            }
            let payload = try AudioTranscriptionResponseParser.parsePayload(data: data, contentType: contentType)
            let resolvedDuration = payload.durationSeconds ?? AudioTranscriptionResponseParser.measureAudioDurationSeconds(request.audioData)
            if shouldRecordLedger {
                let elapsedMs = AudioLedgerRecorder.elapsedMilliseconds(since: startInstant)
                let usageSnapshot = payload.usage
                await MainActor.run {
                    _ = AudioLedgerRecorder.recordAudioLedgerEntry(
                        providerID: request.providerID, baseURL: request.baseURL,
                        modelID: request.model,
                        isSpeechSynthesis: false,
                        status: .succeeded,
                        httpStatus: 200,
                        elapsedMs: elapsedMs,
                        usage: usageSnapshot?.toDictionary(),
                        durationSeconds: resolvedDuration,
                        context: ledgerContainer?.mainContext
                    )
                }
            }
            return payload.text
        } catch {
            await AudioLedgerRecorder.recordFailureIfNeeded(
                shouldRecord: shouldRecordLedger,
                error: error,
                providerID: request.providerID,
                baseURL: request.baseURL,
                modelID: request.model,
                isSpeechSynthesis: false,
                startInstant: startInstant,
                ledgerContainer: ledgerContainer
            )
            throw error
        }
    }
}
