import Foundation
import Testing
@testable import FugueCore
@testable import FugueLLM

@Suite("Realtime Voice Multimodal & Tool Protocol")
struct RealtimeVoiceAdapterTests {
    private let sampleTool = LLMToolDefinition(
        name: "search_documents",
        description: "Search bound local documents",
        parametersSchemaJSON: #"{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}"#
    )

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
}
