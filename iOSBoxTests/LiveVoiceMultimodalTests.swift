import Foundation
import FugueCore
import FugueLLM
import os
import SwiftData
import Testing
import UIKit
@testable import iOSBox
import FuguePersistence

private final class MultimodalVoiceSocketFixture: LiveVoiceSocket, @unchecked Sendable {
    let autoReplyGeminiSetup: Bool
    private let incoming = AsyncStream<URLSessionWebSocketTask.Message>.makeStream()
    private let sent = OSAllocatedUnfairLock(initialState: [Data]())

    init(autoReplyGeminiSetup: Bool) {
        self.autoReplyGeminiSetup = autoReplyGeminiSetup
    }

    var events: [[String: Any]] {
        sent.withLock { $0 }.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    func resume() {}
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        incoming.continuation.finish()
    }

    func deliver(_ event: [String: Any]) throws {
        incoming.continuation.yield(.data(try JSONSerialization.data(withJSONObject: event)))
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        var iterator = incoming.stream.makeAsyncIterator()
        guard let message = await iterator.next() else { throw CancellationError() }
        return message
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        guard case .string(let text) = message else { throw URLError(.cannotDecodeContentData) }
        let data = Data(text.utf8)
        guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotDecodeContentData)
        }
        sent.withLock { $0.append(data) }
        if autoReplyGeminiSetup, event["setup"] != nil {
            try deliver(["setupComplete": [:] as [String: Any]])
        } else if !autoReplyGeminiSetup, event["type"] as? String == "session.update" {
            try deliver(["type": "session.updated"])
        }
    }
}

@Suite("Live Voice Vision & In-Call Tool Calling")
@MainActor
struct LiveVoiceMultimodalTests {
    @Test("Suspended and cancelled tool calls consume a bounded session quota")
    func toolQuotaReservedBeforeExecution() async throws {
        let state = LiveVoiceCallState()
        let generation = UUID()
        state.phase = .active(generation: generation)
        let dispatcher = LiveVoiceMultimodalDispatcher()
        let socket = MultimodalVoiceSocketFixture(autoReplyGeminiSetup: true)
        let transport = LiveVoiceTransport()
        var started = 0
        var rejected = 0
        dispatcher.toolHandler = { _, _, _ in
            started += 1
            try? await Task.sleep(for: .seconds(30))
            return ("", "{}")
        }
        for index in 0..<40 {
            dispatcher.scheduleToolCall(callID: "call-\(index)", name: "search_documents", argumentsJSON: "{}",
                                        socket: socket, generationID: generation, state: state, transport: transport,
                                        adapterProvider: { nil }, onFail: { _ in rejected += 1 })
        }
        #expect(state.executedToolCallCount == 24)
        #expect(rejected == 16)
        try await waitUntil { started == 24 }
        #expect(started == 24)
        dispatcher.reset(state: state)
        #expect(state.executedToolCallCount == 24)
        dispatcher.scheduleToolCall(callID: "again", name: "search_documents", argumentsJSON: "{}",
                                    socket: socket, generationID: generation, state: state, transport: transport,
                                    adapterProvider: { nil }, onFail: { _ in })
        await Task.yield()
        #expect(started == 24)
        dispatcher.reset(state: state)
    }
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func makeSampleImage() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 120, height: 80), format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 20, y: 20, width: 80, height: 40))
        }
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool) async throws {
        for _ in 0..<150 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(predicate())
    }

    @Test("Gemini Live sends camera/page JPEG frames and executes spoiler-safe search_documents & propose_memory mid-call")
    func geminiLiveVisionAndTools() async throws {
        let db = try makeContainer()
        let context = db.mainContext
        let provider = ProviderConfig(
            name: "Gemini Official",
            protocolType: .gemini,
            baseURL: "https://generativelanguage.googleapis.com"
        )
        context.insert(provider)

        let book = try BookLibrary.store(
            PreparedBook(BookManuscript(title: "星海手记", chapters: [
                BookChapter(title: "第一章 启程", text: "我们在赤道港口校准了量子罗盘的零点。"),
                BookChapter(title: "第二章 终局剧透", text: "最终量子罗盘其实是由反叛舰队秘密篡改的。")
            ])),
            in: context
        )
        try context.save()

        let previousConsent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        #expect(KeychainService.shared.saveAPIKey("synthetic-gemini-live", for: provider.credentialID))
        defer {
            KeychainService.shared.deleteAPIKey(for: provider.credentialID)
            AppCompliance.setAcceptedAIDisclosure(previousConsent)
        }

        let socket = MultimodalVoiceSocketFixture(autoReplyGeminiSetup: true)
        let mic = AsyncStream<Data>.makeStream()
        let voice = LiveVoiceRuntime(pcmInput: mic.stream, makeSocket: { _, _ in socket })
        defer { mic.continuation.finish(); voice.stop() }

        let tempDBURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-voice-rag-\(UUID().uuidString).sqlite")
        let isolatedSearch = KnowledgeRuntime(storage: SearchIndexRuntime(databaseURL: tempDBURL))
        defer { try? FileManager.default.removeItem(at: tempDBURL) }

        var proposedFacts: [String] = []
        let tools = LiveVoiceToolCoordinator.definitions(hasBoundBooks: true, allowMemoryProposals: true)
        voice.toolHandler = { callID, name, argsJSON in
            await LiveVoiceToolCoordinator.execute(
                callID: callID,
                name: name,
                argumentsJSON: argsJSON,
                boundVolumeIDs: [book.id],
                chapterLimits: [book.id: 0], // Spoiler wall: Chapter 1 only
                context: context,
                knowledgeSearch: isolatedSearch,
                onProposeMemory: { fact in proposedFacts.append(fact) }
            )
        }

        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gemini-3.8-live", coaching: false)
        AppCompliance.acceptAutomaticRecipients([approval.scope])

        await voice.start(
            provider: provider,
            model: "gemini-3.8-live",
            approval: approval,
            tapToTalk: true,
            tools: tools
        )
        try #require(voice.state.lastFailure == nil)
        try await waitUntil { voice.state.isReadyForSpeech }

        // Verify setup frame carries NON_BLOCKING tool declarations.
        let setupFrame = try #require(socket.events.first?["setup"] as? [String: Any])
        let toolBlocks = try #require(setupFrame["tools"] as? [[String: Any]])
        let decls = try #require(toolBlocks.first?["functionDeclarations"] as? [[String: Any]])
        #expect(decls.count == 2)
        #expect(decls.allSatisfy { ($0["behavior"] as? String) == "NON_BLOCKING" })

        // Send a camera/page snapshot mid-call.
        await voice.sendImage(makeSampleImage(), caption: "请看这张图表")
        #expect(voice.state.sentImageFrameCount == 1)
        #expect(voice.state.lastSharedImageThumbnail != nil)
        #expect(socket.events.contains { ($0["realtimeInput"] as? [String: Any])?["video"] != nil })

        // Deliver a search_documents toolCall and verify spoiler wall enforcement.
        try socket.deliver([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-book-1",
                    "name": "search_documents",
                    "args": ["query": "量子罗盘"]
                ]]
            ]
        ])
        try await waitUntil { socket.events.last?["toolResponse"] != nil }

        let searchReply = try #require(socket.events.last?["toolResponse"] as? [String: Any])
        let searchResponses = try #require(searchReply["functionResponses"] as? [[String: Any]])
        let firstSearchResp = try #require(searchResponses.first)
        #expect(firstSearchResp["id"] as? String == "call-book-1")
        let responseObj = try #require(firstSearchResp["response"] as? [String: Any])
        let passages = try #require(responseObj["passages"] as? [[String: Any]])
        #expect(passages.count == 1)
        let excerpt = try #require(passages.first?["excerpt"] as? String)
        #expect(excerpt.contains("赤道港口"))
        #expect(!excerpt.contains("反叛舰队"))

        // Deliver a propose_memory toolCall and verify user-approval queue (no silent PersonalMemory write).
        try socket.deliver([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-mem-1",
                    "name": "propose_memory",
                    "args": ["fact": "用户正在备考天体物理期末考试"]
                ]]
            ]
        ])
        try await waitUntil { proposedFacts.count == 1 }
        #expect(proposedFacts == ["用户正在备考天体物理期末考试"])
        let storedMemories = try context.fetch(FetchDescriptor<PersonalMemory>())
        #expect(storedMemories.isEmpty)
    }

    @Test("OpenAI Realtime sends input_image frame and handles function_call_output round-trip")
    func openAIRealtimeVisionAndTools() async throws {
        let db = try makeContainer()
        let context = db.mainContext
        let provider = ProviderConfig(
            name: "OpenAI Official",
            protocolType: .openAIResponses,
            baseURL: "https://api.openai.com/v1"
        )
        context.insert(provider)
        try context.save()

        let previousConsent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        #expect(KeychainService.shared.saveAPIKey("synthetic-openai-live", for: provider.credentialID))
        defer {
            KeychainService.shared.deleteAPIKey(for: provider.credentialID)
            AppCompliance.setAcceptedAIDisclosure(previousConsent)
        }

        let socket = MultimodalVoiceSocketFixture(autoReplyGeminiSetup: false)
        let mic = AsyncStream<Data>.makeStream()
        let voice = LiveVoiceRuntime(pcmInput: mic.stream, makeSocket: { _, _ in socket })
        defer { mic.continuation.finish(); voice.stop() }

        let tools = LiveVoiceToolCoordinator.definitions(hasBoundBooks: false, allowMemoryProposals: true)
        var proposed: [String] = []
        voice.toolHandler = { callID, name, argsJSON in
            await LiveVoiceToolCoordinator.execute(
                callID: callID,
                name: name,
                argumentsJSON: argsJSON,
                boundVolumeIDs: [],
                chapterLimits: [:],
                context: context,
                onProposeMemory: { proposed.append($0) }
            )
        }

        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gpt-realtime", coaching: false)
        AppCompliance.acceptAutomaticRecipients([approval.scope])

        await voice.start(
            provider: provider,
            model: "gpt-realtime",
            approval: approval,
            tapToTalk: true,
            tools: tools
        )
        try #require(voice.state.lastFailure == nil)
        try await waitUntil { voice.state.isReadyForSpeech }

        await voice.sendImage(makeSampleImage(), caption: "Check page")
        #expect(voice.state.sentImageFrameCount == 1)
        let hasImageItem = socket.events.contains { event in
            guard event["type"] as? String == "conversation.item.create",
                  let item = event["item"] as? [String: Any],
                  let content = item["content"] as? [[String: Any]] else { return false }
            return content.contains { ($0["type"] as? String) == "input_image" }
        }
        #expect(hasImageItem)

        try socket.deliver([
            "type": "response.function_call_arguments.done",
            "call_id": "call_oa_1",
            "name": "propose_memory",
            "arguments": #"{"fact":"Prefers concise Chinese explanations"}"#
        ])
        try await waitUntil { socket.events.contains { event in
            guard let item = event["item"] as? [String: Any] else { return false }
            return item["type"] as? String == "function_call_output" && item["call_id"] as? String == "call_oa_1"
        } }
        #expect(proposed == ["Prefers concise Chinese explanations"])

        let hasFunctionOutput = socket.events.contains { event in
            guard event["type"] as? String == "conversation.item.create",
                  let item = event["item"] as? [String: Any] else { return false }
            return (item["type"] as? String) == "function_call_output"
                && (item["call_id"] as? String) == "call_oa_1"
        }
        #expect(hasFunctionOutput)
    }
}
