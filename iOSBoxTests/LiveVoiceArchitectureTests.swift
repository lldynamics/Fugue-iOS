import Foundation
import Observation
import SwiftData
import XCTest
@testable import iOSBox

private final class ArchLockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set(_ newValue: Bool = true) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class ArchToolGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [String: CheckedContinuation<(label: String, outputJSON: String), Never>] = [:]
    private var cancelledIDs: Set<String> = []
    private(set) var startedIDs: [String] = []

    func wait(callID: String) async -> (label: String, outputJSON: String) {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                startedIDs.append(callID)
                if cancelledIDs.remove(callID) != nil || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(returning: ("cancelled", #"{"cancelled":true}"#))
                    return
                }
                continuations[callID] = continuation
                lock.unlock()
            }
        } onCancel: {
            resolve(callID: callID, label: "cancelled", outputJSON: #"{"cancelled":true}"#)
        }
    }

    func resolve(callID: String, label: String, outputJSON: String) {
        lock.lock()
        let continuation = continuations.removeValue(forKey: callID)
        if continuation == nil {
            cancelledIDs.insert(callID)
        }
        lock.unlock()
        continuation?.resume(returning: (label, outputJSON))
    }

    func waitUntilStarted(_ callID: String) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let started = lock.withLock { startedIDs.contains(callID) }
            if started { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class ArchSocketSpy: LiveVoiceSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var incoming: [Result<URLSessionWebSocketTask.Message, Error>] = []
    private var receiverContinuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
    private var events: [[String: Any]] = []
    private var isClosed = false
    var sentEvents: [[String: Any]] { lock.withLock { events } }
    var closed: Bool { lock.withLock { isClosed } }

    func resume() {}

    func cancel(with _: URLSessionWebSocketTask.CloseCode, reason _: Data?) {
        lock.lock()
        isClosed = true
        let pending = receiverContinuation
        receiverContinuation = nil
        lock.unlock()
        pending?.resume(throwing: CancellationError())
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        let data: Data
        switch message {
        case .string(let str): data = Data(str.utf8)
        case .data(let d): data = d
        @unknown default: return
        }
        if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            lock.withLock { events.append(json) }
        }
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if isClosed {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !incoming.isEmpty {
                    let next = incoming.removeFirst()
                    lock.unlock()
                    continuation.resume(with: next)
                    return
                }
                receiverContinuation = continuation
                lock.unlock()
            }
        } onCancel: {
            cancel(with: .goingAway, reason: nil)
        }
    }

    func deliver(_ json: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: json)
        let msg = URLSessionWebSocketTask.Message.string(String(decoding: data, as: UTF8.self))
        lock.lock()
        if let cont = receiverContinuation {
            receiverContinuation = nil
            lock.unlock()
            cont.resume(returning: msg)
        } else {
            incoming.append(.success(msg))
            lock.unlock()
        }
    }
}

@MainActor
final class LiveVoiceArchitectureTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = container.mainContext
    }

    override func tearDown() async throws {
        context = nil
        container = nil
    }

    private func makeOpenAIProvider(key: String = "synthetic-arch-key") -> (ProviderConfig, () -> Void) {
        let provider = ProviderConfig(
            name: "OpenAI Official",
            protocolType: .openAIResponses,
            baseURL: "https://api.openai.com/v1",
            models: [ModelSpec(id: "gpt-realtime")]
        )
        context.insert(provider)
        try? context.save()
        let prevConsent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        _ = KeychainService.shared.saveAPIKey(key, for: provider.credentialID)
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gpt-realtime", coaching: false)
        AppCompliance.acceptAutomaticRecipients([approval.scope])
        return (provider, {
            KeychainService.shared.deleteAPIKey(for: provider.credentialID)
            AppCompliance.setAcceptedAIDisclosure(prevConsent)
        })
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    // MARK: - 1. LiveVoicePhase Lifecycle & Re-entry Guard

    func testLiveVoicePhaseTransitionsAndReentryGuard() async throws {
        let (provider, cleanup) = makeOpenAIProvider()
        defer { cleanup() }

        let mic = AsyncStream<Data>.makeStream()
        let sockets = [ArchSocketSpy(), ArchSocketSpy()]
        var socketIndex = 0
        let runtime = LiveVoiceRuntime(pcmInput: mic.stream) { _, _ in
            defer { socketIndex += 1 }
            return sockets[min(socketIndex, sockets.count - 1)]
        }
        defer { mic.continuation.finish(); runtime.stop() }

        XCTAssertEqual(runtime.state.phase, .idle)
        XCTAssertFalse(runtime.state.isRunning)

        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gpt-realtime", coaching: false)
        await runtime.start(provider: provider, model: "gpt-realtime", approval: approval, tapToTalk: true)

        XCTAssertEqual(socketIndex, 1)
        guard case .connecting(let gen) = runtime.state.phase else {
            XCTFail("Expected .connecting phase right after connect frames")
            return
        }
        XCTAssertTrue(runtime.state.isRunning)

        // First audio packet activates .active(generation:) after OpenAI session.updated
        try sockets[0].deliver(["type": "session.updated"])
        mic.continuation.yield(Data(repeating: 1, count: 960))
        try await waitUntil { runtime.state.phase == .active(generation: gen) }
        XCTAssertTrue(runtime.state.isReadyForSpeech)
        XCTAssertNotNil(runtime.state.connectedAt)

        // Re-entry while active must be ignored cleanly.
        await runtime.start(provider: provider, model: "gpt-realtime", approval: approval, tapToTalk: true)
        XCTAssertEqual(socketIndex, 1)

        // Finishing transitions through .finishing -> .ended
        let finishTask = Task { @MainActor in
            await runtime.finishWithTranscript()
        }
        try await waitUntil { runtime.state.phase == .ended }
        await finishTask.value
        XCTAssertFalse(runtime.state.isRunning)
        XCTAssertNotNil(runtime.state.endedAt)
        XCTAssertTrue(sockets[0].closed)

        // Stale deliveries after .ended do not mutate transcript.
        try? sockets[0].deliver(["type": "response.output_audio_transcript.done", "item_id": "stale", "transcript": "Ignored"])
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertTrue(runtime.transcript.lines.isEmpty)
    }

    // MARK: - 2. 50Hz Audio Meters Observation Isolation

    func testFiftyHzMetersObservationIsolation() throws {
        let runtime = LiveVoiceRuntime()

        let stateInvalidated = ArchLockedFlag()
        let transcriptInvalidated = ArchLockedFlag()
        let metersInvalidated = ArchLockedFlag()

        withObservationTracking {
            _ = runtime.state.phase
            _ = runtime.state.status
        } onChange: {
            stateInvalidated.set(true)
        }

        withObservationTracking {
            _ = runtime.transcript.lines
        } onChange: {
            transcriptInvalidated.set(true)
        }

        withObservationTracking {
            _ = runtime.meters.inputAudioLevel
            _ = runtime.meters.outputAudioLevel
        } onChange: {
            metersInvalidated.set(true)
        }

        // High-frequency 50Hz updates hit only meters and playback tracker, never state or transcript.
        runtime.meters.inputAudioLevel = 0.85
        runtime.meters.outputAudioLevel = 0.42
        runtime.playback.enqueueDirectPCM(Data(repeating: 0, count: 1_920), pipeline: nil)

        XCTAssertTrue(metersInvalidated.get())
        XCTAssertFalse(stateInvalidated.get(), "Updating 50Hz meters must not invalidate state")
        XCTAssertFalse(transcriptInvalidated.get(), "Updating 50Hz meters must not invalidate transcript")

        // Adding transcript line invalidates transcript only, not state.
        try runtime.transcript.transcribe(item: "item-1", role: .user, text: "Hello", replaceIfExisting: false, final: true)
        XCTAssertTrue(transcriptInvalidated.get())
        XCTAssertFalse(stateInvalidated.get(), "Updating transcript lines must not invalidate call state")
    }

    // MARK: - 3. LiveVoiceTranscriptStore Ordering, Caps & Interrupted Lines

    func testTranscriptStoreOrderingByteAndItemCapsAndInterruptedLines() throws {
        let store = LiveVoiceTranscriptStore()

        // Register items and verify out-of-order insertion respects itemOrder, plus byte replacement accounting.
        try store.rememberItem("first")
        try store.rememberItem("second")
        try store.transcribe(item: "second", role: .assistant, text: "Second line", replaceIfExisting: false, final: true)
        try store.transcribe(item: "first", role: .user, text: "First line", replaceIfExisting: false, final: true)
        XCTAssertEqual(store.lines.map(\.text), ["First line", "Second line"])
        XCTAssertEqual(store.lines.map(\.itemOrder), [0, 1])

        // Interruption tracks assistant turns only.
        store.markInterrupted(item: "second")
        store.markInterrupted(item: "first")
        XCTAssertEqual(store.interruptedTutorLines, [store.lines[1].id])

        // Replace large delta with short final text should reclaim bytes cleanly.
        let halfCap = LiveVoiceTranscriptStore.maximumTranscriptBytes / 2
        try store.transcribe(item: "third", role: .assistant, text: String(repeating: "a", count: halfCap), replaceIfExisting: false, final: false)
        try store.transcribe(item: "third", role: .assistant, text: "tiny", replaceIfExisting: true, final: true)
        XCTAssertFalse(store.incompleteTranscript)

        // Exceeding 512 KB ceiling throws transcriptLimitMessage and marks incompleteTranscript.
        let overCap = String(repeating: "b", count: LiveVoiceTranscriptStore.maximumTranscriptBytes + 1)
        XCTAssertThrowsError(
            try store.transcribe(item: "overflow", role: .user, text: overCap, replaceIfExisting: false, final: false)
        ) { error in
            XCTAssertEqual(error.localizedDescription, LiveVoiceTranscriptStore.transcriptLimitMessage)
        }
        XCTAssertTrue(store.incompleteTranscript)

        // Item ceiling: 1,024 items allowed, 1,025th throws.
        let capStore = LiveVoiceTranscriptStore()
        for idx in 0..<LiveVoiceTranscriptStore.maximumRealtimeItems {
            try capStore.rememberItem("item-\(idx)")
        }
        XCTAssertThrowsError(try capStore.rememberItem("item-overflow"))
        XCTAssertTrue(capStore.incompleteTranscript)
    }

    // MARK: - 4. Multimodal Dispatcher Concurrency, Cancellation & 24-Call Cap

    func testMultimodalDispatcherConcurrencyCancelAndCallLimit() async throws {
        let (provider, cleanup) = makeOpenAIProvider()
        defer { cleanup() }

        let mic = AsyncStream<Data>.makeStream()
        let socket = ArchSocketSpy()
        let runtime = LiveVoiceRuntime(pcmInput: mic.stream) { _, _ in socket }
        defer { mic.continuation.finish(); runtime.stop() }

        let gate = ArchToolGate()
        runtime.toolHandler = { callID, _, _ in
            await gate.wait(callID: callID)
        }

        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gpt-realtime", coaching: false)
        await runtime.start(provider: provider, model: "gpt-realtime", approval: approval, tapToTalk: true)
        try socket.deliver(["type": "session.updated"])
        mic.continuation.yield(Data(repeating: 1, count: 960))
        try await waitUntil { runtime.state.isReadyForSpeech }

        // Start two concurrent tool calls.
        try socket.deliver([
            "type": "response.function_call_arguments.done",
            "call_id": "call-1",
            "name": "search_documents",
            "arguments": #"{"query":"alpha"}"#
        ])
        try socket.deliver([
            "type": "response.function_call_arguments.done",
            "call_id": "call-2",
            "name": "propose_memory",
            "arguments": #"{"fact":"Likes concise notes"}"#
        ])
        await gate.waitUntilStarted("call-1")
        await gate.waitUntilStarted("call-2")
        XCTAssertNotNil(runtime.state.activeToolCallLabel)

        // Cancel call-1 directly via protocol event -> call-2 resolves normally.
        runtime.multimodal.cancelToolCalls(["call-1"], state: runtime.state)
        XCTAssertEqual(runtime.state.activeToolCallLabel, LiveVoiceMultimodalDispatcher.defaultToolDisplayLabel(for: "propose_memory"))

        gate.resolve(callID: "call-2", label: "提议保存记忆", outputJSON: #"{"status":"ok"}"#)
        try await waitUntil { runtime.state.executedToolCallCount == 1 }
        XCTAssertNil(runtime.state.activeToolCallLabel)

        // Exhaust limit up to 24 and verify 25th tool call does not invoke toolHandler and returns error JSON.
        runtime.state.executedToolCallCount = LiveVoiceMultimodalDispatcher.maximumToolCallsPerSession
        try socket.deliver([
            "type": "response.function_call_arguments.done",
            "call_id": "call-limit",
            "name": "search_documents",
            "arguments": #"{"query":"beta"}"#
        ])
        try await waitUntil {
            socket.sentEvents.contains { event in
                (event["item"] as? [String: Any])?["call_id"] as? String == "call-limit"
            }
        }
        let limitedReply = socket.sentEvents.first {
            ($0["item"] as? [String: Any])?["call_id"] as? String == "call-limit"
        }
        let output = (limitedReply?["item"] as? [String: Any])?["output"] as? String ?? ""
        XCTAssertTrue(output.contains("Tool call limit reached"))
    }

    // MARK: - 5. LiveVoiceRegistry Weak Cleanup & Privacy Lock Shutdown

    @inline(never)
    private func registerEphemeralRuntime(in registry: LiveVoiceRegistry) {
        autoreleasepool {
            let ephemeral = LiveVoiceRuntime(registry: registry)
            XCTAssertEqual(registry.registeredCount, 2)
            _ = ephemeral
        }
    }

    func testLiveVoiceRegistryPrivacyLockAndWeakCleanup() async throws {
        let (provider, cleanup) = makeOpenAIProvider()
        defer { cleanup() }

        let registry = LiveVoiceRegistry()
        let mic = AsyncStream<Data>.makeStream()
        let socket = ArchSocketSpy()
        let activeRuntime = LiveVoiceRuntime(pcmInput: mic.stream, registry: registry) { _, _ in socket }
        defer { mic.continuation.finish(); activeRuntime.stop() }

        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gpt-realtime", coaching: false)
        await activeRuntime.start(provider: provider, model: "gpt-realtime", approval: approval, tapToTalk: true)
        XCTAssertTrue(activeRuntime.state.isRunning)

        registerEphemeralRuntime(in: registry)
        XCTAssertEqual(registry.registeredCount, 1, "Deallocated runtime must be weakly pruned from registry")

        registry.stopAllForPrivacyLock()
        XCTAssertFalse(activeRuntime.state.isRunning)
        XCTAssertEqual(activeRuntime.state.phase, .ended)
    }

    // MARK: - 6. Unified Gemini ServerContent Pipeline

    func testUnifiedGeminiServerContentIngestionPipeline() throws {
        let modelID = "gemini-2.5-flash-native-audio-preview"
        let provider = ProviderConfig(
            name: "Gemini",
            protocolType: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            models: [ModelSpec(id: modelID)]
        )
        context.insert(provider)
        try context.save()

        let runtime = LiveVoiceRuntime()
        runtime.configureStandaloneMetering(provider: provider, modelID: modelID, conversationID: UUID())

        // Turn 1: user + model transcription + turnComplete, then trailing usageMetadata
        runtime.ingestGeminiServerContent([
            "inputTranscription": ["text": "Explain actors.", "finished": true],
            "outputTranscription": ["text": "Actors guard state."],
            "turnComplete": true
        ])
        runtime.recordGeminiUsage([
            "promptTokenCount": 100,
            "responseTokenCount": 50
        ])

        // Turn 2: interruption followed by new activity rotates to a distinct RequestRecord
        runtime.ingestGeminiServerContent([
            "outputTranscription": ["text": "Cut off..."]
        ])
        runtime.ingestGeminiServerContent(["interrupted": true])
        runtime.recordGeminiUsage([
            "promptTokenCount": 200,
            "responseTokenCount": 30
        ])

        XCTAssertEqual(runtime.transcript.lines.map(\.text), ["Explain actors.", "Actors guard state.", "Cut off..."])
        XCTAssertTrue(runtime.transcript.lines[2].interrupted)

        let records = try context.fetch(FetchDescriptor<RequestRecord>()).sorted { $0.startedAt < $1.startedAt }
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0].status, .succeeded)
        XCTAssertEqual(records[0].promptTokens, 100)
        XCTAssertEqual(records[1].status, .cancelled)
        XCTAssertEqual(records[1].promptTokens, 200)
    }
}
