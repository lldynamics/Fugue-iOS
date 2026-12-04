import Foundation
import SwiftData

/// Public facade orchestrating cloud audio transcription across endpoint routing, multipart encoding,
/// key-rotated HTTP transport, response parsing, and ledger recording.
enum AudioTranscriptionService {
    typealias AudioCapabilityKind = iOSBox.AudioCapabilityKind

    static let maxAudioBytes = AudioMultipartCodec.maxAudioBytes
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

    static func supportsOpenAIAudioTranscriptions(baseURL: String) -> Bool {
        AudioEndpointPolicy.supportsOpenAIAudioTranscriptions(baseURL: baseURL)
    }

    static func supportsOpenAIAudioSpeech(baseURL: String) -> Bool {
        AudioEndpointPolicy.supportsOpenAIAudioSpeech(baseURL: baseURL)
    }

    @MainActor
    static func resolveAudioProvider(
        in providers: [ProviderConfig],
        preferredID: UUID?,
        capability: AudioCapabilityKind = .transcription
    ) -> ProviderConfig? {
        AudioEndpointPolicy.resolveAudioProvider(in: providers, preferredID: preferredID, capability: capability)
    }

    @MainActor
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
        AudioLedgerRecorder.recordAudioLedgerEntry(
            providerID: providerID,
            baseURL: baseURL,
            modelID: modelID,
            isSpeechSynthesis: isSpeechSynthesis,
            status: status,
            httpStatus: httpStatus,
            elapsedMs: elapsedMs,
            usage: usage,
            durationSeconds: durationSeconds,
            characterCount: characterCount,
            context: suppliedContext
        )
    }

    static func sanitizeFileName(_ raw: String) -> String {
        AudioMultipartCodec.sanitizeFileName(raw)
    }

    static func mimeType(forFileName fileName: String) -> String {
        AudioMultipartCodec.mimeType(forFileName: fileName)
    }

    static func readBoundedAudioData(from url: URL, maxBytes: Int = maxAudioBytes) throws -> Data {
        try AudioMultipartCodec.readBoundedAudioData(from: url, maxBytes: maxBytes)
    }

    static func buildMultipartBody(
        boundary: String,
        fileName: String,
        mimeType: String,
        audioData: Data,
        model: String,
        language: String
    ) -> Data {
        AudioMultipartCodec.buildMultipartBody(
            boundary: boundary,
            fileName: fileName,
            mimeType: mimeType,
            audioData: audioData,
            model: model,
            language: language
        )
    }

    static func parseTranscriptionResponse(data: Data, contentType: String? = nil) throws -> String {
        try AudioTranscriptionResponseParser.parseText(data: data, contentType: contentType)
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
        guard request.audioData.count <= maxAudioBytes else {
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
                var req = URLRequest(url: endpoint)
                req.httpMethod = "POST"
                req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                req.setValue("application/json, text/plain", forHTTPHeaderField: "Accept")
                if !activeKey.isEmpty {
                    req.setValue("Bearer \(activeKey)", forHTTPHeaderField: "Authorization")
                }
                LLMHTTPPolicy.applyCustomHeaders(request.customHeaders, to: &req)
                req.httpBody = body
                return req
            }
            let payload = try AudioTranscriptionResponseParser.parsePayload(data: data, contentType: contentType)
            let resolvedDuration = payload.durationSeconds ?? AudioTranscriptionResponseParser.measureAudioDurationSeconds(request.audioData)
            if shouldRecordLedger {
                let d = startInstant.duration(to: .now)
                let elapsedMs = Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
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
                        isSpeechSynthesis: false,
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
