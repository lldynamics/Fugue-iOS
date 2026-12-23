import Foundation
import FugueCore

public enum RealtimeVoiceBackend: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAI = "openai"
    case gemini = "gemini"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAI:
            return "OpenAI Realtime"
        case .gemini:
            return "Google Gemini Live"
        }
    }

    public var defaultModelID: String {
        switch self {
        case .openAI:
            return RealtimeVoiceHostPolicy.defaultOpenAIModel
        case .gemini:
            return RealtimeVoiceHostPolicy.defaultGeminiModel
        }
    }

    public var inputSampleRate: Int {
        switch self {
        case .openAI:
            return 24_000
        case .gemini:
            return 16_000
        }
    }

    public var outputSampleRate: Int {
        24_000
    }
}

public enum RealtimeVoiceHostPolicy {
    public static let defaultOpenAIModel = "gpt-realtime"
    public static let defaultGeminiModel = "gemini-3.8-live"
    public static let openAIChatTranscriptionModel = "gpt-4o-mini-transcribe"
    public static let openAIPracticeTranscriptionModel = "gpt-4o-transcribe"

    public static func officialHost(for baseURL: String) -> String? {
        guard let url = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              url.port == nil || url.port == 443 else {
            return nil
        }
        return url.host?.lowercased()
    }

    public static func backend(protocolType: APIProtocolType, baseURL: String) -> RealtimeVoiceBackend? {
        guard let host = officialHost(for: baseURL) else { return nil }
        switch protocolType {
        case .openAIResponses where host == "api.openai.com",
             .openAICompatible where host == "api.openai.com":
            return .openAI
        case .gemini where host == "generativelanguage.googleapis.com":
            return .gemini
        default:
            return nil
        }
    }

    /// Returns deduplicated candidate realtime/live model IDs from a provider's discovered models plus canonical defaults.
    public static func suggestedModelIDs(for backend: RealtimeVoiceBackend, discoveredModelIDs: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func append(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let clean = backend == .gemini && trimmed.hasPrefix("models/")
                ? String(trimmed.dropFirst("models/".count))
                : trimmed
            guard !clean.isEmpty, seen.insert(clean.lowercased()).inserted else { return }
            result.append(clean)
        }

        switch backend {
        case .openAI:
            append(defaultOpenAIModel)
            for id in discoveredModelIDs {
                let lower = id.lowercased()
                if lower.contains("realtime") && !lower.contains("transcribe") && !lower.contains("preview") {
                    append(id)
                }
            }
        case .gemini:
            append(defaultGeminiModel)
            append("gemini-3.8-live-extended-thinking")
            for id in discoveredModelIDs {
                let lower = id.lowercased()
                if (lower.contains("live") || lower.contains("native-audio"))
                    && !lower.contains("transcribe")
                    && !lower.contains("translate") {
                    append(id)
                }
            }
        }
        return result
    }
}

public struct RealtimeHistoryTurn: Equatable, Sendable {
    public let role: MessageRole
    public let text: String

    public init(role: MessageRole, text: String) {
        self.role = role
        self.text = text
    }
}

public enum RealtimePace: String, CaseIterable, Sendable {
    case quick, natural, patient

    var eagerness: String {
        switch self { case .quick: "high"; case .natural: "medium"; case .patient: "low" }
    }

    func silence(coaching: Bool) -> Int {
        switch self {
        case .quick: coaching ? 800 : 600
        case .natural: RealtimeSessionConfiguration.silenceDurationMilliseconds(coaching: coaching)
        case .patient: coaching ? 2_000 : 1_800
        }
    }
}

public struct RealtimeSessionConfiguration: Equatable, Sendable {
    static func silenceDurationMilliseconds(coaching: Bool) -> Int { coaching ? 1_200 : 1_000 }

    public var pace: RealtimePace = .natural
    public var voiceName: String?
    public var speed: Double = 1
    public var model: String
    public var instructions: String?
    public var history: [RealtimeHistoryTurn]
    public var usesTapTurns: Bool
    public var isCoaching: Bool
    public var isInChat: Bool
    public var practiceLanguage: String?
    public var builtInSpeakerActive: Bool
    public var needsInitialGreeting: Bool
    public var tools: [LLMToolDefinition]

    public init(
        model: String,
        instructions: String? = nil,
        history: [RealtimeHistoryTurn] = [],
        usesTapTurns: Bool = false,
        isCoaching: Bool = false,
        isInChat: Bool = false,
        practiceLanguage: String? = nil,
        builtInSpeakerActive: Bool = false,
        needsInitialGreeting: Bool = false,
        tools: [LLMToolDefinition] = []
    ) {
        self.model = model
        self.instructions = instructions
        self.history = history
        self.usesTapTurns = usesTapTurns
        self.isCoaching = isCoaching
        self.isInChat = isInChat
        self.practiceLanguage = practiceLanguage
        self.builtInSpeakerActive = builtInSpeakerActive
        self.needsInitialGreeting = needsInitialGreeting
        self.tools = tools
    }
}

public struct RealtimeManualTurnSubmission {
    public let commitFrames: [[String: Any]]
    public let triggerFrames: [[String: Any]]

    public init(commitFrames: [[String: Any]], triggerFrames: [[String: Any]]) {
        self.commitFrames = commitFrames
        self.triggerFrames = triggerFrames
    }
}

public enum RealtimeServerEvent: Equatable, Sendable {
    case setupCompleted
    case turnModeUpdated(usesTapTurns: Bool)
    case itemRegistered(itemID: String)
    case responseCreated(responseID: String)
    case speechStarted(itemID: String?)
    case speechStopped
    case inputAudioCommitted(itemID: String?)
    case transcriptDelta(
        itemID: String,
        responseID: String?,
        role: MessageRole,
        text: String,
        isFinal: Bool,
        replacesExisting: Bool
    )
    case transcriptFinalized(itemID: String, role: MessageRole)
    case transcriptFailed(itemID: String?)
    case audioDelta(itemID: String, responseID: String?, contentIndex: Int, pcm24kMonoInt16: Data)
    case audioDone(itemID: String)
    case interrupted(itemID: String?)
    case toolCall(callID: String, name: String, argumentsJSON: String)
    case toolCallCancelled(callIDs: [String])
    case usageMeterStarted(key: String, kind: RequestKind)
    case usageMeterFinished(
        key: String,
        kind: RequestKind,
        status: RequestStatus,
        rawUsageJSON: Data?,
        meter: PracticeMeter?
    )
    case responseFinished(responseID: String?, errorMessage: String?)
    case geminiTurnActivityStarted
    case geminiUsageUpdated(meter: PracticeMeter)
    case geminiTurnCompleted(status: RequestStatus)
    case serverError(code: String?, eventID: String?, message: String)
}

public protocol RealtimeVoiceProtocolAdapter: Sendable {
    var backend: RealtimeVoiceBackend { get }
    var inputSampleRate: Int { get }
    var outputSampleRate: Int { get }
    var supportsInPlaceTurnModeSwitch: Bool { get }
    var suppressesInterimUserTranscriptsInCoaching: Bool { get }

    func makeWebSocketRequest(
        apiKey: String,
        customHeaders: [CustomHeader],
        config: RealtimeSessionConfiguration
    ) throws -> URLRequest

    /// Frames transmitted immediately after opening the WebSocket.
    func connectFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]]

    /// Frames transmitted right after receiving `setupCompleted` (e.g., Gemini `clientContent` history seeding).
    func postSetupFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]]

    /// Frames transmitted once local audio I/O is ready and an opening tutor greeting is requested.
    func greetingFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]]

    /// Continuous audio streaming frame for hands-free VAD mode.
    func audioAppendFrame(pcmBytes: Data) -> [String: Any]

    /// Optional frames sent immediately when the user presses "Take Turn" in manual tap-to-talk mode.
    func manualTurnBeginFrames() -> [[String: Any]]

    /// Frames sent when the user finishes speaking a manual tap-to-talk turn.
    func manualTurnSubmitFrames(pcmBytes: Data, triggerResponse: Bool) -> [[String: Any]]

    /// Split commit vs trigger frames so runtime can abort response creation on end-of-call races.
    func manualTurnSubmission(pcmBytes: Data) -> RealtimeManualTurnSubmission

    /// Frames sent to flush an open hands-free VAD turn cleanly (e.g., 1s of silence).
    func flushAutomaticTurnFrames() -> [[String: Any]]

    func flushAutomaticTurnFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]]

    /// Frames sent to switch from automatic VAD to manual tap-to-talk in-place (when supported).
    func switchToTapTurnsFrames() -> [[String: Any]]

    /// Mutating wrapper allowing adapters to arm any internal mode-switch acknowledgement state.
    mutating func prepareSwitchToTapTurnsFrames() -> [[String: Any]]
    mutating func prepareSwitchToAutomaticTurnsFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]]

    /// Frames sent to switch back from manual tap-to-talk to automatic VAD in-place (when supported).
    func switchToAutomaticTurnsFrames(isCoaching: Bool, builtInSpeakerActive: Bool) -> [[String: Any]]

    func switchToAutomaticTurnsFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]]

    /// Targeted response cancellation frame, if supported by the protocol.
    func cancelResponseFrame(responseID: String, eventID: String) -> [String: Any]?

    /// Audio truncation frame when local barge-in cuts off assistant playback mid-utterance.
    func truncateItemFrame(itemID: String, contentIndex: Int, playedMilliseconds: Int) -> [String: Any]?

    /// Frames sent to share a camera/book-page JPEG image snapshot mid-call.
    func imageInputFrames(jpegData: Data, caption: String?, triggerResponse: Bool) -> [[String: Any]]

    /// Frames sent to return the output of an in-call tool invocation back to the model.
    func toolResultFrames(callID: String, name: String, outputJSON: String) -> [[String: Any]]

    /// Decodes a raw JSON object from the WebSocket into normalized `RealtimeServerEvent` values.
    mutating func decodeServerFrame(_ event: [String: Any], rates: PracticeAudioRates?) -> [RealtimeServerEvent]
}

public extension RealtimeVoiceProtocolAdapter {
    func textInputFrames(_ text: String, manual: Bool = false) -> [[String: Any]] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        switch backend {
        case .openAI:
            return [
                ["type": "conversation.item.create", "item": [
                    "type": "message", "role": "user", "content": [["type": "input_text", "text": text]]
                ] as [String: Any]],
                ["type": "response.create"]
            ]
        case .gemini:
            if manual {
                return [
                    ["realtimeInput": ["activityStart": [:] as [String: Any]]],
                    ["realtimeInput": ["text": text]],
                    ["realtimeInput": ["activityEnd": [:] as [String: Any]]]
                ]
            }
            return [["realtimeInput": ["text": text]]]
        }
    }

    var suppressesInterimUserTranscriptsInCoaching: Bool { false }

    func flushAutomaticTurnFrames() -> [[String: Any]] {
        // Flush even the longest configured pause when the capture pump stops sending audio.
        let duration = RealtimeSessionConfiguration.silenceDurationMilliseconds(coaching: true) + 200
        return [audioAppendFrame(pcmBytes: Data(repeating: 0, count: inputSampleRate * 2 * duration / 1_000))]
    }

    func flushAutomaticTurnFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        guard config.pace == .patient else { return flushAutomaticTurnFrames() }
        let ms = config.pace.silence(coaching: config.isCoaching) + 200
        return [audioAppendFrame(pcmBytes: Data(count: inputSampleRate * 2 * ms / 1_000))]
    }

    func switchToAutomaticTurnsFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        switchToAutomaticTurnsFrames(isCoaching: config.isCoaching, builtInSpeakerActive: config.builtInSpeakerActive)
    }

    mutating func prepareSwitchToAutomaticTurnsFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        switchToAutomaticTurnsFrames(for: config)
    }

    mutating func prepareSwitchToTapTurnsFrames() -> [[String: Any]] {
        switchToTapTurnsFrames()
    }

    func switchToAutomaticTurnsFrames(isCoaching: Bool, builtInSpeakerActive: Bool) -> [[String: Any]] {
        []
    }

    func manualTurnSubmission(pcmBytes: Data) -> RealtimeManualTurnSubmission {
        RealtimeManualTurnSubmission(
            commitFrames: [],
            triggerFrames: manualTurnSubmitFrames(pcmBytes: pcmBytes, triggerResponse: true)
        )
    }

    func imageInputFrames(jpegData: Data, caption: String?, triggerResponse: Bool) -> [[String: Any]] {
        []
    }

    func toolResultFrames(callID: String, name: String, outputJSON: String) -> [[String: Any]] {
        []
    }
}

public enum RealtimeVoiceAdapterFactory {
    public static func makeAdapter(for backend: RealtimeVoiceBackend) -> any RealtimeVoiceProtocolAdapter {
        switch backend {
        case .openAI:
            return OpenAIRealtimeVoiceAdapter()
        case .gemini:
            return GeminiLiveVoiceAdapter()
        }
    }
}
