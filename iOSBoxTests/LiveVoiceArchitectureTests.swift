import AVFAudio
import Foundation
import FugueLLM
import Observation
import SwiftData
import XCTest
@testable import iOSBox
import FugueCore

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

private actor ArchPermissionGate {
    private(set) var started = false
    private var released = false
    private var continuation: CheckedContinuation<Bool, Never>?
    func request() async -> Bool {
        started = true
        if released { return true }
        return await withCheckedContinuation { continuation = $0 }
    }
    func release() { released = true; continuation?.resume(returning: true); continuation = nil }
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

    func testRealtimeModelAndProviderChangesDoNotInheritVoiceMemoryAuthorization() async throws {
        let (original, cleanup) = makeOpenAIProvider()
        defer { cleanup() }
        let other = ProviderConfig(name: "Synthetic second service", protocolType: .gemini,
                                   baseURL: "https://generativelanguage.googleapis.com")
        context.insert(other)
        XCTAssertTrue(KeychainService.shared.saveAPIKey("synthetic-second-service-only", for: other.credentialID))
        defer { KeychainService.shared.deleteAPIKey(for: other.credentialID) }
        let textTarget = original.makeTarget(for: ModelSpec(id: "text-fixture"))
        let persona = GroupMember(name: "Synthetic friend", rolePrompt: "ROLE_PRIVACY_FIXTURE",
                                  target: textTarget).portableProfile
        let chat = Conversation(primaryTarget: textTarget)
        chat.assistanceSettings.privatePersona = persona
        chat.assistanceSettings.usePersonalMemory = true
        let selected = PersonalMemory(content: "ALLOWED_PERSONAL_FIXTURE")
        let unrelated = PersonalMemory(content: "UNRELATED_PERSONAL_FIXTURE")
        for memory in [selected, unrelated] { context.insert(memory) }
        chat.assistanceSettings.scopedMemoryIDs = [selected.id]
        context.insert(chat)
        let question = ChatMessage(role: .user, content: "SAME_CONVERSATION_FIXTURE")
        context.insert(question)
        question.conversation = chat
        chat.messages = [question]
        chat.activeLeafMessageID = question.id
        try context.save()
        let memories = FriendMemoryStore(fileURL: nil, notifySyncChanges: false)
        _ = memories.addEntry("ALLOWED_FRIEND_FIXTURE", for: try XCTUnwrap(FriendMemorySubject.from(member: persona)))
        let originalApproval = LiveVoicePolicy.microphoneApproval(provider: original, model: "gpt-realtime", coaching: false)

        for (provider, model) in [(original, "gpt-realtime-next-fixture"), (other, "gemini-live-fixture")] {
            let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: model, coaching: false)
            XCTAssertNotEqual(approval.scope, originalApproval.scope)
            XCTAssertFalse(AppCompliance.hasAcceptedAutomaticRecipients([approval.scope]))
            let target = provider.makeTarget(for: ModelSpec(id: model))
            func prepared(omit: Bool) -> ConversationVoiceContext {
                ConversationVoiceContext(chat: chat, target: target, omitMemory: omit,
                    selectedIDs: [selected.id, unrelated.id], context: context,
                    includeFriendMemory: true, friendMemoryStore: memories)
            }
            let allowed = prepared(omit: false)
            XCTAssertTrue(allowed.instructions.contains("ALLOWED_FRIEND_FIXTURE"))
            XCTAssertTrue(allowed.instructions.contains("ALLOWED_PERSONAL_FIXTURE"))
            XCTAssertFalse(allowed.instructions.contains("UNRELATED_PERSONAL_FIXTURE"))

            // A local socket spy is the only transport; no HTTP or real microphone is used.
            let blockedInput = AsyncStream<Data>.makeStream()
            let blockedSocket = ArchSocketSpy()
            var connections = 0
            let blocked = LiveVoiceRuntime(pcmInput: blockedInput.stream, makeSocket: { _, _ in
                connections += 1
                return blockedSocket
            })
            await blocked.start(provider: provider, model: model, approval: approval, chatContext: allowed)
            XCTAssertEqual(connections, 0, "Changing model or service requires its own approval")
            XCTAssertTrue(blockedSocket.sentEvents.isEmpty)
            blocked.stop()
            blockedInput.continuation.finish()

            // Simulate explicit acceptance for this exact recipient, then verify wire content.
            AppCompliance.acceptAutomaticRecipients([approval.scope])
            for omit in [false, true] {
                let input = AsyncStream<Data>.makeStream()
                let socket = ArchSocketSpy()
                let voice = LiveVoiceRuntime(pcmInput: input.stream, makeSocket: { _, _ in socket })
                let snapshot = prepared(omit: omit)
                await voice.start(provider: provider, model: model, approval: approval, chatContext: snapshot)
                if LiveVoicePolicy.isGemini(provider) { try socket.deliver(["setupComplete": [:] as [String: Any]]) }
                else { try socket.deliver(["type": "session.updated"]) }
                try await waitUntil {
                    guard let data = try? JSONSerialization.data(withJSONObject: socket.sentEvents) else { return false }
                    return String(decoding: data, as: UTF8.self).contains("SAME_CONVERSATION_FIXTURE")
                }
                let sent = String(decoding: try JSONSerialization.data(withJSONObject: socket.sentEvents), as: UTF8.self)
                XCTAssertTrue(sent.contains("ROLE_PRIVACY_FIXTURE"))
                XCTAssertEqual(sent.contains("ALLOWED_FRIEND_FIXTURE"), !omit)
                XCTAssertEqual(sent.contains("ALLOWED_PERSONAL_FIXTURE"), !omit)
                XCTAssertFalse(sent.contains("UNRELATED_PERSONAL_FIXTURE"))
                XCTAssertTrue(snapshot.history.contains { $0.text == "SAME_CONVERSATION_FIXTURE" })
                XCTAssertEqual(chat.activeLeafMessageID, question.id)
                XCTAssertEqual(chat.primaryTarget?.id, textTarget.id)
                voice.stop()
                input.continuation.finish()
            }
        }
    }

    func testRouteChangeKeepsHeardPrefixAndNewItemUsesFreshClock() {
        final class Output: LiveVoicePlaybackOutput {
            var rendered: AVAudioFramePosition = 0
            func beginPlaybackItem() {}
            func finishEnqueuingPlayback() {}
            func enqueuePCM24kMonoInt16(_ data: Data) -> Int { data.count / 2 }
            func playedFrames() -> AVAudioFramePosition { rendered }
            func stopAndDiscardPlayback(resumePlayer: Bool) { rendered = 0 }
        }
        let output = Output()
        let tracker = LiveVoicePlaybackTracker()
        let meters = LiveVoiceAudioMeters()
        let state = LiveVoiceCallState()
        let transcript = LiveVoiceTranscriptStore()
        let second = Data(repeating: 0, count: 48_000)
        tracker.enqueueAudio(itemID: "previous", contentIndex: 0, pcmData: second, pipeline: output, meters: meters)
        tracker.finishItem("previous", pipeline: output, meters: meters)
        output.rendered = 12_000
        let cut = tracker.interrupt(pipeline: output, adapter: OpenAIRealtimeVoiceAdapter(), transcript: transcript,
                                    meters: meters, state: state, markTranscriptInterrupted: true, resumePlayer: false)
        XCTAssertEqual(cut?["audio_end_ms"] as? Int, 500)
        tracker.enqueueAudio(itemID: "next", contentIndex: 0, pcmData: second, pipeline: output, meters: meters)
        tracker.finishItem("next", pipeline: output, meters: meters)
        output.rendered = 24_000
        XCTAssertTrue(tracker.finishedPlayingItem(pipeline: output))
        XCTAssertNil(tracker.interrupt(pipeline: output, adapter: OpenAIRealtimeVoiceAdapter(), transcript: transcript,
                                       meters: meters, state: state, markTranscriptInterrupted: true))
        XCTAssertEqual(state.interruptedPlaybackCount, 1)
    }

    // MARK: - 1. LiveVoicePhase Lifecycle & Re-entry Guard

    func testLiveVoicePhaseTransitionsAndReentryGuard() async throws {
        let (provider, cleanup) = makeOpenAIProvider()
        defer { cleanup() }

        let mic = AsyncStream<Data>.makeStream()
        let sockets = [ArchSocketSpy(), ArchSocketSpy()]
        var socketIndex = 0
        let runtime = LiveVoiceRuntime(pcmInput: mic.stream, makeSocket: { _, _ in
            defer { socketIndex += 1 }
            return sockets[min(socketIndex, sockets.count - 1)]
        })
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

    func testRevokedLiveVoiceCredentialStopsSubsequentAudio() async throws {
        let (provider, cleanup) = makeOpenAIProvider()
        defer { cleanup() }
        let mic = AsyncStream<Data>.makeStream()
        let socket = ArchSocketSpy()
        let runtime = LiveVoiceRuntime(pcmInput: mic.stream, makeSocket: { _, _ in socket })
        defer { mic.continuation.finish(); runtime.stop() }
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gpt-realtime", coaching: false)
        await runtime.start(provider: provider, model: "gpt-realtime", approval: approval, tapToTalk: false)
        try socket.deliver(["type": "session.updated"])
        try await waitUntil { runtime.state.isReadyForSpeech }
        mic.continuation.yield(Data(repeating: 1, count: 960))
        try await waitUntil { socket.sentEvents.contains { $0["type"] as? String == "input_audio_buffer.append" } }
        let before = socket.sentEvents.filter { $0["type"] as? String == "input_audio_buffer.append" }.count
        let originalKey = provider.apiKey
        KeychainService.shared.deleteAPIKey(for: provider.credentialID)
        XCTAssertTrue(KeychainService.shared.saveAPIKey(originalKey, for: provider.credentialID))
        mic.continuation.yield(Data(repeating: 2, count: 960))
        try await waitUntil { socket.closed }
        XCTAssertEqual(socket.sentEvents.filter { $0["type"] as? String == "input_audio_buffer.append" }.count, before)
        XCTAssertTrue(socket.closed)
    }

    func testCredentialRevocationDuringMicrophonePermissionDoesNotStartCall() async throws {
        let (provider, cleanup) = makeOpenAIProvider()
        defer { cleanup() }
        let gate = ArchPermissionGate()
        let socket = ArchSocketSpy()
        let runtime = LiveVoiceRuntime(requestMicrophone: { await gate.request() }, makeSocket: { _, _ in socket })
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gpt-realtime", coaching: false)
        let task = Task { @MainActor in await runtime.start(provider: provider, model: "gpt-realtime", approval: approval) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.started) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let started = await gate.started
        let key = provider.apiKey
        KeychainService.shared.deleteAPIKey(for: provider.credentialID)
        XCTAssertTrue(KeychainService.shared.saveAPIKey(key, for: provider.credentialID))
        await gate.release()
        await task.value
        XCTAssertTrue(started)
        XCTAssertFalse(runtime.state.isRunning)
        XCTAssertTrue(socket.sentEvents.isEmpty)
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

    func testEmptyTranscriptFinalizesAndClearsPending() throws {
        let store = LiveVoiceTranscriptStore()
        try store.rememberItem("silence")
        store.markPending("silence")
        XCTAssertTrue(store.finalize(item: "silence"))
        XCTAssertFalse(store.hasPendingTranscripts)
        store.abandonPending()
        XCTAssertFalse(store.incompleteTranscript)
        XCTAssertTrue(store.lines.isEmpty)
    }

    func testManualGeminiTextAndNewMemoriesRequireExplicitTurnsAndSelection() throws {
        let adapter: any RealtimeVoiceProtocolAdapter = GeminiLiveVoiceAdapter()
        let frames = adapter.textInputFrames("example", manual: true)
        let inputs = frames.compactMap { $0["realtimeInput"] as? [String: Any] }
        XCTAssertEqual(inputs.map { $0.keys.sorted() }, [["activityStart"], ["text"], ["activityEnd"]])
        XCTAssertEqual(adapter.textInputFrames("example").count, 1)
        XCTAssertTrue(adapter.textInputFrames(" ", manual: true).isEmpty)
        let a = UUID(), b = UUID()
        var selection = VoiceMemorySelection()
        selection.suggestOnce([a])
        selection.restrict(to: [a, b])
        selection.suggestOnce([a, b])
        XCTAssertEqual(selection.ids, [a])
        selection.set(b, selected: true)
        selection.restrict(to: [b])
        selection.restrict(to: [a, b])
        XCTAssertEqual(selection.ids, [b])
    }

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

    func testLateCancelledToolResultCannotRemoveReusedID() async throws {
        let runtime = LiveVoiceRuntime()
        let generation = UUID()
        runtime.state.resetForStart(generation: generation, tapToTalk: true)
        runtime.state.phase = .active(generation: generation)
        let socket = ArchSocketSpy()
        let dispatcher = runtime.multimodal
        var releases = [String: CheckedContinuation<(label: String, outputJSON: String), Never>]()
        var completed = Set<String>()
        dispatcher.toolHandler = { _, name, _ in
            let result = await withCheckedContinuation { releases[name] = $0 }
            completed.insert(name)
            return result
        }
        func start(_ name: String) {
            dispatcher.scheduleToolCall(callID: "same", name: name, argumentsJSON: "{}", socket: socket,
                                        generationID: generation, state: runtime.state, transport: runtime.transport,
                                        adapterProvider: { nil }, onFail: { XCTFail($0) })
        }
        start("first")
        try await waitUntil { releases["first"] != nil }
        dispatcher.reset(state: runtime.state)
        start("second")
        try await waitUntil { releases["second"] != nil }
        releases["first"]?.resume(returning: ("stale", "{}"))
        try await waitUntil { completed.contains("first") }
        XCTAssertEqual(runtime.state.activeToolCallLabel, "second")
        releases["second"]?.resume(returning: ("current", "{}"))
        try await waitUntil { completed.contains("second") && runtime.state.activeToolCallLabel == nil }
    }

    func testMultimodalDispatcherConcurrencyCancelAndCallLimit() async throws {
        let (provider, cleanup) = makeOpenAIProvider()
        defer { cleanup() }

        let mic = AsyncStream<Data>.makeStream()
        let socket = ArchSocketSpy()
        let runtime = LiveVoiceRuntime(pcmInput: mic.stream, makeSocket: { _, _ in socket })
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
        try await waitUntil {
            socket.sentEvents.contains { event in
                (event["item"] as? [String: Any])?["call_id"] as? String == "call-2"
            }
        }
        XCTAssertEqual(runtime.state.executedToolCallCount, 2, "Cancelled calls still consume quota")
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

    func testVoiceToolResultIsDiscardedWhenBookAuthorizationChanges() async throws {
        let (provider, cleanup) = makeOpenAIProvider()
        defer { cleanup() }
        let mic = AsyncStream<Data>.makeStream()
        let socket = ArchSocketSpy()
        let runtime = LiveVoiceRuntime(pcmInput: mic.stream, makeSocket: { _, _ in socket })
        defer { mic.continuation.finish(); runtime.stop() }
        let gate = ArchToolGate()
        let authorized = ArchLockedFlag()
        authorized.set(true)
        runtime.isToolResultAuthorized = { name in name != "search_documents" || authorized.get() }
        runtime.toolHandler = { callID, _, _ in await gate.wait(callID: callID) }
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gpt-realtime", coaching: false)
        await runtime.start(provider: provider, model: "gpt-realtime", approval: approval, tapToTalk: true)
        try socket.deliver(["type": "session.updated"])
        mic.continuation.yield(Data(repeating: 1, count: 960))
        try await waitUntil { runtime.state.isReadyForSpeech }
        try socket.deliver(["type": "response.function_call_arguments.done", "call_id": "book-call",
                            "name": "search_documents", "arguments": #"{"query":"fixture"}"#])
        await gate.waitUntilStarted("book-call")
        authorized.set(false)
        gate.resolve(callID: "book-call", label: "Book", outputJSON: #"{"excerpt":"private"}"#)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(socket.sentEvents.contains { ($0["item"] as? [String: Any])?["call_id"] as? String == "book-call" })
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

    func testDroppingAnActiveRuntimeStopsCaptureAndClosesItsSocket() async throws {
        let (provider, cleanup) = makeOpenAIProvider()
        defer { cleanup() }
        let mic = AsyncStream<Data>.makeStream()
        defer { mic.continuation.finish() }
        let socket = ArchSocketSpy()
        var runtime: LiveVoiceRuntime? = LiveVoiceRuntime(pcmInput: mic.stream, makeSocket: { _, _ in socket })
        let state = try XCTUnwrap(runtime?.state)
        let captureStopped: @MainActor @Sendable () -> Bool = { [weak turns = runtime?.turns] in
            state.phase == .ended && turns == nil && socket.closed
        }
        let captured = ArchLockedFlag()
        runtime?.observeMicrophone = { _ in captured.set() }
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gpt-realtime", coaching: false)
        await runtime?.start(provider: provider, model: "gpt-realtime", approval: approval)
        try socket.deliver(["type": "session.updated"])
        try await waitUntil { state.isReadyForSpeech }
        mic.continuation.yield(Data(repeating: 1, count: 960))
        try await waitUntil { captured.get() }
        runtime = nil
        try await waitUntil(captureStopped)
        guard case .terminated = mic.continuation.yield(Data(repeating: 1, count: 960)) else {
            return XCTFail("The capture stream still accepts microphone input")
        }
    }

    func testLiveVoiceRegistryPrivacyLockAndWeakCleanup() async throws {
        let (provider, cleanup) = makeOpenAIProvider()
        defer { cleanup() }

        let registry = LiveVoiceRegistry()
        let mic = AsyncStream<Data>.makeStream()
        let socket = ArchSocketSpy()
        let activeRuntime = LiveVoiceRuntime(pcmInput: mic.stream, registry: registry, makeSocket: { _, _ in socket })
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
