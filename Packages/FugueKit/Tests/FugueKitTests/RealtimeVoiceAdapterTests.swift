import Foundation
import Testing
@testable import FugueCore
@testable import FugueLLM

@Suite("RealtimeVoiceAdapter Cross-Platform Protocol Suite")
struct RealtimeVoiceAdapterTests {

    @Test("RealtimeVoiceHostPolicy enforces official HTTPS endpoints and suggests canonical models")
    func hostPolicyAndModelDiscovery() {
        #expect(RealtimeVoiceHostPolicy.backend(protocolType: .openAIResponses, baseURL: "https://api.openai.com/v1") == .openAI)
        #expect(RealtimeVoiceHostPolicy.backend(protocolType: .openAIResponses, baseURL: "https://api.openai.com:443/v1") == .openAI)
        #expect(RealtimeVoiceHostPolicy.backend(protocolType: .openAICompatible, baseURL: "https://api.openai.com/v1") == nil)
        #expect(RealtimeVoiceHostPolicy.backend(protocolType: .openAIResponses, baseURL: "http://api.openai.com/v1") == nil)
        #expect(RealtimeVoiceHostPolicy.backend(protocolType: .openAIResponses, baseURL: "https://api.openai.com:8443/v1") == nil)
        #expect(RealtimeVoiceHostPolicy.backend(protocolType: .openAIResponses, baseURL: "https://proxy.example.com/v1") == nil)

        #expect(RealtimeVoiceHostPolicy.backend(protocolType: .gemini, baseURL: "https://generativelanguage.googleapis.com/v1beta") == .gemini)
        #expect(RealtimeVoiceHostPolicy.backend(protocolType: .gemini, baseURL: "https://proxy.example.com/v1beta") == nil)

        let openAISuggested = RealtimeVoiceHostPolicy.suggestedModelIDs(
            for: .openAI,
            discoveredModelIDs: ["gpt-4.1", "gpt-4o-realtime-preview", "gpt-4o-transcribe", "GPT-REALTIME"]
        )
        #expect(openAISuggested == ["gpt-realtime", "gpt-4o-realtime-preview"])

        let geminiSuggested = RealtimeVoiceHostPolicy.suggestedModelIDs(
            for: .gemini,
            discoveredModelIDs: ["models/gemini-3.8-live", "gemini-3.5-transcribe-live", "gemini-3.5-live-translate-preview", "models/gemini-2.5-flash-native-audio"]
        )
        #expect(geminiSuggested == ["gemini-3.8-live", "gemini-3.8-live-extended-thinking", "gemini-2.5-flash-native-audio"])
    }

    @Test("OpenAIRealtimeVoiceAdapter encodes setup, history, manual turns, and decodes server events")
    func openAIAdapterRoundTrip() throws {
        var adapter = OpenAIRealtimeVoiceAdapter()
        let config = RealtimeSessionConfiguration(
            model: "gpt-realtime",
            instructions: "Coach B1 English.",
            history: [
                RealtimeHistoryTurn(role: .user, text: "Hi there"),
                RealtimeHistoryTurn(role: .assistant, text: "Welcome back!")
            ],
            usesTapTurns: false,
            isCoaching: true,
            isInChat: false,
            practiceLanguage: "en",
            builtInSpeakerActive: true,
            needsInitialGreeting: true
        )

        let req = try adapter.makeWebSocketRequest(
            apiKey: "Bearer sk-test123",
            customHeaders: [CustomHeader(key: "X-Client", value: "Fugue")],
            config: config
        )
        #expect(req.url?.absoluteString == "wss://api.openai.com/v1/realtime?model=gpt-realtime")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test123")
        #expect(req.value(forHTTPHeaderField: "X-Client") == "Fugue")

        let connect = adapter.connectFrames(for: config)
        #expect(connect.count == 3)
        #expect(connect[0]["type"] as? String == "session.update")
        let session = try #require(connect[0]["session"] as? [String: Any])
        #expect(session["instructions"] as? String == "Coach B1 English.")
        let audio = try #require(session["audio"] as? [String: Any])
        let input = try #require(audio["input"] as? [String: Any])
        #expect((input["noise_reduction"] as? [String: String])?["type"] == "far_field")
        let vad = try #require(input["turn_detection"] as? [String: Any])
        #expect(vad["threshold"] as? Double == 0.625)
        #expect(connect[1]["type"] as? String == "conversation.item.create")
        #expect(connect[2]["type"] as? String == "conversation.item.create")

        adapter.markExpectingTurnModeUpdate(true)
        let setupEvents = adapter.decodeServerFrame(["type": "session.updated"], rates: nil)
        #expect(setupEvents == [.setupCompleted, .turnModeUpdated(usesTapTurns: true)])

        let manualFrames = adapter.manualTurnSubmitFrames(pcmBytes: Data(repeating: 7, count: 60_000), triggerResponse: true)
        #expect(manualFrames.map { $0["type"] as? String } == [
            "input_audio_buffer.append",
            "input_audio_buffer.append",
            "input_audio_buffer.commit",
            "response.create"
        ])

        let rates = PracticeAudioRates(input: 10, output: 20, cachedInput: 2)
        let doneEvents = adapter.decodeServerFrame([
            "type": "response.done",
            "response": [
                "id": "resp_1",
                "status": "completed",
                "usage": [
                    "input_tokens": 50,
                    "output_tokens": 30,
                    "input_token_details": ["audio_tokens": 40, "cached_tokens": 10, "cached_tokens_details": ["audio_tokens": 10]],
                    "output_token_details": ["audio_tokens": 25]
                ]
            ]
        ], rates: rates)

        guard case .responseFinished(let responseID, let status, _, let meter, let errorMessage) = doneEvents.first else {
            Issue.record("Expected responseFinished")
            return
        }
        #expect(responseID == "resp_1")
        #expect(status == .succeeded)
        #expect(errorMessage == nil)
        #expect(meter?.audioInput == 40)
        #expect(meter?.audioOutput == 25)
    }

    @Test("GeminiLiveVoiceAdapter encodes historyConfig, push-to-talk, greeting, and decodes transcripts + audio usage")
    func geminiLiveAdapterRoundTrip() throws {
        var adapter = GeminiLiveVoiceAdapter()
        let config = RealtimeSessionConfiguration(
            model: "gemini-3.8-live",
            instructions: "Speak Japanese at CEFR B1.",
            history: [
                RealtimeHistoryTurn(role: .user, text: "こんにちは"),
                RealtimeHistoryTurn(role: .assistant, text: "いらっしゃいませ！何になさいますか？")
            ],
            usesTapTurns: true,
            isCoaching: true,
            isInChat: false,
            practiceLanguage: "ja",
            builtInSpeakerActive: false,
            needsInitialGreeting: true
        )

        let req = try adapter.makeWebSocketRequest(apiKey: "AIzaSySyntheticKey", customHeaders: [], config: config)
        #expect(req.url?.host == "generativelanguage.googleapis.com")
        #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaSySyntheticKey")

        let connect = adapter.connectFrames(for: config)
        #expect(connect.count == 1)
        let setup = try #require(connect[0]["setup"] as? [String: Any])
        #expect(setup["model"] as? String == "models/gemini-3.8-live")
        #expect((setup["historyConfig"] as? [String: Bool])?["initialHistoryInClientContent"] == true)
        let rtConfig = try #require(setup["realtimeInputConfig"] as? [String: Any])
        #expect((rtConfig["automaticActivityDetection"] as? [String: Bool])?["disabled"] == true)
        let sysInst = try #require(setup["systemInstruction"] as? [String: Any])
        #expect(((sysInst["parts"] as? [[String: String]])?.first)?["text"] == "Speak Japanese at CEFR B1.")

        let postSetup = adapter.postSetupFrames(for: config)
        #expect(postSetup.count == 1)
        let clientContent = try #require(postSetup[0]["clientContent"] as? [String: Any])
        #expect(clientContent["turnComplete"] as? Bool == true)
        let seededTurns = try #require(clientContent["turns"] as? [[String: Any]])
        #expect(seededTurns.count == 2)
        #expect(seededTurns[1]["role"] as? String == "model")

        let greeting = adapter.greetingFrames(for: config)
        #expect(greeting.count == 1)

        let submitFrames = adapter.manualTurnSubmitFrames(pcmBytes: Data(repeating: 1, count: 40_000), triggerResponse: true)
        #expect(submitFrames.count == 4) // activityStart + 2 audio chunks (32k + 8k) + activityEnd
        #expect((submitFrames.first?["realtimeInput"] as? [String: Any])?["activityStart"] != nil)
        #expect((submitFrames.last?["realtimeInput"] as? [String: Any])?["activityEnd"] != nil)

        // Decode streaming user -> model -> extended-thinking IN_PROGRESS -> IDLE turnComplete + usageMetadata
        let e1 = adapter.decodeServerFrame(["setupComplete": [:] as [String: Any]], rates: nil)
        #expect(e1 == [.setupCompleted])

        let pcmSample = Data(repeating: 2, count: 480).base64EncodedString()
        let e2 = adapter.decodeServerFrame([
            "serverContent": [
                "inputTranscription": ["text": "ホットコーヒーをください"]
            ]
        ], rates: nil)
        #expect(e2.contains {
            if case .transcriptDelta(_, .user, "ホットコーヒーをください", false) = $0 { return true }
            return false
        })

        let e3 = adapter.decodeServerFrame([
            "serverContent": [
                "outputTranscription": ["text": "かしこまりました。"],
                "modelTurn": [
                    "parts": [[
                        "inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcmSample]
                    ]]
                ],
                "turnComplete": true,
                "interactionStatus": "IN_PROGRESS"
            ]
        ], rates: nil)
        // User turn finalized when model turn starts, but model turn stays open while IN_PROGRESS
        #expect(e3.contains {
            if case .transcriptFinalized(_, .user) = $0 { return true }
            return false
        })
        #expect(!e3.contains {
            if case .geminiTurnCompleted = $0 { return true }
            return false
        })

        let rates = PracticeAudioRates(input: 5, output: 15, cachedInput: 1)
        let e4 = adapter.decodeServerFrame([
            "usageMetadata": [
                "promptTokenCount": 120,
                "responseTokenCount": 80,
                "thoughtsTokenCount": 20,
                "promptTokensDetails": [["modality": "AUDIO", "tokenCount": 90]],
                "responseTokensDetails": [["modality": "AUDIO", "tokenCount": 70]]
            ],
            "serverContent": [
                "turnComplete": true,
                "interactionStatus": "IDLE"
            ]
        ], rates: rates)

        #expect(e4.contains(.geminiTurnCompleted(status: .succeeded)))
        let usageEvent = e4.compactMap { event -> PracticeMeter? in
            if case .geminiUsageUpdated(let meter) = event { return meter }
            return nil
        }.first
        #expect(usageEvent?.input == 120)
        #expect(usageEvent?.output == 100)
        #expect(usageEvent?.audioInput == 90)
        #expect(usageEvent?.audioOutput == 70)
    }
}
