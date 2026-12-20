import Foundation
import FugueCore

public struct OpenAIRealtimeVoiceAdapter: RealtimeVoiceProtocolAdapter {
    public let backend: RealtimeVoiceBackend = .openAI
    public let inputSampleRate: Int = 24_000
    public let outputSampleRate: Int = 24_000
    public let supportsInPlaceTurnModeSwitch: Bool = true
    public let suppressesInterimUserTranscriptsInCoaching: Bool = true

    private var pendingTapMode: Bool?
    private var toolCallsInResponse = 0

    public init() {}

    public func makeWebSocketRequest(
        apiKey: String,
        customHeaders: [CustomHeader],
        config: RealtimeSessionConfiguration
    ) throws -> URLRequest {
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw LLMError.unavailableModel }
        var components = URLComponents(string: "wss://api.openai.com/v1/realtime")
        components?.queryItems = [URLQueryItem(name: "model", value: model)]
        guard let endpoint = components?.url else { throw LLMError.unavailableModel }

        var request = URLRequest(url: endpoint, timeoutInterval: 30)
        let cleanKey = EndpointRedactor.sanitizedAPIKey(apiKey)
        guard !cleanKey.isEmpty else { throw LLMError.unavailableModel }
        request.setValue("Bearer " + cleanKey, forHTTPHeaderField: "Authorization")
        LLMHTTPPolicy.applyCustomHeaders(customHeaders, to: &request)
        return request
    }

    private static func usesSemanticDetection(_ model: String) -> Bool {
        let id = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // GA speech-to-speech models, including dated snapshots. Keep preview and custom IDs on server VAD.
        return ["gpt-realtime", "gpt-realtime-mini"].contains { family in
            id == family || (id.hasPrefix(family + "-") && id.dropFirst(family.count + 1).first?.isNumber == true)
        }
    }

    private static func inputSettings(for config: RealtimeSessionConfiguration) -> [String: Any] {
        var vad: [String: Any] = ["create_response": true, "interrupt_response": true]
        if usesSemanticDetection(config.model) {
            vad["type"] = "semantic_vad"
            vad["eagerness"] = config.pace.eagerness
        } else {
            vad["type"] = "server_vad"
            vad["threshold"] = config.builtInSpeakerActive ? 0.625 : 0.5
            vad["silence_duration_ms"] = config.pace.silence(coaching: config.isCoaching)
        }
        return [
            "turn_detection": config.usesTapTurns ? NSNull() as Any : vad,
            "noise_reduction": ["type": config.builtInSpeakerActive ? "far_field" : "near_field"]
        ]
    }

    public func flushAutomaticTurnFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        let duration: Int
        if Self.usesSemanticDetection(config.model) {
            switch config.pace { case .quick: duration = 2_200; case .natural: duration = 4_200; case .patient: duration = 8_200 }
        } else {
            duration = config.pace.silence(coaching: config.isCoaching) + 200
        }
        // During long pauses the runtime stops sending as soon as the pending turn commits.
        let frameDuration = config.pace == .patient ? 500 : duration
        let full = audioAppendFrame(pcmBytes: Data(count: inputSampleRate * 2 * frameDuration / 1_000))
        var frames = Array(repeating: full, count: duration / frameDuration)
        let tail = duration % frameDuration
        if tail > 0 { frames.append(audioAppendFrame(pcmBytes: Data(count: inputSampleRate * 2 * tail / 1_000))) }
        return frames
    }

    public func connectFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        var transcription: [String: String] = [
            "model": config.isCoaching
                ? RealtimeVoiceHostPolicy.openAIPracticeTranscriptionModel
                : RealtimeVoiceHostPolicy.openAIChatTranscriptionModel
        ]
        if config.isCoaching,
           let practiceLanguage = config.practiceLanguage,
           let language = Locale(identifier: "en").localizedString(forIdentifier: practiceLanguage) {
            transcription["prompt"] = "This is a spoken \(language) lesson. Transcribe the learner verbatim, including short interruptions, repetitions, grammar mistakes and switches to another language. Preserve the words they actually said."
        }

        var input = Self.inputSettings(for: config)
        input["format"] = ["type": "audio/pcm", "rate": 24_000]
        input["transcription"] = transcription

        var setup: [String: Any] = [
            "type": "realtime",
            "output_modalities": ["audio"],
            "audio": ["input": input]
        ]
        var output: [String: Any] = [:]
        if let voice = config.voiceName { output["voice"] = voice }
        if config.speed != 1 { output["speed"] = min(1.5, max(0.5, config.speed)) }
        if !output.isEmpty { setup["audio"] = ["input": input, "output": output] }
        if let instructions = config.instructions {
            setup["instructions"] = instructions
        }
        if !config.tools.isEmpty {
            setup["tools"] = config.tools.map { tool in
                [
                    "type": "function",
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": tool.parametersObject
                ] as [String: Any]
            }
            setup["tool_choice"] = "auto"
        }

        var frames: [[String: Any]] = [
            ["type": "session.update", "session": setup]
        ]
        for turn in config.history {
            let contentType = turn.role == .assistant ? "output_text" : "input_text"
            frames.append([
                "type": "conversation.item.create",
                "item": [
                    "type": "message",
                    "role": turn.role.rawValue,
                    "content": [["type": contentType, "text": turn.text]]
                ]
            ])
        }
        return frames
    }

    public func postSetupFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        []
    }

    public func greetingFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        guard config.needsInitialGreeting else { return [] }
        return [["type": "response.create"]]
    }

    public func audioAppendFrame(pcmBytes: Data) -> [String: Any] {
        [
            "type": "input_audio_buffer.append",
            "audio": pcmBytes.base64EncodedString()
        ]
    }

    public func manualTurnBeginFrames() -> [[String: Any]] {
        []
    }

    public func manualTurnSubmitFrames(pcmBytes: Data, triggerResponse: Bool) -> [[String: Any]] {
        var frames: [[String: Any]] = []
        let chunkSize = 48_000
        for offset in stride(from: pcmBytes.startIndex, to: pcmBytes.endIndex, by: chunkSize) {
            let chunk = pcmBytes[offset..<min(offset + chunkSize, pcmBytes.endIndex)]
            frames.append([
                "type": "input_audio_buffer.append",
                "audio": chunk.base64EncodedString()
            ])
        }
        frames.append(["type": "input_audio_buffer.commit"])
        if triggerResponse {
            frames.append(["type": "response.create"])
        }
        return frames
    }

    public func manualTurnSubmission(pcmBytes: Data) -> RealtimeManualTurnSubmission {
        RealtimeManualTurnSubmission(
            commitFrames: manualTurnSubmitFrames(pcmBytes: pcmBytes, triggerResponse: false),
            triggerFrames: [["type": "response.create"]]
        )
    }

    public func switchToTapTurnsFrames() -> [[String: Any]] {
        let input: [String: Any] = ["turn_detection": NSNull()]
        return [[
            "type": "session.update",
            "session": ["type": "realtime", "audio": ["input": input]]
        ]]
    }

    public mutating func prepareSwitchToTapTurnsFrames() -> [[String: Any]] {
        pendingTapMode = true
        return switchToTapTurnsFrames()
    }

    public mutating func prepareSwitchToAutomaticTurnsFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        pendingTapMode = false
        return switchToAutomaticTurnsFrames(for: config)
    }

    public func switchToAutomaticTurnsFrames(isCoaching: Bool, builtInSpeakerActive: Bool) -> [[String: Any]] {
        switchToAutomaticTurnsFrames(for: RealtimeSessionConfiguration(
            model: "", isCoaching: isCoaching, builtInSpeakerActive: builtInSpeakerActive
        ))
    }

    public func switchToAutomaticTurnsFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        var automatic = config
        automatic.usesTapTurns = false
        let audioInput = Self.inputSettings(for: automatic)
        return [[
            "type": "session.update",
            "session": ["type": "realtime", "audio": ["input": audioInput]]
        ]]
    }

    public mutating func markExpectingTurnModeUpdate(_ expecting: Bool) {
        pendingTapMode = expecting ? true : nil
    }

    public func cancelResponseFrame(responseID: String, eventID: String) -> [String: Any]? {
        [
            "type": "response.cancel",
            "response_id": responseID,
            "event_id": eventID
        ]
    }

    public func truncateItemFrame(itemID: String, contentIndex: Int, playedMilliseconds: Int) -> [String: Any]? {
        [
            "type": "conversation.item.truncate",
            "item_id": itemID,
            "content_index": contentIndex,
            "audio_end_ms": max(0, playedMilliseconds)
        ]
    }

    public func imageInputFrames(jpegData: Data, caption: String?, triggerResponse: Bool) -> [[String: Any]] {
        guard !jpegData.isEmpty else { return [] }
        var content: [[String: Any]] = [[
            "type": "input_image",
            "image_url": "data:image/jpeg;base64,\(jpegData.base64EncodedString())"
        ]]
        if let trimmed = caption?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            content.append([
                "type": "input_text",
                "text": trimmed
            ])
        }
        var frames: [[String: Any]] = [[
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": content
            ]
        ]]
        if triggerResponse {
            frames.append(["type": "response.create"])
        }
        return frames
    }

    public func toolResultFrames(callID: String, name: String, outputJSON: String) -> [[String: Any]] {
        [
            [
                "type": "conversation.item.create",
                "item": [
                    "type": "function_call_output",
                    "call_id": callID,
                    "output": outputJSON
                ]
            ],
            ["type": "response.create"]
        ]
    }

    public mutating func decodeServerFrame(_ event: [String: Any], rates: PracticeAudioRates?) -> [RealtimeServerEvent] {
        if let error = event["error"] as? [String: Any] {
            let code = error["code"] as? String
            let eventID = error["event_id"] as? String ?? (event["event_id"] as? String)
            let message = EndpointRedactor.redactSecrets(in: (error["message"] as? String) ?? String(localized: "语音服务发生错误"))
            return [.serverError(code: code, eventID: eventID, message: message)]
        }

        let itemID = event["item_id"] as? String
        let responseID = event["response_id"] as? String
        var out: [RealtimeServerEvent] = []

        switch event["type"] as? String {
        case "session.updated":
            out.append(.setupCompleted)
            if let pendingTapMode {
                self.pendingTapMode = nil
                out.append(.turnModeUpdated(usesTapTurns: pendingTapMode))
            }

        case "conversation.item.added", "conversation.item.created":
            if let details = event["item"] as? [String: Any], let id = details["id"] as? String {
                out.append(.itemRegistered(itemID: id))
            }

        case "response.created":
            toolCallsInResponse = 0
            if let response = event["response"] as? [String: Any], let id = response["id"] as? String {
                out.append(.usageMeterStarted(key: id, kind: .practiceVoice))
                out.append(.responseCreated(responseID: id))
            }

        case "response.output_audio.delta":
            if let itemID,
               let delta = event["delta"] as? String,
               let data = Data(base64Encoded: delta),
               data.count >= 2,
               data.count.isMultiple(of: 2) {
                let contentIndex = event["content_index"] as? Int ?? 0
                out.append(.audioDelta(itemID: itemID, responseID: responseID, contentIndex: contentIndex, pcm24kMonoInt16: data))
            }

        case "response.output_audio.done":
            if let itemID {
                out.append(.audioDone(itemID: itemID))
            }

        case "input_audio_buffer.speech_started":
            out.append(.speechStarted(itemID: itemID))

        case "input_audio_buffer.speech_stopped":
            out.append(.speechStopped)

        case "input_audio_buffer.committed":
            out.append(.inputAudioCommitted(itemID: itemID))
            if let itemID {
                out.append(.usageMeterStarted(key: itemID, kind: .practiceTranscription))
            }

        case "conversation.item.input_audio_transcription.failed":
            out.append(.transcriptFailed(itemID: itemID))
            if let itemID {
                out.append(.usageMeterFinished(
                    key: itemID,
                    kind: .practiceTranscription,
                    status: .failed,
                    rawUsageJSON: nil,
                    meter: nil
                ))
            }

        case "response.output_audio_transcript.delta":
            if let itemID, let text = event["delta"] as? String, !text.isEmpty {
                out.append(.transcriptDelta(
                    itemID: itemID,
                    responseID: responseID,
                    role: .assistant,
                    text: text,
                    isFinal: false,
                    replacesExisting: false
                ))
            }

        case "response.output_audio_transcript.done":
            if let itemID, let text = event["transcript"] as? String, !text.isEmpty {
                out.append(.transcriptDelta(
                    itemID: itemID,
                    responseID: responseID,
                    role: .assistant,
                    text: text,
                    isFinal: true,
                    replacesExisting: true
                ))
            }

        case "conversation.item.input_audio_transcription.delta":
            if let itemID, let text = event["delta"] as? String, !text.isEmpty {
                out.append(.transcriptDelta(
                    itemID: itemID,
                    responseID: responseID,
                    role: .user,
                    text: text,
                    isFinal: false,
                    replacesExisting: false
                ))
            }

        case "conversation.item.input_audio_transcription.completed":
            let usageDict = event["usage"] as? [String: Any]
            let usageData = usageDict.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            if let itemID {
                let meter = PracticeMeter(usage: usageDict, kind: .practiceTranscription, rates: rates)
                out.append(.usageMeterFinished(
                    key: itemID,
                    kind: .practiceTranscription,
                    status: .succeeded,
                    rawUsageJSON: usageData,
                    meter: meter
                ))
            }
            if let itemID, let text = event["transcript"] as? String, !text.isEmpty {
                out.append(.transcriptDelta(
                    itemID: itemID,
                    responseID: responseID,
                    role: .user,
                    text: text,
                    isFinal: true,
                    replacesExisting: true
                ))
            }

        case "response.function_call_arguments.done":
            if let name = event["name"] as? String, !name.isEmpty {
                let callID = (event["call_id"] as? String) ?? itemID ?? UUID().uuidString
                let arguments = (event["arguments"] as? String) ?? "{}"
                guard toolCallsInResponse < 16, !callID.isEmpty, callID.utf8.count <= 256,
                      name.utf8.count <= 128, arguments.utf8.count <= 64 * 1024 else {
                    return [.serverError(code: "tool_limit", eventID: nil, message: "Invalid realtime tool call")]
                }
                toolCallsInResponse += 1
                out.append(.toolCall(callID: callID, name: name, argumentsJSON: arguments))
            }

        case "response.done":
            if let response = event["response"] as? [String: Any] {
                let id = response["id"] as? String
                let rawStatus = response["status"] as? String
                let status: RequestStatus = switch rawStatus {
                case "completed": .succeeded
                case "cancelled": .cancelled
                case "failed": .failed
                default: .incomplete
                }
                let usageDict = response["usage"] as? [String: Any]
                let usageData = usageDict.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                let meter = PracticeMeter(usage: usageDict, kind: .practiceVoice, rates: rates)
                var errorMessage: String?
                if rawStatus == "failed" {
                    let details = response["status_details"] as? [String: Any]
                    let err = details?["error"] as? [String: Any]
                    errorMessage = (err?["message"] as? String) ?? String(localized: "语音服务发生错误")
                }
                if let id {
                    out.append(.usageMeterFinished(
                        key: id,
                        kind: .practiceVoice,
                        status: status,
                        rawUsageJSON: usageData,
                        meter: meter
                    ))
                }
                out.append(.responseFinished(responseID: id, errorMessage: errorMessage))
            }

        default:
            break
        }

        return out
    }
}
