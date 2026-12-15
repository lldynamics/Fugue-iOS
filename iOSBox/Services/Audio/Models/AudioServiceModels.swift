import Foundation
import FugueCore

enum TranscriptActionMode: Sendable {
    case meetingMinutes
    case voiceNoteCleanup
    case insertRaw
}

enum AudioCapabilityKind: Sendable {
    case transcription
    case speech
}

struct AudioTranscriptionRequest: Sendable {
    let providerID: UUID?
    let validateBeforeSending: (@MainActor @Sendable () throws -> Void)?
    let baseURL: String
    let apiKey: String
    let apiKeys: [String]
    let customHeaders: [CustomHeader]
    let model: String
    let language: String
    let fileName: String
    let mimeType: String
    let audioData: Data

    init(
        providerID: UUID? = nil,
        validateBeforeSending: (@MainActor @Sendable () throws -> Void)? = nil,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader] = [],
        model: String = "whisper-1",
        language: String = "",
        fileName: String,
        mimeType: String,
        audioData: Data
    ) {
        self.providerID = providerID
        self.validateBeforeSending = validateBeforeSending
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.apiKeys = apiKeys
        self.customHeaders = customHeaders
        self.model = model
        self.language = language
        self.fileName = fileName
        self.mimeType = mimeType
        self.audioData = audioData
    }
}

struct CloudTTSRequest: Sendable {
    let providerID: UUID?
    let validateBeforeSending: (@MainActor @Sendable () throws -> Void)?
    let baseURL: String
    let apiKey: String
    let apiKeys: [String]
    let customHeaders: [CustomHeader]
    let model: String
    let voice: String
    let input: String

    init(
        providerID: UUID? = nil,
        validateBeforeSending: (@MainActor @Sendable () throws -> Void)? = nil,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader] = [],
        model: String = "tts-1",
        voice: String = "alloy",
        input: String
    ) {
        self.providerID = providerID
        self.validateBeforeSending = validateBeforeSending
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.apiKeys = apiKeys
        self.customHeaders = customHeaders
        self.model = model
        self.voice = voice
        self.input = input
    }
}

struct AudioTranscriptionUsageSnapshot: Sendable {
    let usageType: String?
    let seconds: Double?
    let inputTokens: Int?
    let outputTokens: Int?
    let audioInputTokens: Int?
    let audioOutputTokens: Int?
    let cachedTokens: Int?
    let cachedAudioTokens: Int?

    init?(raw: [String: Any]?) {
        guard let raw else { return nil }
        self.usageType = raw["type"] as? String
        if let n = raw["seconds"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
            self.seconds = n.doubleValue
        } else {
            self.seconds = nil
        }
        func intVal(_ v: Any?) -> Int? {
            guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return n.intValue
        }
        let incoming = (raw["input_token_details"] as? [String: Any]) ?? (raw["input_tokens_details"] as? [String: Any])
        let outgoing = (raw["output_token_details"] as? [String: Any]) ?? (raw["output_tokens_details"] as? [String: Any])
        let cachedDetails = incoming?["cached_tokens_details"] as? [String: Any]
        self.inputTokens = intVal(raw["input_tokens"])
        self.outputTokens = intVal(raw["output_tokens"])
        self.audioInputTokens = intVal(incoming?["audio_tokens"])
        self.audioOutputTokens = intVal(outgoing?["audio_tokens"])
        self.cachedTokens = intVal(incoming?["cached_tokens"])
        self.cachedAudioTokens = intVal(cachedDetails?["audio_tokens"])
    }

    func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [:]
        if let usageType { dict["type"] = usageType }
        if let seconds { dict["seconds"] = seconds }
        if let inputTokens { dict["input_tokens"] = inputTokens }
        if let outputTokens { dict["output_tokens"] = outputTokens }
        var incoming: [String: Any] = [:]
        if let audioInputTokens { incoming["audio_tokens"] = audioInputTokens }
        if let cachedTokens { incoming["cached_tokens"] = cachedTokens }
        if let cachedAudioTokens { incoming["cached_tokens_details"] = ["audio_tokens": cachedAudioTokens] }
        if !incoming.isEmpty { dict["input_token_details"] = incoming }
        if let audioOutputTokens { dict["output_token_details"] = ["audio_tokens": audioOutputTokens] }
        return dict
    }
}

struct AudioTranscriptionPayload: Sendable {
    let text: String
    let durationSeconds: Double?
    let usage: AudioTranscriptionUsageSnapshot?
}
