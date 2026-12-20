import Foundation
import Testing
@testable import FugueCore
@testable import FugueLLM

@Suite("Realtime Voice Multimodal & Tool Protocol")
struct RealtimeVoiceAdapterTests {
    @Test("Pace, provider voices and typed turns use the live session protocol")
    func personalizedVoice() throws {
        var config = RealtimeSessionConfiguration(model: "gpt-realtime")
        config.voiceName = "marin"
        config.speed = 0.85
        config.pace = .patient
        let open = OpenAIRealtimeVoiceAdapter()
        let session = try #require(open.connectFrames(for: config).first?["session"] as? [String: Any])
        let audio = try #require(session["audio"] as? [String: [String: Any]])
        #expect(audio["output"]?["voice"] as? String == "marin")
        #expect(audio["output"]?["speed"] as? Double == 0.85)
        #expect((audio["input"]?["turn_detection"] as? [String: Any])?["eagerness"] as? String == "low")
        #expect(open.textInputFrames("hi").compactMap { $0["type"] as? String } == ["conversation.item.create", "response.create"])
        #expect(open.textInputFrames("  ").isEmpty)
        config.voiceName = "Kore"
        config.pace = .quick
        let gemini = GeminiLiveVoiceAdapter()
        let setup = try #require(gemini.connectFrames(for: config).first?["setup"] as? [String: Any])
        let generation = try #require(setup["generationConfig"] as? [String: Any])
        let speech = generation["speechConfig"] as? [String: [String: [String: String]]]
        #expect(speech?["voiceConfig"]?["prebuiltVoiceConfig"]?["voiceName"] == "Kore")
        let input = setup["realtimeInputConfig"] as? [String: [String: Any]]
        #expect(input?["automaticActivityDetection"]?["silenceDurationMs"] as? Int == 600)
        #expect((gemini.textInputFrames("hi").first?["realtimeInput"] as? [String: String])?["text"] == "hi")
    }

    private let sampleTool = LLMToolDefinition(
        name: "search_documents",
        description: "Search bound local documents",
        parametersSchemaJSON: #"{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}"#
    )

    @Test("Realtime adapters reject oversized arguments, identifiers and batches")
    func boundedToolCalls() {
        var openAI = OpenAIRealtimeVoiceAdapter()
        var gemini = GeminiLiveVoiceAdapter()
        func rejected(_ events: [RealtimeServerEvent]) -> Bool {
            if case .serverError(let code, _, _) = events.first { return code == "tool_limit" }
            return false
        }
        let call = ["type": "response.function_call_arguments.done", "name": "echo", "call_id": "t"]
        #expect(rejected(openAI.decodeServerFrame(call.merging(["arguments": String(repeating: "字", count: 22000)]) { $1 }, rates: nil)))
        #expect(rejected(openAI.decodeServerFrame(call.merging(["call_id": String(repeating: "x", count: 257)]) { $1 }, rates: nil)))
        for i in 0..<16 {
            #expect(!rejected(openAI.decodeServerFrame(call.merging(["call_id": "id-\(i)"]) { $1 }, rates: nil)))
        }
        #expect(rejected(openAI.decodeServerFrame(call, rates: nil)))
        let batch = Array(repeating: ["name": "echo", "id": "t"], count: 17)
        #expect(rejected(gemini.decodeServerFrame(["toolCall": ["functionCalls": batch]], rates: nil)))
    }

    @Test("OpenAI Realtime encodes tools, image frames, and decodes/responds to function calls")
    func openAIRealtimeToolsAndVision() {
        var adapter = OpenAIRealtimeVoiceAdapter()
        let config = RealtimeSessionConfiguration(
            model: "gpt-realtime",
            instructions: "Be concise",
            tools: [sampleTool]
        )

        let connect = adapter.connectFrames(for: config)
        #expect(connect.count == 1)
        let session = connect[0]["session"] as? [String: Any]
        let tools = session?["tools"] as? [[String: Any]]
        #expect(tools?.count == 1)
        #expect(tools?.first?["name"] as? String == "search_documents")
        #expect(session?["tool_choice"] as? String == "auto")

        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let imgFrames = adapter.imageInputFrames(jpegData: jpeg, caption: "Explain this chart", triggerResponse: true)
        #expect(imgFrames.count == 2)
        #expect(imgFrames[0]["type"] as? String == "conversation.item.create")
        let item = imgFrames[0]["item"] as? [String: Any]
        let content = item?["content"] as? [[String: Any]]
        #expect(content?.count == 2)
        #expect((content?[0]["image_url"] as? String)?.hasPrefix("data:image/jpeg;base64,") == true)
        #expect(content?[1]["text"] as? String == "Explain this chart")
        #expect(imgFrames[1]["type"] as? String == "response.create")

        let decoded = adapter.decodeServerFrame([
            "type": "response.function_call_arguments.done",
            "call_id": "call_123",
            "name": "search_documents",
            "arguments": #"{"query":"dark forest"}"#
        ], rates: nil)
        #expect(decoded == [.toolCall(callID: "call_123", name: "search_documents", argumentsJSON: #"{"query":"dark forest"}"#)])

        let replyFrames = adapter.toolResultFrames(callID: "call_123", name: "search_documents", outputJSON: #"{"hits":["Chapter 4"]}"#)
        #expect(replyFrames.count == 2)
        let replyItem = replyFrames[0]["item"] as? [String: Any]
        #expect(replyItem?["type"] as? String == "function_call_output")
        #expect(replyItem?["call_id"] as? String == "call_123")
        #expect(replyFrames[1]["type"] as? String == "response.create")
    }

    @Test("An empty final Gemini transcript frame completes the previous utterance only once")
    func emptyFinalUserTranscription() throws {
        var adapter = GeminiLiveVoiceAdapter()
        let partial = adapter.decodeServerFrame(["serverContent": ["inputTranscription": ["text": "hello"]]], rates: nil)
        let id = try #require(partial.compactMap { event -> String? in
            if case .transcriptDelta(let item, _, .user, _, _, _) = event { return item }
            return nil
        }.first)
        let end = ["serverContent": ["inputTranscription": ["text": "", "finished": true]]]
        #expect(adapter.decodeServerFrame(end, rates: nil).contains(.transcriptFinalized(itemID: id, role: .user)))
        #expect(!adapter.decodeServerFrame(end, rates: nil).contains(.transcriptFinalized(itemID: id, role: .user)))
    }

    @Test("Gemini Live encodes NON_BLOCKING tools for 3.8, realtimeInput.video, and toolCall/toolResponse")
    func geminiLiveToolsAndVision() {
        var adapter = GeminiLiveVoiceAdapter()
        let config = RealtimeSessionConfiguration(
            model: "gemini-3.8-live",
            instructions: "Be helpful",
            tools: [sampleTool]
        )

        let connect = adapter.connectFrames(for: config)
        let setup = connect.first?["setup"] as? [String: Any]
        let toolBlocks = setup?["tools"] as? [[String: Any]]
        let decls = toolBlocks?.first?["functionDeclarations"] as? [[String: Any]]
        #expect(decls?.count == 1)
        #expect(decls?.first?["name"] as? String == "search_documents")
        #expect(decls?.first?["behavior"] as? String == "NON_BLOCKING")

        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let imgFrames = adapter.imageInputFrames(jpegData: jpeg, caption: "What page is this?", triggerResponse: true)
        #expect(imgFrames.count == 2)
        let realtimeInput = imgFrames[0]["realtimeInput"] as? [String: Any]
        let video = realtimeInput?["video"] as? [String: Any]
        #expect(video?["mimeType"] as? String == "image/jpeg")
        #expect(video?["data"] as? String == jpeg.base64EncodedString())
        #expect(imgFrames[1]["clientContent"] != nil)

        let decoded = adapter.decodeServerFrame([
            "toolCall": [
                "functionCalls": [[
                    "id": "fc-77",
                    "name": "search_documents",
                    "args": ["query": "entropy"]
                ]]
            ]
        ], rates: nil)
        #expect(decoded.count == 1)
        if case .toolCall(let callID, let name, let argsJSON) = decoded[0] {
            #expect(callID == "fc-77")
            #expect(name == "search_documents")
            #expect(argsJSON.contains("entropy"))
        } else {
            Issue.record("Expected .toolCall event")
        }

        let cancelled = adapter.decodeServerFrame([
            "toolCallCancellation": ["ids": ["fc-77"]]
        ], rates: nil)
        #expect(cancelled == [.toolCallCancelled(callIDs: ["fc-77"])])

        let replyFrames = adapter.toolResultFrames(callID: "fc-77", name: "search_documents", outputJSON: #"{"passages":["p1"]}"#)
        #expect(replyFrames.count == 1)
        let toolResp = replyFrames[0]["toolResponse"] as? [String: Any]
        let responses = toolResp?["functionResponses"] as? [[String: Any]]
        #expect(responses?.first?["id"] as? String == "fc-77")
        #expect(responses?.first?["name"] as? String == "search_documents")
        let responseBody = responses?.first?["response"] as? [String: Any]
        #expect((responseBody?["passages"] as? [String]) == ["p1"])
    }

    @Test("Automatic voice turns allow sentence pauses on both backends and preserve deliberate barge-in")
    func automaticTurnDetection() throws {
        let openAI = OpenAIRealtimeVoiceAdapter()
        let gemini = GeminiLiveVoiceAdapter()
        func openAIInput(_ frames: [[String: Any]]) throws -> [String: Any] {
            let session = try #require(frames.first?["session"] as? [String: Any])
            let audio = try #require(session["audio"] as? [String: Any])
            return try #require(audio["input"] as? [String: Any])
        }
        for coaching in [false, true] {
            let pause = coaching ? 1_200 : 1_000
            for speaker in [false, true] {
                for model in ["gpt-realtime", "gpt-realtime-mini-2025-10-06", "gpt-4o-realtime-preview", "custom"] {
                    var config = RealtimeSessionConfiguration(model: model, isCoaching: coaching,
                                                              isInChat: !coaching, builtInSpeakerActive: speaker)
                    let connected = try openAIInput(openAI.connectFrames(for: config))
                    config.usesTapTurns = true
                    let manual = try openAIInput(openAI.connectFrames(for: config))
                    #expect(manual["turn_detection"] is NSNull)
                    let switched = try openAIInput(openAI.switchToAutomaticTurnsFrames(for: config))
                    for input in [connected, switched] {
                        let vad = try #require(input["turn_detection"] as? [String: Any])
                        #expect(vad["interrupt_response"] as? Bool == true)
                        #expect(vad["create_response"] as? Bool == true)
                        if model.hasPrefix("gpt-realtime") {
                            #expect(vad["type"] as? String == "semantic_vad")
                            #expect(vad["eagerness"] as? String == "medium")
                            #expect(vad["threshold"] == nil)
                            #expect(vad["silence_duration_ms"] == nil)
                        } else {
                            #expect(vad["type"] as? String == "server_vad")
                            #expect(vad["silence_duration_ms"] as? Int == pause)
                            #expect(vad["threshold"] as? Double == (speaker ? 0.625 : 0.5))
                        }
                        #expect((input["noise_reduction"] as? [String: String])?["type"] == (speaker ? "far_field" : "near_field"))
                    }
                }
            }
            for tap in [false, true] {
                let config = RealtimeSessionConfiguration(model: "gemini-3.8-live", usesTapTurns: tap, isCoaching: coaching)
                let setup = try #require(gemini.connectFrames(for: config).first?["setup"] as? [String: Any])
                let input = try #require(setup["realtimeInputConfig"] as? [String: Any])
                let detection = try #require(input["automaticActivityDetection"] as? [String: Any])
                if tap {
                    #expect(detection["disabled"] as? Bool == true)
                } else {
                    #expect(detection["startOfSpeechSensitivity"] as? String == "START_SENSITIVITY_LOW")
                    #expect(detection["endOfSpeechSensitivity"] as? String == "END_SENSITIVITY_LOW")
                    #expect(detection["silenceDurationMs"] as? Int == pause)
                }
            }
        }
        var patient = RealtimeSessionConfiguration(model: "gpt-realtime")
        patient.pace = .patient
        let packets = try openAI.flushAutomaticTurnFrames(for: patient).map { frame in
            try #require(Data(base64Encoded: frame["audio"] as? String ?? "")).count
        }
        #expect(packets.allSatisfy { $0 <= openAI.inputSampleRate })
        #expect(packets.reduce(0, +) == openAI.inputSampleRate * 2 * 8200 / 1000)
        let flush = try #require(openAI.flushAutomaticTurnFrames(for: .init(model: "gpt-realtime")).first?["audio"] as? String)
        #expect((Data(base64Encoded: flush)?.count ?? 0) > openAI.inputSampleRate * 2 * 4)
        let frame = try #require(gemini.flushAutomaticTurnFrames().first?["realtimeInput"] as? [String: Any])
        let audio = try #require(frame["audio"] as? [String: String])
        #expect((Data(base64Encoded: audio["data"] ?? "")?.count ?? 0) > gemini.inputSampleRate * 2 * 1_200 / 1_000)
    }

    @Test("OpenAI adapter encapsulates turn mode switch, manual submission split, usage metering, and replace semantics")
    func openAITurnModeAndUsageProtocolEncapsulation() {
        var adapter = OpenAIRealtimeVoiceAdapter()
        #expect(adapter.suppressesInterimUserTranscriptsInCoaching)

        let tapFrames = adapter.prepareSwitchToTapTurnsFrames()
        #expect(tapFrames.count == 1)
        #expect((tapFrames[0]["session"] as? [String: Any])?["type"] as? String == "realtime")
        let ackEvents = adapter.decodeServerFrame(["type": "session.updated"], rates: nil)
        #expect(ackEvents == [.setupCompleted, .turnModeUpdated(usesTapTurns: true)])

        _ = adapter.prepareSwitchToAutomaticTurnsFrames(for: .init(model: "gpt-realtime"))
        #expect(adapter.decodeServerFrame(["type": "session.updated"], rates: nil) == [.setupCompleted, .turnModeUpdated(usesTapTurns: false)])
        #expect(adapter.decodeServerFrame(["type": "session.updated"], rates: nil) == [.setupCompleted])
        let autoFrames = adapter.switchToAutomaticTurnsFrames(isCoaching: true, builtInSpeakerActive: true)
        #expect(autoFrames.count == 1)
        let session = autoFrames[0]["session"] as? [String: Any]
        let audio = session?["audio"] as? [String: Any]
        let input = audio?["input"] as? [String: Any]
        let vad = input?["turn_detection"] as? [String: Any]
        #expect(vad?["type"] as? String == "server_vad")
        #expect(vad?["silence_duration_ms"] as? Int == 1_200)
        #expect(vad?["threshold"] as? Double == 0.625)
        #expect((input?["noise_reduction"] as? [String: Any])?["type"] as? String == "far_field")

        let submission = adapter.manualTurnSubmission(pcmBytes: Data(repeating: 1, count: 1_000))
        #expect(submission.commitFrames.count == 2)
        #expect(submission.commitFrames.last?["type"] as? String == "input_audio_buffer.commit")
        #expect(submission.triggerFrames.count == 1)
        #expect(submission.triggerFrames.first?["type"] as? String == "response.create")

        let created = adapter.decodeServerFrame([
            "type": "response.created",
            "response": ["id": "resp-42"]
        ], rates: nil)
        #expect(created == [.usageMeterStarted(key: "resp-42", kind: .practiceVoice), .responseCreated(responseID: "resp-42")])

        let doneTranscript = adapter.decodeServerFrame([
            "type": "response.output_audio_transcript.done",
            "item_id": "item-1",
            "response_id": "resp-42",
            "transcript": "Full sentence"
        ], rates: nil)
        #expect(doneTranscript == [
            .transcriptDelta(
                itemID: "item-1",
                responseID: "resp-42",
                role: .assistant,
                text: "Full sentence",
                isFinal: true,
                replacesExisting: true
            )
        ])

        let finished = adapter.decodeServerFrame([
            "type": "response.done",
            "response": [
                "id": "resp-42",
                "status": "completed",
                "usage": ["input_tokens": 10, "output_tokens": 20]
            ]
        ], rates: nil)
        #expect(finished.count == 2)
        if case .usageMeterFinished(let key, let kind, let status, _, _) = finished[0] {
            #expect(key == "resp-42")
            #expect(kind == .practiceVoice)
            #expect(status == .succeeded)
        } else {
            Issue.record("Expected usageMeterFinished before responseFinished")
        }
        #expect(finished[1] == .responseFinished(responseID: "resp-42", errorMessage: nil))
    }

    @Test("Realtime adapters handle non-zero-based Data slices without trapping")
    func adaptersHandleNonZeroBasedDataSlices() {
        let backing = Data((0..<120_000).map { UInt8($0 & 0xFF) })
        let slice = backing[100..<90_000]
        #expect(slice.startIndex == 100)

        let openAI = OpenAIRealtimeVoiceAdapter()
        let openAIFrames = openAI.manualTurnSubmitFrames(pcmBytes: slice, triggerResponse: true)
        #expect(openAIFrames.count == 4)

        let gemini = GeminiLiveVoiceAdapter()
        let geminiFrames = gemini.manualTurnSubmitFrames(pcmBytes: slice, triggerResponse: true)
        #expect(geminiFrames.count == 5)
    }

    @Test("Gemini adapter emits turn activity signal before transcript deltas")
    func geminiTurnActivityAndTranscriptMetadata() {
        var adapter = GeminiLiveVoiceAdapter()
        #expect(!adapter.suppressesInterimUserTranscriptsInCoaching)

        let events = adapter.decodeServerFrame([
            "serverContent": [
                "outputTranscription": ["text": "Hello"]
            ]
        ], rates: nil)
        #expect(events.first == .geminiTurnActivityStarted)
        #expect(events.contains {
            if case .transcriptDelta(_, let responseID, .assistant, "Hello", false, false) = $0 {
                return responseID != nil
            }
            return false
        })
    }
}
