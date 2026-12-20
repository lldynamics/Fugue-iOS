import Foundation
import FugueCore

public struct GeminiLiveVoiceAdapter: RealtimeVoiceProtocolAdapter {
    public let backend: RealtimeVoiceBackend = .gemini
    public let inputSampleRate: Int = 16_000
    public let outputSampleRate: Int = 24_000
    public let supportsInPlaceTurnModeSwitch: Bool = false
    public let suppressesInterimUserTranscriptsInCoaching: Bool = false

    private let connectionID = UUID().uuidString
    private var nextTurnSequence: Int = 0
    private var activeUserItemID: String?
    private var activeModelItemID: String?

    public init() {}

    public func makeWebSocketRequest(
        apiKey: String,
        customHeaders: [CustomHeader],
        config: RealtimeSessionConfiguration
    ) throws -> URLRequest {
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw LLMError.unavailableModel }
        guard let url = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent") else {
            throw LLMError.unavailableModel
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        let cleanKey = EndpointRedactor.sanitizedAPIKey(apiKey)
        guard !cleanKey.isEmpty else { throw LLMError.unavailableModel }
        request.setValue(cleanKey, forHTTPHeaderField: "x-goog-api-key")
        LLMHTTPPolicy.applyCustomHeaders(customHeaders, to: &request)
        return request
    }

    public func connectFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        let rawModel = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let resourceName = rawModel.hasPrefix("models/") ? rawModel : "models/" + rawModel

        var setup: [String: Any] = [
            "model": resourceName,
            "generationConfig": ["responseModalities": ["AUDIO"]],
            "inputAudioTranscription": [:] as [String: Any],
            "outputAudioTranscription": [:] as [String: Any]
        ]

        if let voice = config.voiceName {
            setup["generationConfig"] = [
                "responseModalities": ["AUDIO"],
                "speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]]
            ] as [String: Any]
        }

        if let instructions = config.instructions?.trimmingCharacters(in: .whitespacesAndNewlines),
           !instructions.isEmpty {
            setup["systemInstruction"] = [
                "parts": [["text": instructions]]
            ]
        }

        if config.usesTapTurns {
            setup["realtimeInputConfig"] = [
                "automaticActivityDetection": ["disabled": true]
            ]
        } else {
            setup["realtimeInputConfig"] = [
                "automaticActivityDetection": [
                    "startOfSpeechSensitivity": "START_SENSITIVITY_LOW",
                    "endOfSpeechSensitivity": "END_SENSITIVITY_LOW",
                    "silenceDurationMs": config.pace.silence(coaching: config.isCoaching)
                ]
            ]
        }

        if !config.history.isEmpty {
            setup["historyConfig"] = [
                "initialHistoryInClientContent": true
            ]
        }

        if !config.tools.isEmpty {
            let isGemini38 = rawModel.lowercased().contains("3.8")
            let declarations: [[String: Any]] = config.tools.map { tool in
                var decl: [String: Any] = [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": tool.parametersObject
                ]
                if isGemini38 {
                    decl["behavior"] = "NON_BLOCKING"
                }
                return decl
            }
            setup["tools"] = [[
                "functionDeclarations": declarations
            ]]
        }

        return [["setup": setup]]
    }

    public func postSetupFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        guard !config.history.isEmpty else { return [] }
        let turns: [[String: Any]] = config.history.compactMap { turn in
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let role = turn.role == .assistant ? "model" : "user"
            return [
                "role": role,
                "parts": [["text": text]]
            ]
        }
        guard !turns.isEmpty else { return [] }
        return [[
            "clientContent": [
                "turns": turns,
                "turnComplete": true
            ]
        ]]
    }

    public func greetingFrames(for config: RealtimeSessionConfiguration) -> [[String: Any]] {
        guard config.needsInitialGreeting else { return [] }
        return [[
            "clientContent": [
                "turns": [[
                    "role": "user",
                    "parts": [["text": "Start the roleplay in character with your opening line now."]]
                ]],
                "turnComplete": true
            ]
        ]]
    }

    public func audioAppendFrame(pcmBytes: Data) -> [String: Any] {
        [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcmBytes.base64EncodedString()
                ]
            ]
        ]
    }

    public func manualTurnBeginFrames() -> [[String: Any]] {
        []
    }

    public func manualTurnSubmitFrames(pcmBytes: Data, triggerResponse: Bool) -> [[String: Any]] {
        guard triggerResponse else { return [] }
        var frames: [[String: Any]] = [
            ["realtimeInput": ["activityStart": [:] as [String: Any]]]
        ]
        // 32,000 bytes = 1 second of 16kHz 16-bit mono PCM.
        let chunkSize = 32_000
        for offset in stride(from: pcmBytes.startIndex, to: pcmBytes.endIndex, by: chunkSize) {
            let chunk = pcmBytes[offset..<min(offset + chunkSize, pcmBytes.endIndex)]
            frames.append(audioAppendFrame(pcmBytes: Data(chunk)))
        }
        frames.append(["realtimeInput": ["activityEnd": [:] as [String: Any]]])
        return frames
    }

    public func switchToTapTurnsFrames() -> [[String: Any]] {
        []
    }

    public func cancelResponseFrame(responseID: String, eventID: String) -> [String: Any]? {
        nil
    }

    public func truncateItemFrame(itemID: String, contentIndex: Int, playedMilliseconds: Int) -> [String: Any]? {
        nil
    }

    public func imageInputFrames(jpegData: Data, caption: String?, triggerResponse: Bool) -> [[String: Any]] {
        guard !jpegData.isEmpty else { return [] }
        var frames: [[String: Any]] = [[
            "realtimeInput": [
                "video": [
                    "mimeType": "image/jpeg",
                    "data": jpegData.base64EncodedString()
                ]
            ]
        ]]
        let trimmedCaption = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if triggerResponse {
            let promptText = trimmedCaption.isEmpty
                ? "I just shared an image frame. Please inspect it and respond briefly."
                : trimmedCaption
            frames.append([
                "clientContent": [
                    "turns": [[
                        "role": "user",
                        "parts": [["text": promptText]]
                    ]],
                    "turnComplete": true
                ]
            ])
        } else if !trimmedCaption.isEmpty {
            frames.append([
                "realtimeInput": [
                    "text": trimmedCaption
                ]
            ])
        }
        return frames
    }

    public func toolResultFrames(callID: String, name: String, outputJSON: String) -> [[String: Any]] {
        let responsePayload: [String: Any]
        if let data = outputJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            responsePayload = parsed
        } else {
            responsePayload = ["result": outputJSON]
        }
        return [[
            "toolResponse": [
                "functionResponses": [[
                    "id": callID,
                    "name": name,
                    "response": responsePayload
                ]]
            ]
        ]]
    }

    private mutating func ensureUserItemID(out: inout [RealtimeServerEvent]) -> String {
        if let existing = activeUserItemID { return existing }
        nextTurnSequence += 1
        let id = "gemini-user-\(connectionID)-\(nextTurnSequence)"
        activeUserItemID = id
        out.append(.itemRegistered(itemID: id))
        return id
    }

    private mutating func ensureModelItemID(out: inout [RealtimeServerEvent]) -> String {
        if let userID = activeUserItemID {
            out.append(.transcriptFinalized(itemID: userID, role: .user))
            activeUserItemID = nil
        }
        if let existing = activeModelItemID { return existing }
        nextTurnSequence += 1
        let id = "gemini-model-\(connectionID)-\(nextTurnSequence)"
        activeModelItemID = id
        out.append(.itemRegistered(itemID: id))
        out.append(.responseCreated(responseID: id))
        return id
    }

    public mutating func decodeServerFrame(_ event: [String: Any], rates: PracticeAudioRates?) -> [RealtimeServerEvent] {
        if let error = event["error"] as? [String: Any] {
            let code = (error["status"] as? String) ?? (error["code"] as? Int).map(String.init)
            let message = EndpointRedactor.redactSecrets(in: (error["message"] as? String) ?? String(localized: "语音服务发生错误"))
            return [.serverError(code: code, eventID: nil, message: message)]
        }

        var out: [RealtimeServerEvent] = []

        if event["setupComplete"] != nil {
            out.append(.setupCompleted)
        }

        // A mixed frame opens the next turn before its usage is attributed. A
        // usage-only frame still corrects the most recently completed turn.
        let serverContent = event["serverContent"] as? [String: Any]
        if let content = serverContent,
           content["modelTurn"] != nil || content["inputTranscription"] != nil || content["outputTranscription"] != nil {
            out.append(.geminiTurnActivityStarted)
        }
        if let usageMeta = event["usageMetadata"] as? [String: Any],
           let meter = Self.parseGeminiMeter(usageMeta, rates: rates) {
            out.append(.geminiUsageUpdated(meter: meter))
        }

        if let voiceActivity = event["voiceActivity"] as? [String: Any],
           let activityType = voiceActivity["voiceActivityType"] as? String {
            if activityType == "ACTIVITY_START" {
                let id = ensureUserItemID(out: &out)
                out.append(.speechStarted(itemID: id))
            } else if activityType == "ACTIVITY_END" {
                out.append(.speechStopped)
            }
        }

        if let toolCall = event["toolCall"] as? [String: Any],
           let functionCalls = toolCall["functionCalls"] as? [[String: Any]] {
            guard functionCalls.count <= 16 else {
                return [.serverError(code: "tool_limit", eventID: nil, message: "Too many realtime tool calls")]
            }
            for call in functionCalls {
                guard let name = call["name"] as? String, !name.isEmpty else { continue }
                let callID = (call["id"] as? String) ?? UUID().uuidString
                let argsJSON: String
                if let args = call["args"],
                   JSONSerialization.isValidJSONObject(args),
                   let data = try? JSONSerialization.data(withJSONObject: args),
                   let str = String(data: data, encoding: .utf8) {
                    argsJSON = str
                } else {
                    argsJSON = "{}"
                }
                guard !callID.isEmpty, callID.utf8.count <= 256, name.utf8.count <= 128,
                      argsJSON.utf8.count <= 64 * 1024 else {
                    return [.serverError(code: "tool_limit", eventID: nil, message: "Invalid realtime tool call")]
                }
                out.append(.toolCall(callID: callID, name: name, argumentsJSON: argsJSON))
            }
        }

        if let cancellation = event["toolCallCancellation"] as? [String: Any],
           let ids = cancellation["ids"] as? [String],
           !ids.isEmpty {
            out.append(.toolCallCancelled(callIDs: ids))
        }

        guard let content = serverContent else { return out }

        if let inputTrans = content["inputTranscription"] as? [String: Any] {
            if let text = inputTrans["text"] as? String, !text.isEmpty {
                let userID = ensureUserItemID(out: &out)
                out.append(.transcriptDelta(
                    itemID: userID,
                    responseID: nil,
                    role: .user,
                    text: text,
                    isFinal: false,
                    replacesExisting: false
                ))
            }
            if inputTrans["finished"] as? Bool == true, let userID = activeUserItemID {
                out.append(.transcriptFinalized(itemID: userID, role: .user))
                activeUserItemID = nil
            }
        }

        if let outputTrans = content["outputTranscription"] as? [String: Any],
           let text = outputTrans["text"] as? String,
           !text.isEmpty {
            let modelID = ensureModelItemID(out: &out)
            out.append(.transcriptDelta(
                itemID: modelID,
                responseID: modelID,
                role: .assistant,
                text: text,
                isFinal: false,
                replacesExisting: false
            ))
        }

        if let turn = content["modelTurn"] as? [String: Any],
           let parts = turn["parts"] as? [[String: Any]] {
            for part in parts {
                guard let blob = part["inlineData"] as? [String: Any],
                      let mime = blob["mimeType"] as? String,
                      mime.lowercased().hasPrefix("audio/pcm"),
                      let base64 = blob["data"] as? String,
                      let data = Data(base64Encoded: base64),
                      data.count >= 2,
                      data.count.isMultiple(of: 2) else {
                    continue
                }
                let modelID = ensureModelItemID(out: &out)
                out.append(.audioDelta(itemID: modelID, responseID: modelID, contentIndex: 0, pcm24kMonoInt16: data))
            }
        }

        if (content["generationComplete"] as? Bool) == true, let modelID = activeModelItemID {
            out.append(.audioDone(itemID: modelID))
        }

        let wasInterrupted = (content["interrupted"] as? Bool) == true
        if wasInterrupted {
            let interruptedID = activeModelItemID
            out.append(.interrupted(itemID: interruptedID))
            activeModelItemID = nil
            out.append(.geminiTurnCompleted(status: .cancelled))
        }

        let interactionStatus = content["interactionStatus"] as? String
        let turnComplete = (content["turnComplete"] as? Bool) == true
        let turnFullyIdle = turnComplete && (interactionStatus == nil || interactionStatus == "IDLE" || interactionStatus == "INTERACTION_STATUS_UNSPECIFIED")

        if turnFullyIdle {
            if let userID = activeUserItemID {
                out.append(.transcriptFinalized(itemID: userID, role: .user))
                activeUserItemID = nil
            }
            if let modelID = activeModelItemID {
                out.append(.audioDone(itemID: modelID))
                out.append(.transcriptFinalized(itemID: modelID, role: .assistant))
                activeModelItemID = nil
                if !wasInterrupted {
                    out.append(.geminiTurnCompleted(status: .succeeded))
                }
            } else if !wasInterrupted {
                out.append(.geminiTurnCompleted(status: .succeeded))
            }
        }

        return out
    }

    public static func parseGeminiMeter(_ usageMeta: [String: Any], rates: PracticeAudioRates?) -> PracticeMeter? {
        let prompt = LLMUsage.combined(
            usageMeta["promptTokenCount"] as? Int,
            usageMeta["toolUsePromptTokenCount"] as? Int
        )
        let candidates = LLMUsage.combined(
            (usageMeta["responseTokenCount"] as? Int) ?? (usageMeta["candidatesTokenCount"] as? Int),
            usageMeta["thoughtsTokenCount"] as? Int
        )
        let cached = LLMUsage.valid(usageMeta["cachedContentTokenCount"] as? Int)
        guard prompt != nil || candidates != nil else { return nil }

        func audioTokenCount(in details: Any?) -> Int? {
            guard let list = details as? [[String: Any]], !list.isEmpty else { return nil }
            var sum = 0
            var sawModality = false
            for entry in list {
                guard let rawModality = entry["modality"] as? String else { continue }
                sawModality = true
                if rawModality.uppercased() == "AUDIO", let count = LLMUsage.valid(entry["tokenCount"] as? Int) {
                    sum = LLMUsage.saturatedSum(sum, count)
                }
            }
            return sawModality ? LLMUsage.valid(sum) : nil
        }

        let audioIn = audioTokenCount(in: usageMeta["promptTokensDetails"]) ?? prompt
        let audioOut = audioTokenCount(in: usageMeta["responseTokensDetails"] ?? usageMeta["candidatesTokensDetails"]) ?? candidates
        let cachedAudio = audioTokenCount(in: usageMeta["cacheTokensDetails"]) ?? cached

        return PracticeMeter(
            input: prompt,
            output: candidates,
            audioInput: audioIn.map { min($0, prompt ?? $0) },
            audioOutput: audioOut.map { min($0, candidates ?? $0) },
            cached: cached,
            cachedAudio: cachedAudio.map { min($0, min(cached ?? $0, audioIn ?? $0)) },
            rates: rates
        )
    }
}
