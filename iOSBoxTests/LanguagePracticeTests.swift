import Foundation
import os
import SwiftData
import SwiftUI
import XCTest
@testable import iOSBox
import FugueCore
import FuguePersistence

private final class PracticeSocketFixture: LiveVoiceSocket, @unchecked Sendable {
    private let incoming = AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.makeStream()
    let holdCancellation = OSAllocatedUnfairLock(initialState: false)
    private let sent = OSAllocatedUnfairLock(initialState: [Data]())

    var events: [[String: Any]] {
        sent.withLock { $0 }.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }
    var types: [String] { events.compactMap { $0["type"] as? String } }

    func resume() {}
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { incoming.continuation.finish() }

    func deliver(_ event: [String: Any]) throws {
        incoming.continuation.yield(.data(try JSONSerialization.data(withJSONObject: event)))
    }
    func loseConnection() { incoming.continuation.finish(throwing: URLError(.networkConnectionLost)) }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        var iterator = incoming.stream.makeAsyncIterator()
        guard let message = try await iterator.next() else { throw CancellationError() }
        return message
    }
    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        guard case .string(let text) = message else { throw URLError(.cannotDecodeContentData) }
        let data = Data(text.utf8)
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        sent.withLock { $0.append(data) }
        if event["type"] as? String == "response.cancel" {
            while holdCancellation.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        if event["type"] as? String == "session.update" { try deliver(["type": "session.updated"]) }
    }
}

@MainActor final class LanguagePracticeTests: XCTestCase {
    func testSpeakerGateRejectsShortEchoesAndPreservesTheFirstSyllable() {
        func packet(_ amplitude: Int16) -> Data {
            [Int16](repeating: amplitude, count: 960).withUnsafeBytes { Data($0) }
        }
        var gate = PracticeMicrophoneGate()
        let echo = packet(35), impulse = packet(1_000), onset = packet(90), voice = packet(650)
        let silence = packet(0)
        let noise = [echo, echo, impulse, echo, echo, echo, echo, echo]
        var output = Data()
        for input in noise { if let sent = gate.process(input, speakerAudible: true) { output.append(sent) } }
        XCTAssertTrue(output.allSatisfy { $0 == 0 })
        for input in [onset, voice, voice, voice, voice] {
            if let sent = gate.process(input, speakerAudible: true) { output.append(sent) }
        }
        XCTAssertEqual(Data(output.suffix(5 * voice.count)), onset + voice + voice + voice + voice)
        XCTAssertEqual(gate.process(silence, speakerAudible: true), silence)
        XCTAssertEqual(gate.process(onset, speakerAudible: false), onset)
        XCTAssertEqual(output.count, (noise.count + 5) * voice.count)
    }

    func testSpeakerGateSeparatesImpulsesFromSustainedSpeechInsideOneCaptureBuffer() {
        for rate in [16_000, 24_000] {
            func sound(milliseconds: Int, amplitude: Int16) -> Data {
                [Int16](repeating: amplitude, count: rate * milliseconds / 1_000).withUnsafeBytes { Data($0) }
            }
            let quiet = sound(milliseconds: 80, amplitude: 0)
            let click = sound(milliseconds: 20, amplitude: 8_000)
            let burst = sound(milliseconds: 100, amplitude: 900)
            let residual = sound(milliseconds: 400, amplitude: 190)
            let noise = residual + click + quiet + burst + quiet + burst + quiet + quiet
            var gate = PracticeMicrophoneGate()
            let rejected = gate.process(noise, speakerAudible: true, sampleRate: rate)
            XCTAssertTrue(rejected?.allSatisfy { $0 == 0 } == true)

            let onset = sound(milliseconds: 40, amplitude: 100)
            let voice = sound(milliseconds: 160, amplitude: 750)
            let confirmed = gate.process(onset + voice, speakerAudible: true, sampleRate: rate)
            XCTAssertEqual(confirmed.map { Data($0.suffix(onset.count + voice.count)) }, onset + voice)
            XCTAssertEqual((rejected?.count ?? 0) + (confirmed?.count ?? 0), noise.count + onset.count + voice.count)
            XCTAssertEqual(gate.process(click, speakerAudible: false, sampleRate: rate), click)
        }
    }

    func testSpeakerPlaysEveryQueuedSampleAndDiscardsInterruptedTails() {
        let audio = VoiceProcessingAudioIO(coaching: true)
        func render(_ count: Int) -> Data {
            var result = Data(count: count)
            result.withUnsafeMutableBytes { audio.render(into: $0.baseAddress!, count: count) }
            return result
        }
        let first = Data(repeating: 1, count: 1_920)
        let second = Data(repeating: 2, count: 5_760)
        audio.beginItem()
        audio.enqueue(first)
        XCTAssertEqual(render(960), Data(repeating: 0, count: 960))
        XCTAssertEqual(audio.renderedFrames, 0)
        audio.enqueue(second)
        XCTAssertEqual(render(2_880), first + second.prefix(960))
        XCTAssertEqual(render(4_800), second.dropFirst(960))
        XCTAssertEqual(audio.renderedFrames, 3_840)
        _ = render(2_400)
        let tail = Data(repeating: 3, count: 480)
        audio.enqueue(tail)
        audio.finishEnqueuing()
        XCTAssertEqual(render(960), tail + Data(repeating: 0, count: 480))
        XCTAssertEqual(audio.longestGapFrames, 1_200)
        XCTAssertEqual(audio.gapCount, 1)
        XCTAssertNotNil(audio.firstOutputTime)
        audio.enqueue(second)
        audio.discardPlayback()
        XCTAssertEqual(render(960), Data(repeating: 0, count: 960))
        XCTAssertEqual(audio.renderedFrames, 0)
        audio.beginItem()
        audio.enqueue(tail)
        audio.finishEnqueuing()
        XCTAssertEqual(render(480), tail)
        XCTAssertEqual(audio.longestGapFrames, 0)
    }

    func testPracticePlaybackAdaptsToUnderrunsAndRecoversOnCleanTurns() {
        let audio = VoiceProcessingAudioIO(coaching: true)
        func packet(_ milliseconds: Int, _ byte: UInt8 = 1) -> Data {
            Data(repeating: byte, count: milliseconds * 48)
        }
        func render(_ milliseconds: Int) -> Data {
            var result = packet(milliseconds, 0)
            result.withUnsafeMutableBytes { audio.render(into: $0.baseAddress!, count: $0.count) }
            return result
        }
        audio.beginItem()
        audio.enqueue(packet(140))
        XCTAssertEqual(render(20), packet(20, 0))
        audio.enqueue(packet(20))
        XCTAssertEqual(render(160), packet(160))
        // A packet arriving just in time after an exact drain needs no second prebuffer.
        audio.enqueue(packet(20, 2))
        XCTAssertEqual(render(20), packet(20, 2))
        XCTAssertEqual(render(20), packet(20, 0))
        audio.enqueue(packet(220, 3))
        XCTAssertEqual(render(20), packet(20, 0))
        audio.enqueue(packet(20, 4))
        XCTAssertEqual(render(240), packet(220, 3) + packet(20, 4))
        XCTAssertEqual(audio.gapCount, 1)
        XCTAssertEqual(audio.longestGapFrames, 40 * 24)
        audio.finishEnqueuing()

        for reserve in [240, 200, 160, 160] {
            audio.beginItem()
            audio.enqueue(packet(reserve - 20))
            XCTAssertEqual(render(20), packet(20, 0))
            audio.enqueue(packet(20))
            XCTAssertEqual(render(reserve), packet(reserve))
            audio.finishEnqueuing()
            XCTAssertEqual(audio.gapCount, 0)
            // Hands-free speech start clears speaker state between otherwise clean replies.
            if reserve == 240 { audio.discardPlayback() }
        }
    }

    private func container() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func eventually(_ test: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<150 {
            if test() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(test(), file: file, line: line)
    }

    private func withVoice(tapToTalk: Bool, model: String = "fixture-realtime", observeLesson: ((PracticeCall) -> Void)? = nil, _ body: (LiveVoiceRuntime, PracticeSocketFixture, AsyncStream<Data>.Continuation) async throws -> Void) async throws {
        let db = try container()
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAIResponses, baseURL: "https://api.openai.com/v1")
        db.mainContext.insert(provider)
        let previousConsent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        XCTAssertTrue(KeychainService.shared.saveAPIKey("synthetic-practice", for: provider.credentialID))
        defer {
            KeychainService.shared.deleteAPIKey(for: provider.credentialID)
            AppCompliance.setAcceptedAIDisclosure(previousConsent)
        }
        let socket = PracticeSocketFixture()
        let input = AsyncStream<Data>.makeStream()
        let voice = LiveVoiceRuntime(pcmInput: input.stream, makeSocket: { _, _ in socket })
        defer { input.continuation.finish(); voice.stop() }
        defer { withExtendedLifetime(db) {} }
        let instructions = PracticeProfile().instructions(targets: [], helpLanguage: "zh-Hans")
        var call: PracticeCall?
        if let observeLesson {
            let plan = PracticeLesson(profile: PracticeProfile(), providerID: provider.id, reviewModelID: "", targets: [])
            let created = try PracticeCall(provider: provider, model: model, lesson: plan, resuming: nil, in: db.mainContext)
            call = created
            observeLesson(created)
        }
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: model, coaching: true)
        AppCompliance.acceptAutomaticRecipients([approval.scope])
        await voice.start(provider: provider, model: model, approval: approval, practiceInstructions: instructions, practiceLanguage: "en", tapToTalk: tapToTalk, practiceCall: call)
        try await eventually { voice.state.isReadyForSpeech && socket.types.contains("response.create") }
        try await body(voice, socket, input.continuation)
    }

    /// Run on an open Duo with FUGUE_TEST_DUO_POSES=1, then close and reopen it in Device Hub.
    func testVoiceSheetKeepsItsConnectionAcrossPhysicalSimulatorFolds() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FUGUE_TEST_DUO_POSES"] == "1")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }

        let db = try container()
        let account = ProviderConfig(name: "Duo test", protocolType: .openAIResponses, baseURL: "https://api.openai.com/v1")
        db.mainContext.insert(account)
        let target = account.makeTarget(for: ModelSpec(id: "fixture-realtime"))
        let chat = Conversation(title: "Duo test", primaryTarget: target)
        db.mainContext.insert(chat)
        try db.mainContext.save()
        let key = AppCompliance.consentKey
        let defaults = AppCompliance.consentDefaults
        let priorDisclosure = defaults.object(forKey: key)
        let scopesKey = "com.iosbox.automaticAIRecipientConsent.v1"
        let priorScopes = defaults.object(forKey: scopesKey)
        defer {
            defaults.set(priorDisclosure, forKey: key)
            defaults.set(priorScopes, forKey: scopesKey)
            KeychainService.shared.deleteAPIKey(for: account.credentialID)
        }
        AppCompliance.setAcceptedAIDisclosure(true)
        XCTAssertTrue(KeychainService.shared.saveAPIKey("synthetic-duo-test", for: account.credentialID))
        let approval = LiveVoicePolicy.microphoneApproval(provider: account, model: target.modelID, coaching: false)
        AppCompliance.acceptAutomaticRecipients([approval.scope])

        let socket = PracticeSocketFixture()
        let pcm = AsyncStream<Data>.makeStream()
        let voice = LiveVoiceRuntime(pcmInput: pcm.stream, makeSocket: { _, _ in socket })
        defer { pcm.continuation.finish(); voice.stop() }
        let writer = ConversationVoiceWriter(chat: chat, target: target, context: db.mainContext)
        let sheet = UIHostingController(rootView: ConversationVoiceView(chat: chat, omitMemory: true, voice: voice, writer: writer) {
            LiveTranscriptSection(transcript: $0.transcript)
        }.modelContainer(db))
        sheet.modalPresentationStyle = .pageSheet
        host.present(sheet, animated: false)
        await voice.start(provider: account, model: target.modelID, approval: approval)
        try await eventually { voice.state.isReadyForSpeech }
        let generation = try XCTUnwrap(voice.state.phase.generation)
        let start = try XCTUnwrap(voice.state.connectedAt)
        let frame = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image {
            UIColor.blue.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }.jpegData(compressionQuality: 0.7))
        for (index, widthClass) in [UIUserInterfaceSizeClass.regular, .compact, .regular].enumerated() {
            print("Duo call awaiting pose \(index) with scene width class \(widthClass.rawValue)")
            let deadline = ContinuousClock.now + .seconds(90)
            while window.traitCollection.horizontalSizeClass != widthClass && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertEqual(window.traitCollection.horizontalSizeClass, widthClass)
            XCTAssertTrue(host.presentedViewController === sheet)
            XCTAssertEqual(voice.state.phase, .active(generation: generation))
            XCTAssertEqual(voice.state.connectedAt, start)
            let text = "Duo call frame \(index)"
            try await voice.sendImageFrame(jpegData: frame, triggerResponse: false)
            try socket.deliver(["type": "response.output_audio_transcript.done", "item_id": "turn-\(index)", "transcript": text])
            try await eventually { voice.transcript.lines.last?.text == text }
            XCTAssertEqual(voice.state.sentImageFrameCount, index + 1)
            XCTAssertEqual(socket.types.filter { $0 == "session.update" }.count, 1)
        }
        host.dismiss(animated: false)
    }

    func testPausedTimeDoesNotCountTowardConversation() {
        let state = LiveVoiceCallState()
        let start = Date(timeIntervalSince1970: 500)
        state.connectedAt = start
        state.pauseClock(at: start.addingTimeInterval(8))
        XCTAssertEqual(state.elapsed(at: start.addingTimeInterval(900)), 8)
        state.resumeClock(at: start.addingTimeInterval(910))
        XCTAssertEqual(state.elapsed(at: start.addingTimeInterval(915)), 13)
    }

    func testLocalDuckingAndCleanTurnAdaptation() {
        var gate = PracticeMicrophoneGate()
        let samples = [Int16](repeating: 2000, count: 1920).withUnsafeBytes { Data($0) }
        XCTAssertNil(gate.process(samples, speakerAudible: true))
        XCTAssertTrue(gate.shouldDuck)
        gate.reset()
        XCTAssertFalse(gate.shouldDuck)
        let audio = VoiceProcessingAudioIO()
        for _ in 0..<5 {
            audio.beginItem()
            audio.enqueue(samples)
            audio.finishEnqueuing()
            audio.setDucked(true)
            var output = [Int16](repeating: 0, count: 1920)
            output.withUnsafeMutableBytes { audio.render(into: $0.baseAddress!, count: $0.count) }
            XCTAssertEqual(output.last, 500)
        }
        audio.beginItem()
        XCTAssertEqual(audio.reserveMilliseconds, 160)
        audio.setDucked(false)
        audio.enqueue(samples)
        audio.finishEnqueuing()
        var output = [Int16](repeating: 0, count: 1920)
        output.withUnsafeMutableBytes { audio.render(into: $0.baseAddress!, count: $0.count) }
        XCTAssertEqual(output.last, 2000)
    }

    func testTextInsideMutedCallAndPause() async throws {
        try await withVoice(tapToTalk: false) { voice, socket, _ in
            voice.setMuted(true)
            let sent = await voice.sendText("   Sent while muted  ")
            XCTAssertTrue(sent)
            XCTAssertEqual(Array(socket.types.suffix(2)), ["conversation.item.create", "response.create"])
            XCTAssertTrue(voice.state.muted)
            XCTAssertEqual(voice.transcript.lines.first?.text, "Sent while muted")
            let generation = voice.state.phase.generation
            voice.pauseForInterruption()
            XCTAssertFalse(voice.state.isReadyForSpeech)
            XCTAssertTrue(voice.state.isRunning)
            XCTAssertNil(voice.transport.socket)
            XCTAssertNotEqual(voice.state.phase.generation, generation)
            let blocked = await voice.sendText("paused")
            XCTAssertFalse(blocked)
            XCTAssertEqual(voice.transcript.lines.count, 1)
        }
    }

    func testSpeakerRestrictionClearsEvenWhileManualModeIsActive() {
        let state = LiveVoiceCallState()
        state.phase = .active(generation: UUID())
        XCTAssertTrue(state.updateSpeakerRestriction(true))
        state.usesTapTurns = true
        XCTAssertFalse(state.updateSpeakerRestriction(false))
        XCTAssertFalse(state.speakerRequiresTapTurns)
        XCTAssertTrue(state.usesTapTurns)
    }

    func testFirstSyllableDuringManualCancellationIsBufferedButNotSentUntilSubmit() async throws {
        try await withVoice(tapToTalk: true) { voice, socket, mic in
            try socket.deliver(["type": "response.created", "response": ["id": "opening"]])
            try await eventually { voice.state.manualTurn == .idle }
            socket.holdCancellation.withLock { $0 = true }
            defer { socket.holdCancellation.withLock { $0 = false } }
            let start = Task { await voice.beginManualTurn() }
            try await eventually { socket.types.contains("response.cancel") }
            let onset = Data(repeating: 42, count: 6000)
            mic.yield(onset)
            try await eventually { voice.turns.hasBufferedAudio }
            XCTAssertEqual(voice.state.manualTurn, .preparing)
            XCTAssertFalse(socket.types.contains("input_audio_buffer.append"))
            socket.holdCancellation.withLock { $0 = false }
            await start.value
            await voice.submitManualTurn()
            XCTAssertEqual(socket.events.compactMap { $0["audio"] as? String }, [onset.base64EncodedString()])
        }
    }

    func testMutedTapAndReplyDeadline() async throws {
        try await withVoice(tapToTalk: true) { voice, socket, mic in
            try socket.deliver(["type": "response.created", "response": ["id": "opening"]])
            try await eventually { voice.state.manualTurn == .idle }
            voice.setMuted(true)
            await voice.beginManualTurn()
            XCTAssertEqual(voice.state.manualTurn, .idle)
            XCTAssertFalse(socket.types.contains("response.cancel"))
            voice.setMuted(false)
            await voice.beginManualTurn()
            mic.yield(Data(repeating: 1, count: 12000))
            try await eventually { voice.turns.hasBufferedAudio }
            voice.turns.replyTimeout = .milliseconds(60)
            await voice.submitManualTurn()
            XCTAssertEqual(voice.state.manualTurn, .waiting)
            try await eventually { voice.state.canStartManualTurn }
            await voice.beginManualTurn()
            XCTAssertEqual(voice.state.manualTurn, .recording)
            XCTAssertEqual(socket.types.filter { $0 == "input_audio_buffer.commit" }.count, 1)
        }
    }

    func testEndingManualPracticeDiscardsUnsubmittedAudio() async throws {
        try await withVoice(tapToTalk: true) { voice, socket, mic in
            await voice.beginManualTurn()
            var captured = false
            voice.observeMicrophone = { _ in captured = true }
            mic.yield(Data(repeating: 1, count: 12000))
            try await eventually { captured }
            await voice.finishPractice()
            XCTAssertFalse(socket.types.contains("input_audio_buffer.append"))
            XCTAssertFalse(socket.types.contains("input_audio_buffer.commit"))
        }
    }

    func testManualInterruptionGatesMicrophoneAndWaitsForLastTranscript() async throws {
        try await withVoice(tapToTalk: true) { voice, socket, mic in
            let setup = try XCTUnwrap(socket.events.first?["session"] as? [String: Any])
            XCTAssertTrue((setup["instructions"] as? String)?.contains("CEFR B1") == true)
            let formats = try XCTUnwrap(setup["audio"] as? [String: Any])
            let config = try XCTUnwrap(formats["input"] as? [String: Any])
            let transcription = try XCTUnwrap(config["transcription"] as? [String: String])
            XCTAssertEqual(transcription["model"], LiveVoicePolicy.practiceTranscriptionModel)
            XCTAssertTrue(transcription["prompt"]?.contains("English") == true)
            XCTAssertTrue(config["turn_detection"] is NSNull)
            try socket.deliver(["type": "response.created", "response": ["id": "opening"]])
            let quiet = Data(repeating: 0, count: 96_000).base64EncodedString()
            try socket.deliver(["type": "response.output_audio.delta", "response_id": "opening", "item_id": "greeting", "delta": quiet])
            try await eventually { voice.outputAudioFrames >= 48_000 }
            var captured = 0
            voice.observeMicrophone = { _ in captured += 1 }
            mic.yield(Data(repeating: 1, count: 6_000))
            try await eventually { captured == 1 }
            XCTAssertFalse(socket.types.contains("input_audio_buffer.append"))
            await voice.beginManualTurn()
            XCTAssertEqual(voice.state.manualTurn, .recording)
            XCTAssertEqual(voice.state.interruptedPlaybackCount, 1)
            XCTAssertEqual(Array(socket.types.suffix(2)), ["response.cancel", "conversation.item.truncate"])
            // A delta already in flight at the time of cancellation must not play during the learner's turn.
            try socket.deliver(["type": "response.output_audio.delta", "response_id": "opening", "item_id": "late", "delta": quiet])
            try socket.deliver(["type": "response.done", "response": ["id": "opening"]])
            let spoken = Data(repeating: 2, count: 12_000)
            mic.yield(spoken)
            try await eventually { captured == 2 }
            await voice.submitManualTurn()
            let createdBeforeFinishing = socket.types.filter { $0 == "response.create" }.count
            XCTAssertEqual(createdBeforeFinishing, 2)
            let end = Task { await voice.finishPractice() }
            try await eventually { socket.types.contains("input_audio_buffer.commit") }
            let appends = socket.events.filter { $0["type"] as? String == "input_audio_buffer.append" }
            XCTAssertEqual(appends.count, 1)
            XCTAssertEqual(appends.first?["audio"] as? String, spoken.base64EncodedString())
            XCTAssertEqual(socket.types.filter { $0 == "response.create" }.count, createdBeforeFinishing)
            try socket.deliver(["type": "input_audio_buffer.committed", "item_id": "learner"])
            try socket.deliver(["type": "conversation.item.input_audio_transcription.completed", "item_id": "learner", "transcript": "Yesterday I go."])
            await end.value
            XCTAssertEqual(voice.transcript.lines.filter { $0.role == .user }.map(\.text), ["Yesterday I go."])
            XCTAssertFalse(voice.transcript.incompleteTranscript)
            XCTAssertFalse(voice.state.isRunning)
            XCTAssertEqual(voice.outputAudioFrames, 48_000)
        }
    }

    func testLongManualTurnWaitsForExplicitSendAndShortTapDoesNotCommit() async throws {
        try await withVoice(tapToTalk: true) { voice, socket, mic in
            try socket.deliver(["type": "response.created", "response": ["id": "opening"]])
            try socket.deliver(["type": "response.done", "response": ["id": "opening"]])
            try await eventually { voice.state.manualTurn == .idle }
            await voice.beginManualTurn()
            await voice.submitManualTurn()
            XCTAssertFalse(socket.types.contains("input_audio_buffer.commit"))
            await voice.beginManualTurn()
            mic.yield(Data(repeating: 1, count: 24_000 * 2 * 61))
            try await eventually { voice.state.status == String(localized: "已录满一分钟，点「说完了」发送。") }
            XCTAssertEqual(voice.state.manualTurn, .recording)
            XCTAssertFalse(socket.types.contains("input_audio_buffer.append"))
            await voice.submitManualTurn()
            XCTAssertEqual(socket.types.filter { $0 == "input_audio_buffer.commit" }.count, 1)
        }
    }

    func testSwitchingFromHandsFreeKeepsSessionAndCommitsExactlyOneManualReply() async throws {
        try await withVoice(tapToTalk: false, model: "gpt-realtime") { voice, socket, mic in
            try socket.deliver(["type": "input_audio_buffer.speech_started", "item_id": "automatic"])
            var captured = 0
            voice.observeMicrophone = { _ in captured += 1 }
            let samples = Data(repeating: 3, count: 8_000)
            mic.yield(samples)
            try await eventually { socket.types.contains("input_audio_buffer.append") }
            let switching = Task { await voice.switchToTapTurns() }
            try await eventually { voice.state.changingTurnMode }
            try socket.deliver(["type": "input_audio_buffer.committed", "item_id": "automatic"])
            try socket.deliver(["type": "conversation.item.input_audio_transcription.completed", "item_id": "automatic", "transcript": "Hello."])
            await switching.value
            XCTAssertTrue(voice.state.usesTapTurns)
            XCTAssertEqual(socket.types.filter { $0 == "session.update" }.count, 2)
            XCTAssertEqual(socket.types.filter { $0 == "response.create" }.count, 1)
            let updates = socket.events.filter { $0["type"] as? String == "session.update" }
            let config = try XCTUnwrap(updates.first?["session"] as? [String: Any])
            let audio = try XCTUnwrap(config["audio"] as? [String: Any])
            let settings = try XCTUnwrap(audio["input"] as? [String: Any])
            XCTAssertEqual((settings["turn_detection"] as? [String: Any])?["type"] as? String, "semantic_vad")
            try await eventually { voice.transcript.lines.contains { $0.text == "Hello." } }
            await voice.beginManualTurn()
            try socket.deliver(["type": "response.created", "response": ["id": "late-automatic"]])
            try await eventually { socket.events.contains { $0["type"] as? String == "response.cancel" && $0["response_id"] as? String == "late-automatic" } }
            try socket.deliver(["type": "response.output_audio.delta", "item_id": "stale", "response_id": "late-automatic",
                                "delta": samples.base64EncodedString()])
            try socket.deliver(["type": "response.output_audio_transcript.delta", "item_id": "stale",
                                "response_id": "late-automatic", "delta": "Stale reply"])
            try socket.deliver(["type": "response.done", "response": ["id": "late-automatic"]])
            mic.yield(samples)
            try await eventually { captured == 2 }
            await voice.submitManualTurn()
            XCTAssertEqual(Array(socket.types.suffix(3)), ["input_audio_buffer.append", "input_audio_buffer.commit", "response.create"])
            try socket.deliver(["type": "input_audio_buffer.committed", "item_id": "manual"])
            try socket.deliver(["type": "conversation.item.input_audio_transcription.completed", "item_id": "manual", "transcript": "A small coffee, please."])
            try socket.deliver(["type": "response.created", "response": ["id": "coffee"]])
            try socket.deliver(["type": "response.output_audio_transcript.delta", "item_id": "barista", "response_id": "coffee", "delta": "Of course."])
            try await eventually { voice.transcript.lines.contains { $0.text == "Of course." } }
            try socket.deliver(["type": "response.output_audio_transcript.done", "item_id": "barista", "response_id": "coffee", "transcript": "Of course. One coffee."])
            try await eventually { voice.transcript.lines.contains { $0.text == "Of course. One coffee." } }
            await voice.finishPractice()
            XCTAssertEqual(voice.outputAudioFrames, 0)
            XCTAssertFalse(voice.transcript.lines.contains { $0.text == "Stale reply" })
            XCTAssertEqual(voice.transcript.lines.filter { $0.role == .user }.map(\.text), ["Hello.", "A small coffee, please."])
        }
    }

    func testReviewQuotesOnlyOriginalLearnerTurnsAndReusesScheduledExpressionOnce() async throws {
        let db = try container()
        let spec = ModelSpec(id: "reviewer")
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAIResponses, baseURL: "https://api.openai.com/v1", models: [spec])
        db.mainContext.insert(provider)
        let accepted = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        defer { AppCompliance.setAcceptedAIDisclosure(accepted) }
        let profile = PracticeProfile()
        let plan = PracticeLesson(profile: profile, providerID: provider.id, reviewModelID: spec.id, targets: [])
        let first = LiveVoiceLine(role: .user, text: "Yesterday I go to the store.")
        let chat = try LanguagePractice.saveTranscript([.init(role: .assistant, text: "Tutor-only text"), first], model: "realtime",
                                                      lesson: plan, in: db.mainContext)
        let later = ChatMessage(role: .user, content: "Added after the call", sortIndex: 2)
        db.mainContext.insert(later)
        later.conversation = chat
        let output = #"{"cards":[{"source":1,"quote":"Yesterday I go","expression":"Yesterday I went","note":"过去发生的事情用 went。"},{"source":1,"quote":"Tutor-only text","expression":"hi","note":"wrong source"}]}"#
        let model = TaskModel(provider: provider, spec: spec) { request in
            XCTAssertNotNil(request.schemaObject)
            XCTAssertTrue(request.messages[0].content.contains("Yesterday I go"))
            XCTAssertFalse(request.messages[0].content.contains("Tutor-only"))
            XCTAssertFalse(request.messages[0].content.contains("after the call"))
            return AsyncThrowingStream { $0.yield(.contentDelta(output)); $0.finish() }
        }
        try await LanguagePractice.review(chat, using: model, helpLanguage: "zh-Hans")
        let reviewCharge = try XCTUnwrap(db.mainContext.fetch(FetchDescriptor<RequestRecord>()).first { $0.kind == .practiceReview })
        XCTAssertEqual(reviewCharge.conversationID, chat.id)
        let fresh = ModelContext(db)
        let reopened = try XCTUnwrap(fresh.fetch(FetchDescriptor<Conversation>()).first)
        let card = try XCTUnwrap(LanguagePractice.cards(in: reopened).first)
        XCTAssertEqual(card.messageID, first.id)
        XCTAssertEqual(card.quote, "Yesterday I go")
        XCTAssertEqual(LanguagePractice.cards(in: reopened).count, 1)
        XCTAssertTrue(LanguagePractice.dueTargets(in: [chat], language: "en", providerID: provider.id).isEmpty)
        let now = Date()
        try LanguagePractice.setScheduled(true, cardID: card.id, in: chat, now: now)
        let targets = LanguagePractice.dueTargets(in: [chat], language: "en", providerID: provider.id, now: now)
        XCTAssertTrue(LanguagePractice.dueTargets(in: [chat], language: "ja", providerID: provider.id, now: now).isEmpty)
        XCTAssertTrue(LanguagePractice.dueTargets(in: [chat], language: "en", providerID: UUID(), now: now).isEmpty)
        let target = try XCTUnwrap(targets.first)
        var next = plan
        next.targets = targets
        let instructions = next.profile.instructions(targets: targets, helpLanguage: "zh-Hans")
        XCTAssertTrue(instructions.contains(target.expression))
        XCTAssertFalse(instructions.contains(first.text))
        let secondChat = try LanguagePractice.saveTranscript([.init(role: .user, text: "Yesterday I went to a new hotel.")],
                                                            model: "realtime", lesson: next, in: db.mainContext)
        try LanguagePractice.rate(target, recalled: true, in: secondChat, now: now)
        try LanguagePractice.rate(target, recalled: false, in: secondChat, now: now)
        let scheduled = try XCTUnwrap(LanguagePractice.cards(in: chat).first)
        XCTAssertEqual(scheduled.successes, 1)
        XCTAssertGreaterThan(try XCTUnwrap(scheduled.due), now)
        XCTAssertEqual(secondChat.assistanceSettings.voicePractice?.targets.first?.recalled, true)
        XCTAssertTrue(LanguagePractice.dueTargets(in: [chat, secondChat], language: "en", providerID: provider.id, now: now).isEmpty)
        let backup = BackupService.snapshot(chat, forExport: true)
        XCTAssertEqual(backup.messages.first { $0.id == card.id }?.assistanceMetadata?.practiceCard?.expression, card.expression)
        let cleared = try BackupService.clearMessages(in: chat, context: db.mainContext)
        XCTAssertTrue(LanguagePractice.cards(in: chat).isEmpty)
        try BackupService.undoClear(cleared, in: db.mainContext)
        XCTAssertEqual(LanguagePractice.cards(in: chat).map(\.id), [first.id])
    }

    func testPausedLessonResumesWithConfirmedDialogueAndAccountsForEachBilledEventOnce() async throws {
        let db = try container(), ctx = db.mainContext
        var spec = ModelSpec(id: "fixture-realtime")
        spec.inputPricePerMillion = 2; spec.outputPricePerMillion = 4; spec.cacheReadPricePerMillion = 1
        spec.audioRates = .init(input: 10, output: 20, cachedInput: 3)
        spec.priceCurrency = "USD"
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAIResponses, baseURL: "https://api.openai.com/v1", models: [spec])
        ctx.insert(provider)
        let plan = PracticeLesson(profile: PracticeProfile(), providerID: provider.id, reviewModelID: "", targets: [])
        let first = try PracticeCall(provider: provider, model: spec.id, lesson: plan, resuming: nil, in: ctx)
        let start = Date(timeIntervalSince1970: 1000)
        first.connected(at: start)
        let tutor = LiveVoiceLine(role: .assistant, text: "unheard tutor ending", itemOrder: 1, isFinal: true)
        let learner = LiveVoiceLine(role: .user, text: "I ordered tea", itemOrder: 0, isFinal: true)
        try first.checkpoint([tutor], incomplete: false, tapToTalk: nil, interrupted: [], now: start)
        try first.checkpoint([learner, tutor, .init(role: .assistant, text: "delta only")], incomplete: false, tapToTalk: true, interrupted: [tutor.id], now: start)
        XCTAssertEqual(first.chat.sortedMessages.map(\.id), [learner.id, tutor.id])
        let reported: [String: Any] = ["input_tokens": 30, "output_tokens": 20,
            "input_token_details": ["audio_tokens": 10, "cached_tokens": 8, "cached_tokens_details": ["audio_tokens": 3]],
            "output_token_details": ["audio_tokens": 12]]
        try first.meter("response-1", kind: .practiceVoice)
        try first.meter("response-1", kind: .practiceVoice, usage: reported, status: .cancelled)
        try first.meter("response-1", kind: .practiceVoice, usage: reported, status: .cancelled)
        try first.meter("item-1", kind: .practiceTranscription, usage: ["type": "duration", "seconds": 4.5], status: .succeeded)
        try first.meter("response-2", kind: .practiceVoice)
        try first.close(LiveVoiceRuntime(), completed: false, now: start.addingTimeInterval(12))
        let fresh = ModelContext(db)
        let reopened = try XCTUnwrap(fresh.fetch(FetchDescriptor<Conversation>()).first)
        let lesson = try XCTUnwrap(reopened.assistanceSettings.voicePractice)
        XCTAssertEqual(lesson.callSeconds, 12); XCTAssertEqual(lesson.isResumable, true)
        let charges = try fresh.fetch(FetchDescriptor<RequestRecord>())
        XCTAssertEqual(charges.count, 3)
        let metered = try XCTUnwrap(charges.first { $0.status == .cancelled })
        XCTAssertEqual(try XCTUnwrap(metered.estimatedCost), 386.0 / 1_000_000, accuracy: 0.000000001)
        XCTAssertEqual(metered.snapshot.practiceMeter?.audioInput, 10)
        XCTAssertNil(charges.first { $0.status == .interrupted }?.estimatedCost)
        XCTAssertEqual(charges.first { $0.kind == .practiceTranscription }?.practiceMeter?.seconds, 4.5)
        let backup = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now, appVersion: "test", providers: [], presets: [],
                                   conversations: [BackupService.snapshot(reopened, forExport: true)], requests: charges.map(\.snapshot))
        let restored = try container()
        _ = try BackupService.apply(BackupService.decode(BackupService.encode(backup)), to: restored.mainContext)
        let restoredCharge = try XCTUnwrap(restored.mainContext.fetch(FetchDescriptor<RequestRecord>()).first { $0.id == metered.id })
        XCTAssertEqual(restoredCharge.estimatedCost, metered.estimatedCost)
        let resumed = try PracticeCall(provider: provider, model: spec.id, lesson: lesson, resuming: reopened, in: fresh)
        XCTAssertTrue(resumed.instructions.contains(learner.text)); XCTAssertFalse(resumed.instructions.contains(tutor.text))
        XCTAssertThrowsError(try PracticeCall(provider: provider, model: spec.id, lesson: lesson, resuming: first.chat, in: ctx))
        let later = start.addingTimeInterval(3600)
        resumed.connected(at: later)
        try resumed.close(LiveVoiceRuntime(), completed: true, now: later.addingTimeInterval(3))
        XCTAssertEqual(reopened.assistanceSettings.voicePractice?.callSeconds, 15)
        XCTAssertEqual(reopened.assistanceSettings.voicePractice?.isResumable, false)
        XCTAssertEqual(try fresh.fetchCount(FetchDescriptor<Conversation>()), 1)
        XCTAssertEqual(reopened.sortedMessages.map(\.id), [learner.id, tutor.id])
    }

    func testLiveEventsPersistBeforeDisconnectionAndDoNotDoubleCount() async throws {
        var lesson: PracticeCall?
        try await withVoice(tapToTalk: true, observeLesson: { lesson = $0 }) { voice, socket, _ in
            let chat = try XCTUnwrap(lesson?.chat)
            let ctx = try XCTUnwrap(chat.modelContext)
            try socket.deliver(["type": "response.created", "response": ["id": "r1"]])
            try socket.deliver(["type": "response.output_audio_transcript.done", "item_id": "t", "transcript": "Tea or coffee?"])
            let reply: [String: Any] = ["id":"r1", "status":"completed", "usage":["input_tokens":30, "output_tokens":13, "output_token_details":["audio_tokens":10]] as [String: Any]]
            try socket.deliver(["type": "response.done", "response": reply])
            try socket.deliver(["type": "response.done", "response": reply])
            try socket.deliver(["type":"input_audio_buffer.committed", "item_id":"u"])
            try socket.deliver(["type":"conversation.item.input_audio_transcription.completed", "item_id":"u",
                                "transcript":"Tea please", "usage":["type":"tokens", "input_tokens":9, "output_tokens":3] as [String: Any]])
            try await eventually { chat.sortedMessages.count == 2 }
            let reopened = try XCTUnwrap(ModelContext(ctx.container).fetch(FetchDescriptor<Conversation>()).first)
            XCTAssertEqual(reopened.sortedMessages.map(\.content), ["Tea or coffee?", "Tea please"])
            try socket.deliver(["type": "input_audio_buffer.speech_started", "item_id":"lost"])
            try await eventually { chat.assistanceSettings.voicePractice?.pendingTranscription == true }
            voice.stop()
            XCTAssertEqual(chat.assistanceSettings.voicePractice?.isResumable, true)
            XCTAssertEqual(chat.assistanceSettings.voicePractice?.incompleteTranscript, true)
            let charges = try ctx.fetch(FetchDescriptor<RequestRecord>())
            XCTAssertEqual(charges.count, 2)
            XCTAssertEqual(charges.first { $0.kind == .practiceVoice }?.practiceMeter?.audioOutput, 10)
            XCTAssertEqual(charges.first { $0.kind == .practiceTranscription }?.promptTokens, 9)
        }
    }

    func testGroundingRejectsUnknownQuotesAndDuplicateSources() throws {
        let turns = [LanguagePractice.Turn(id: UUID(), text: "Un café, por favor.")]
        let invalid = #"{"cards":[{"source":2,"quote":"Un café","expression":"un café","note":"out of range"},{"source":1,"quote":"invented","expression":"café","note":"unheard"}]}"#
        XCTAssertThrowsError(try LanguagePractice.validatedCards(from: invalid, turns: turns))
        XCTAssertTrue(try LanguagePractice.validatedCards(from: #"{"cards":[]}"#, turns: turns).isEmpty)
        XCTAssertNil(try JSONDecoder().decode(AssistanceSettings.self, from: Data("{}".utf8)).voicePractice)
        XCTAssertNil(try JSONDecoder().decode(AssistanceMetadata.self, from: Data("{}".utf8)).practiceCard)
    }
}

extension LanguagePracticeTests {
    func testRealtimeMicrophoneApprovalIsSpecificToTheCurrentAccount() async throws {
        let database = try container()
        let provider = ProviderConfig(name: "Voice fixture", protocolType: .openAIResponses,
                                      baseURL: "https://api.openai.com/v1", models: [ModelSpec(id: "voice-fixture")])
        database.mainContext.insert(provider)
        try database.mainContext.save()
        let hadConsent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        defer {
            KeychainService.shared.deleteAPIKey(for: provider.credentialID)
            AppCompliance.setAcceptedAIDisclosure(hadConsent)
        }
        XCTAssertTrue(KeychainService.shared.saveAPIKey("fixture-account-one", for: provider.credentialID))
        let input = AsyncStream<Data>.makeStream()
        let socket = PracticeSocketFixture()
        var connections = 0
        let voice = LiveVoiceRuntime(pcmInput: input.stream, makeSocket: { _, _ in
            connections += 1
            return socket
        })
        defer { input.continuation.finish(); voice.stop() }
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "voice-fixture", coaching: false)
        await voice.start(provider: provider, model: "voice-fixture", approval: approval)
        XCTAssertEqual(connections, 0)

        AppCompliance.acceptAutomaticRecipients([approval.scope])
        XCTAssertTrue(KeychainService.shared.saveAPIKey("fixture-account-two", for: provider.credentialID))
        await voice.start(provider: provider, model: "voice-fixture", approval: approval)
        XCTAssertEqual(connections, 0)
        XCTAssertFalse(voice.state.isRunning)

        let newApproval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "voice-fixture", coaching: false)
        AppCompliance.acceptAutomaticRecipients([newApproval.scope])
        await voice.start(provider: provider, model: "voice-fixture", approval: newApproval)
        XCTAssertEqual(connections, 1)
    }

    func testInChatVoiceSeedsScopedHistoryInterruptsAndContinuesOriginalBranch() async throws {
        let db = try container()
        let context = db.mainContext
        let provider = ProviderConfig(name: "Voice fixture", protocolType: .openAIResponses, baseURL: "https://api.openai.com/v1",
                                      models: [ModelSpec(id: "text-fixture")])
        context.insert(provider)
        let textTarget = provider.makeTarget(for: ModelSpec(id: "text-fixture"))
        let chat = Conversation(systemPrompt: "Coach", primaryTarget: textTarget)
        context.insert(chat)
        func add(_ text: String, parent: UUID, role: MessageRole = .user) -> ChatMessage {
            let message = ChatMessage(role: role, content: text, sortIndex: chat.nextMessageSortIndex())
            message.parentMessageID = parent
            message.conversation = chat
            context.insert(message)
            chat.activeLeafMessageID = message.id
            return message
        }
        let old = add("Old topic", parent: ConversationTree.virtualRootID)
        let divider = add("", parent: old.id, role: .system)
        divider.assistanceMetadata.isContextDivider = true
        let sibling = add("Private sibling", parent: divider.id)
        let hidden = add("Excluded", parent: divider.id)
        hidden.assistanceMetadata.isExcludedFromContext = true
        let current = add("Help me rehearse", parent: hidden.id)
        let enabled = PersonalMemory(content: "Explain slowly")
        let disabled = PersonalMemory(content: "Disabled", isEnabled: false)
        let outside = PersonalMemory(content: "Outside scope")
        for memory in [enabled, disabled, outside] { context.insert(memory) }
        chat.assistanceSettings.usePersonalMemory = true
        chat.assistanceSettings.scopedMemoryIDs = [enabled.id, disabled.id]
        try context.save()
        let target = provider.makeTarget(for: ModelSpec(id: "voice-fixture"))
        let seed = ConversationVoiceContext(chat: chat, target: target, omitMemory: false, selectedIDs: nil, context: context)
        XCTAssertEqual(seed.history.map(\.text), [current.content])
        XCTAssertTrue(seed.instructions.contains(enabled.content))
        XCTAssertFalse(seed.instructions.contains(disabled.content))
        XCTAssertFalse(seed.instructions.contains(outside.content))
        let coachOnly = PromptTemplateEngine.renderChatSystemPrompt("Coach", target: target)
        XCTAssertEqual(ConversationVoiceContext(chat: chat, target: target, omitMemory: true, selectedIDs: nil, context: context).instructions, coachOnly)
        XCTAssertEqual(ConversationVoiceContext(chat: chat, target: target, omitMemory: false, selectedIDs: [], context: context).instructions, coachOnly)

        let consent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        XCTAssertTrue(KeychainService.shared.saveAPIKey("synthetic-voice", for: provider.credentialID))
        defer {
            KeychainService.shared.deleteAPIKey(for: provider.credentialID)
            AppCompliance.setAcceptedAIDisclosure(consent)
        }
        let input = AsyncStream<Data>.makeStream(), socket = PracticeSocketFixture()
        let voice = LiveVoiceRuntime(pcmInput: input.stream, makeSocket: { _, _ in socket })
        let writer = ConversationVoiceWriter(chat: chat, target: target, context: context)
        voice.checkpoint = { lines in try writer.save(lines) }
        defer { input.continuation.finish(); voice.stop() }
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: target.modelID, coaching: false)
        AppCompliance.acceptAutomaticRecipients([approval.scope])
        await voice.start(provider: provider, model: target.modelID, approval: approval, chatContext: seed)
        try await eventually { voice.state.isReadyForSpeech }
        XCTAssertEqual(socket.types.prefix(2), ["session.update", "conversation.item.create"])
        XCTAssertEqual((socket.events.first?["session"] as? [String: Any])?["instructions"] as? String, seed.instructions)
        let item = try XCTUnwrap(socket.events[1]["item"] as? [String: Any])
        XCTAssertEqual((item["content"] as? [[String: String]])?.first?["text"], current.content)
        XCTAssertFalse(socket.types.contains("response.create"))

        try socket.deliver(["type": "input_audio_buffer.speech_started", "item_id": "q"])
        try socket.deliver(["type": "input_audio_buffer.committed", "item_id": "q"])
        try socket.deliver(["type": "conversation.item.input_audio_transcription.delta", "item_id": "q", "delta": "How"])
        try socket.deliver(["type": "response.output_audio_transcript.delta", "item_id": "a", "delta": "Begin"])
        try await eventually { voice.transcript.lines.map(\.text) == ["How", "Begin"] }
        try socket.deliver(["type": "response.output_audio_transcript.done", "item_id": "a", "transcript": "Begin with your name"])
        try socket.deliver(["type": "response.output_audio.delta", "item_id": "a",
                            "delta": Data(repeating: 0, count: 96_000).base64EncodedString()])
        try socket.deliver(["type": "input_audio_buffer.speech_started", "item_id": "q2"])
        try await eventually { socket.types.contains("conversation.item.truncate") }
        try socket.deliver(["type": "conversation.item.input_audio_transcription.completed", "item_id": "q", "transcript": "How do I start?"])
        try socket.deliver(["type": "response.output_audio_transcript.delta", "item_id": "a", "delta": "STALE"])
        try socket.deliver(["type": "input_audio_buffer.committed", "item_id": "q2"])
        try socket.deliver(["type": "conversation.item.input_audio_transcription.completed", "item_id": "q2", "transcript": "Shorter, please"])
        try await eventually { voice.transcript.lines.last?.text == "Shorter, please" }
        try socket.deliver(["type": "response.output_audio_transcript.done", "item_id": "b", "transcript": "Say hello."])
        try await eventually { voice.transcript.lines.last?.text == "Say hello." }
        await voice.finishWithTranscript()
        try writer.save(voice.transcript.lines, ending: true)
        try writer.save(voice.transcript.lines, ending: true)
        let active = ConversationTree.activeMessages(in: chat)
        XCTAssertEqual(active.suffix(4).map(\.id), voice.transcript.lines.map(\.id))
        XCTAssertEqual(chat.sortedMessages.suffix(4).map(\.id), voice.transcript.lines.map(\.id))
        XCTAssertEqual(active.suffix(4).first?.parentMessageID, current.id)
        XCTAssertFalse(active.contains { $0.id == sibling.id })
        let spoken = try XCTUnwrap(active.first { $0.role == .assistant })
        XCTAssertTrue(spoken.assistanceMetadata.isExcludedFromContext)
        XCTAssertFalse(spoken.content.contains("STALE"))
        XCTAssertEqual(spoken.modelID, target.modelID)
        XCTAssertEqual(chat.primaryTarget, textTarget)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Conversation>()), 1)
        let history = PromptAssembler.buildPromptHistory(messages: active, limit: chat.contextMessageLimit)
        XCTAssertEqual(history.map(\.content), [current.content, "How do I start?", "Shorter, please", "Say hello."])
        let requests = OSAllocatedUnfairLock(initialState: [LLMChatRequest]())
        let engine = ChatRuntime { request in
            requests.withLock { $0.append(request) }
            return AsyncThrowingStream { stream in
                stream.yield(.contentDelta("Of course."))
                stream.yield(.done)
                stream.finish()
            }
        }
        XCTAssertEqual(engine.turns.sendUserMessage(text: "Now summarize.", attachments: [], in: chat,
                                                    providers: [provider], context: context), .sent)
        try await eventually { !engine.sessions.isGenerating(in: chat.id) }
        let request = try XCTUnwrap(requests.withLock { $0.first })
        XCTAssertEqual(request.modelID, textTarget.modelID)
        XCTAssertEqual(request.messages.map(\.content), history.map(\.content) + ["Now summarize."])
        XCTAssertEqual(ConversationTree.activeMessages(in: chat).last?.content, "Of course.")

    }

    func testOrdinaryVoiceHistoryAndMemoryRestoreForAnotherModel() throws {
        let sourceDB = try container()
        let context = sourceDB.mainContext
        let provider = ProviderConfig(name: "Source fixture", protocolType: .openAIResponses,
                                      baseURL: "https://api.openai.com/v1", models: [ModelSpec(id: "text-fixture")])
        let textTarget = provider.makeTarget(for: ModelSpec(id: "text-fixture"))
        let voiceTarget = provider.makeTarget(for: ModelSpec(id: "voice-fixture"))
        context.insert(provider)
        let chat = Conversation(systemPrompt: "Coach", primaryTarget: textTarget)
        context.insert(chat)
        let sibling = ChatMessage(role: .user, content: "A separate branch", sortIndex: 0)
        let current = ChatMessage(role: .user, content: "Let's talk.", sortIndex: 1)
        for message in [sibling, current] {
            message.conversation = chat
            message.parentMessageID = ConversationTree.virtualRootID
            context.insert(message)
        }
        chat.activeLeafMessageID = current.id
        let enabled = PersonalMemory(content: "Explain slowly")
        let outside = PersonalMemory(content: "Not for this chat")
        context.insert(enabled)
        context.insert(outside)
        chat.assistanceSettings.usePersonalMemory = true
        chat.assistanceSettings.scopedMemoryIDs = [enabled.id]
        try context.save()
        let writer = ConversationVoiceWriter(chat: chat, target: voiceTarget, context: context,
                                              selectedMemoryIDs: [enabled.id])
        try writer.save([
            LiveVoiceLine(role: .user, text: "How do I start?", isFinal: true),
            LiveVoiceLine(role: .assistant, text: "An interrupted reply", interrupted: true),
            LiveVoiceLine(role: .assistant, text: "Say hello.", isFinal: true)
        ], ending: true)

        // The identity and history belong to the conversation, not to either voice account.
        let portable = try BackupService.makeArchive(context: context, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let expectedMemoryIDs = Set([enabled.id, outside.id])
        XCTAssertEqual(Set(try XCTUnwrap(portable.memories).map(\.id)), expectedMemoryIDs, "Archive must include all local memories")
        let restoredDB = try container()
        let restoredContext = restoredDB.mainContext
        let existingChat = Conversation(title: "Keep local conversation")
        let existingID = existingChat.id
        restoredContext.insert(existingChat)
        try restoredContext.save()
        let backup = try BackupService.decode(BackupService.encode(portable))
        guard case .full(let archive) = backup else { return XCTFail("Expected full backup") }
        XCTAssertEqual(Set(try XCTUnwrap(archive.memories).map(\.id)), expectedMemoryIDs)
        let summary = try BackupService.apply(backup, to: restoredContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        XCTAssertEqual(summary.memories, expectedMemoryIDs.count)
        let restoredChats = try restoredContext.fetch(FetchDescriptor<Conversation>())
        let restored = try XCTUnwrap(restoredChats.first { $0.id == chat.id })
        XCTAssertTrue(restoredChats.contains { $0.id == existingID })
        XCTAssertEqual(ConversationTree.activeMessages(in: restored).map(\.id),
                       ConversationTree.activeMessages(in: chat).map(\.id))

        let replacement = ProviderConfig(name: "Replacement fixture", protocolType: .openAIResponses,
                                         baseURL: "https://api.openai.com/v1").makeTarget(for: ModelSpec(id: "voice-other"))
        XCTAssertFalse(restored.assistanceSettings.usePersonalMemory)
        let storedIDs = try restoredContext.fetch(FetchDescriptor<PersonalMemory>()).map(\.id)
        XCTAssertTrue(storedIDs.contains(enabled.id))
        XCTAssertTrue(storedIDs.contains(outside.id))
        XCTAssertEqual(restored.assistanceSettings.scopedMemoryIDs, [enabled.id])
        let priorToOptIn = ConversationVoiceContext(chat: restored, target: replacement, omitMemory: false,
                                                     selectedIDs: [enabled.id], context: restoredContext)
        XCTAssertFalse(priorToOptIn.instructions.contains(enabled.content))

        // Import restores the data, never the right to send it to a model.
        restored.assistanceSettings.usePersonalMemory = true
        let resumed = ConversationVoiceContext(chat: restored, target: replacement, omitMemory: false,
                                               selectedIDs: [enabled.id], context: restoredContext)
        XCTAssertTrue(resumed.history.map(\.text).contains("How do I start?"))
        XCTAssertTrue(resumed.instructions.contains(enabled.content))
        XCTAssertFalse(resumed.instructions.contains(outside.content))
        XCTAssertFalse(resumed.history.map(\.text).contains(sibling.content))
        XCTAssertEqual(restored.primaryTarget?.modelID, textTarget.modelID)
    }

    func testVoiceWriterUpdatesConversationPreviewAndIncrementalSearch() async throws {
        let db = try container()
        let context = db.mainContext
        let chat = Conversation()
        context.insert(chat)
        try context.save()
        let provider = ProviderConfig(name: "Voice fixture", protocolType: .openAIResponses, baseURL: "https://api.openai.com/v1")
        let target = provider.makeTarget(for: ModelSpec(id: "voice-fixture"))
        let search = SearchIndexRuntime(databaseURL: nil)
        let indexer = SearchIndexer(index: search)
        let writer = ConversationVoiceWriter(chat: chat, target: target, context: context, searchIndexer: indexer)
        let line = LiveVoiceLine(role: .user, text: "The orchidturn transcript is searchable.", isFinal: true)
        try writer.save([line], ending: true)
        XCTAssertEqual(chat.messageCount, 1)
        XCTAssertEqual(chat.lastMessagePreview, line.text)
        XCTAssertEqual(chat.lastMessageRoleRaw, MessageRole.user.rawValue)
        let deadline = ContinuousClock.now + .seconds(3)
        var hits: [FTSHitRecord] = []
        repeat {
            await indexer.flushNow(in: db)
            hits = try await search.search(query: "orchidturn", entityTypes: [.message])
            if !hits.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        XCTAssertEqual(hits.first?.itemID, line.id.uuidString)
    }

    func testGeminiLiveInChatAndManualPracticeParity() async throws {
        // 1. Verify exact 3:2 24kHz -> 16kHz PCM16 resampling
        let pcm24k = Data(repeating: 4, count: 2_400 * 2) // 100ms at 24kHz
        let pcm16k = PCM16Resampler.downsample24kTo16k(pcm24k)
        XCTAssertEqual(pcm16k.count, 1_600 * 2) // 100ms at 16kHz

        // 2. Verify Gemini Live in-chat session seeds history via initialHistoryInClientContent, streams transcripts, and meters usage
        let db = try container()
        let context = db.mainContext
        let provider = ProviderConfig(
            name: "Gemini Official",
            protocolType: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            models: [ModelSpec(id: "gemini-3.8-live"), ModelSpec(id: "gemini-2.5-flash")]
        )
        context.insert(provider)
        let target = provider.makeTarget(for: ModelSpec(id: "gemini-3.8-live"))
        let chat = Conversation(systemPrompt: "Helpful tutor", primaryTarget: target)
        context.insert(chat)
        let priorMsg = ChatMessage(role: .user, content: "Let's discuss Swift concurrency.", sortIndex: 0)
        priorMsg.parentMessageID = ConversationTree.virtualRootID
        priorMsg.conversation = chat
        context.insert(priorMsg)
        chat.activeLeafMessageID = priorMsg.id
        try context.save()

        let consent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        XCTAssertTrue(KeychainService.shared.saveAPIKey("AIzaSyntheticGeminiKey", for: provider.credentialID))
        defer {
            KeychainService.shared.deleteAPIKey(for: provider.credentialID)
            AppCompliance.setAcceptedAIDisclosure(consent)
        }

        let seed = ConversationVoiceContext(chat: chat, target: target, omitMemory: true, selectedIDs: nil, context: context)
        let input = AsyncStream<Data>.makeStream()
        let socket = PracticeSocketFixture()
        let voice = LiveVoiceRuntime(pcmInput: input.stream, makeSocket: { _, _ in socket })
        let writer = ConversationVoiceWriter(chat: chat, target: target, context: context)
        voice.checkpoint = { lines in try writer.save(lines) }
        defer { input.continuation.finish(); voice.stop() }

        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: "gemini-3.8-live", coaching: false)
        AppCompliance.acceptAutomaticRecipients([approval.scope])
        await voice.start(provider: provider, model: "gemini-3.8-live", approval: approval, tapToTalk: true, chatContext: seed, ledgerConversationID: chat.id)
        try await eventually { !socket.events.isEmpty }
        let setup = try XCTUnwrap(socket.events.first?["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-3.8-live")
        XCTAssertEqual((setup["historyConfig"] as? [String: Bool])?["initialHistoryInClientContent"], true)

        try socket.deliver(["setupComplete": [:] as [String: Any]])
        try await eventually { voice.state.isReadyForSpeech && socket.events.count >= 2 }
        let seededClientContent = try XCTUnwrap(socket.events[1]["clientContent"] as? [String: Any])
        XCTAssertEqual(seededClientContent["turnComplete"] as? Bool, true)

        // Manual tap-to-talk turn on Gemini Live
        await voice.beginManualTurn()
        var micObserved = false
        voice.observeMicrophone = { _ in micObserved = true }
        input.continuation.yield(Data(repeating: 2, count: 8_000))
        try await eventually { micObserved }
        await voice.submitManualTurn()
        try await eventually {
            socket.events.contains { ($0["realtimeInput"] as? [String: Any])?["activityEnd"] != nil }
        }

        try socket.deliver([
            "serverContent": [
                "inputTranscription": ["text": "Actors isolate state."],
                "outputTranscription": ["text": "Exactly right!"],
                "turnComplete": true,
                "interactionStatus": "IDLE"
            ],
            "usageMetadata": [
                "promptTokenCount": 80,
                "responseTokenCount": 40,
                "promptTokensDetails": [["modality": "AUDIO", "tokenCount": 60]],
                "responseTokensDetails": [["modality": "AUDIO", "tokenCount": 40]]
            ]
        ])
        try await eventually { voice.transcript.lines.count == 2 && voice.transcript.lines.allSatisfy(\.isFinal) }
        let firstRecords = try context.fetch(FetchDescriptor<RequestRecord>()).filter { $0.modelID == "gemini-3.8-live" }
        XCTAssertEqual(firstRecords.count, 1)
        XCTAssertEqual(firstRecords.first?.practiceMeter?.audioInput, 60)
        try socket.deliver([
            "serverContent": [
                "inputTranscription": ["text": "And the queue?"],
                "outputTranscription": ["text": "One job at a time."],
                "turnComplete": true
            ],
            "usageMetadata": ["promptTokenCount": 135, "responseTokenCount": 25]
        ])
        try await eventually { voice.transcript.lines.count == 4 && voice.transcript.lines.allSatisfy(\.isFinal) }
        await voice.finishWithTranscript()
        try writer.save(voice.transcript.lines, ending: true)

        let active = ConversationTree.activeMessages(in: chat)
        XCTAssertEqual(active.map(\.content), [
            "Let's discuss Swift concurrency.",
            "Actors isolate state.",
            "Exactly right!",
            "And the queue?",
            "One job at a time."
        ])
        let geminiRecords = try context.fetch(FetchDescriptor<RequestRecord>()).filter { $0.modelID == "gemini-3.8-live" }
        XCTAssertEqual(geminiRecords.count, 2)
        XCTAssertEqual(geminiRecords.compactMap(\.promptTokens).sorted(), [80, 135])
        XCTAssertTrue(geminiRecords.allSatisfy { $0.status == .succeeded })
        XCTAssertEqual(geminiRecords.first { $0.promptTokens == 80 }?.practiceMeter?.audioInput, 60)
    }
}

extension LanguagePracticeTests {
    func testGeminiGreetingWaitsForSpeakerFallbackAndManualTextCompletes() async throws {
        let db = try container()
        defer { withExtendedLifetime(db) {} }
        let model = "gemini-3.8-live"
        let provider = ProviderConfig(name: "Gemini rotation fixture", protocolType: .gemini,
                                      baseURL: "https://generativelanguage.googleapis.com/v1beta",
                                      models: [ModelSpec(id: model)])
        db.mainContext.insert(provider)
        try db.mainContext.save()
        let oldConsent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        XCTAssertTrue(KeychainService.shared.saveAPIKey("synthetic-rotation", for: provider.credentialID))
        defer {
            KeychainService.shared.deleteAPIKey(for: provider.credentialID)
            AppCompliance.setAcceptedAIDisclosure(oldConsent)
        }

        let sockets = (0..<2).map { _ in PracticeSocketFixture() }
        var socketCount = 0
        let mic = AsyncStream<Data>.makeStream()
        let voice = LiveVoiceRuntime(pcmInput: mic.stream, makeSocket: { _, _ in
            defer { socketCount += 1 }
            return sockets[min(socketCount, sockets.count - 1)]
        })
        defer { mic.continuation.finish(); voice.stop() }
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: model, coaching: true)
        AppCompliance.acceptAutomaticRecipients([approval.scope])
        await voice.start(provider: provider, model: model, approval: approval,
                          practiceInstructions: "Open this conversation.", practiceLanguage: "en")
        _ = voice.state.updateSpeakerRestriction(true)
        try sockets[0].deliver(["setupComplete": [:] as [String: Any]])
        try await eventually { socketCount == 2 }
        XCTAssertFalse(sockets[0].events.contains { $0["clientContent"] != nil })
        try sockets[1].deliver(["setupComplete": [:] as [String: Any]])
        try await eventually { voice.state.usesTapTurns && sockets[1].events.contains { $0["clientContent"] != nil } }
        XCTAssertEqual(sockets[1].events.filter { $0["clientContent"] != nil }.count, 1)
        try sockets[1].deliver(["serverContent": ["turnComplete": true]])
        try await eventually { voice.state.manualTurn == .idle }
        let sent = await voice.sendText("hello")
        XCTAssertTrue(sent)
        let frames = sockets[1].events.compactMap { $0["realtimeInput"] as? [String: Any] }
        XCTAssertEqual(frames.suffix(3).map { $0.keys.sorted() }, [["activityStart"], ["text"], ["activityEnd"]])
    }

    func testGeminiRotatingTurnModeKeepsTranscriptRowsDistinct() async throws {
        let db = try container()
        defer { withExtendedLifetime(db) {} }
        let model = "gemini-3.8-live"
        let provider = ProviderConfig(name: "Gemini rotation fixture", protocolType: .gemini,
                                      baseURL: "https://generativelanguage.googleapis.com/v1beta",
                                      models: [ModelSpec(id: model)])
        db.mainContext.insert(provider)
        try db.mainContext.save()
        let oldConsent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        XCTAssertTrue(KeychainService.shared.saveAPIKey("synthetic-rotation", for: provider.credentialID))
        defer {
            KeychainService.shared.deleteAPIKey(for: provider.credentialID)
            AppCompliance.setAcceptedAIDisclosure(oldConsent)
        }

        let sockets = (0..<7).map { _ in PracticeSocketFixture() }
        var socketCount = 0
        let mic = AsyncStream<Data>.makeStream()
        let voice = LiveVoiceRuntime(pcmInput: mic.stream, makeSocket: { _, _ in
            defer { socketCount += 1 }
            return sockets[min(socketCount, sockets.count - 1)]
        })
        defer { mic.continuation.finish(); voice.stop() }
        let approval = LiveVoicePolicy.microphoneApproval(provider: provider, model: model, coaching: true)
        AppCompliance.acceptAutomaticRecipients([approval.scope])
        await voice.start(provider: provider, model: model, approval: approval,
                          practiceInstructions: "Repeat the learner's words.", practiceLanguage: "en",
                          practiceHistory: [.init(role: .assistant, text: "Start when ready.")])
        XCTAssertEqual(socketCount, 1, voice.state.lastFailure ?? "The initial socket was not created.")
        try sockets[0].deliver(["setupComplete": [:] as [String: Any]])
        try await eventually { voice.state.isReadyForSpeech }
        try sockets[0].deliver(["voiceActivity": ["voiceActivityType": "ACTIVITY_START"]])
        try sockets[0].deliver(["voiceActivity": ["voiceActivityType": "ACTIVITY_END"]])
        try sockets[0].deliver(["serverContent": [
            "inputTranscription": ["text": "First turn.", "finished": true],
            "outputTranscription": ["text": "First reply."],
            "turnComplete": true
        ]])
        try await eventually { voice.transcript.lines.count == 2 && voice.transcript.lines.allSatisfy(\.isFinal) }

        await voice.switchToTapTurns()
        XCTAssertEqual(socketCount, 2, voice.state.lastFailure ?? "Gemini did not rotate the connection.")
        XCTAssertTrue(voice.state.changingTurnMode)
        var receivedPreSetupAudio = false
        voice.observeMicrophone = { _ in receivedPreSetupAudio = true }
        mic.continuation.yield(Data(repeating: 2, count: 9_600))
        try await eventually { receivedPreSetupAudio }
        XCTAssertFalse(sockets[1].events.contains { $0["realtimeInput"] != nil })
        try sockets[1].deliver(["setupComplete": [:] as [String: Any]])
        try await eventually { voice.state.usesTapTurns && !voice.state.changingTurnMode && sockets[1].events.contains { $0["clientContent"] != nil } }
        await voice.beginManualTurn()
        var capturedAudio = false
        voice.observeMicrophone = { _ in capturedAudio = true }
        mic.continuation.yield(Data(repeating: 2, count: 9_600))
        try await eventually { capturedAudio }
        await voice.submitManualTurn()
        try await eventually {
            sockets[1].events.contains { ($0["realtimeInput"] as? [String: Any])?["activityEnd"] != nil }
        }
        try sockets[1].deliver(["serverContent": [
            "inputTranscription": ["text": "Second turn.", "finished": true],
            "outputTranscription": ["text": "Second reply."],
            "turnComplete": true
        ]])
        try await eventually { voice.transcript.lines.contains { $0.text.contains("Second reply.") } }
        XCTAssertEqual(voice.transcript.lines.map(\.text), ["First turn.", "First reply.", "Second turn.", "Second reply."])
        await voice.switchToAutomaticTurns()
        XCTAssertEqual(socketCount, 3)
        try sockets[2].deliver(["setupComplete": [:] as [String: Any]])
        try await eventually { sockets[2].events.contains { $0["clientContent"] != nil } }
        let history = try XCTUnwrap(sockets[2].events.compactMap { $0["clientContent"] as? [String: Any] }.first)
        let turns = try XCTUnwrap(history["turns"] as? [[String: Any]])
        let texts = turns.compactMap { ($0["parts"] as? [[String: String]])?.first?["text"] }
        XCTAssertEqual(texts, ["Start when ready.", "First turn.", "First reply.", "Second turn.", "Second reply."])
        voice.setMuted(true)
        voice.pauseForInterruption()
        voice.resumePausedCall()
        try await eventually { socketCount == 4 }
        try sockets[3].deliver(["setupComplete": [:] as [String: Any]])
        try await eventually { voice.state.isReadyForSpeech }
        XCTAssertTrue(voice.state.muted)
        XCTAssertEqual(voice.transcript.lines.count, 4)
        XCTAssertFalse(sockets[3].events.contains { $0["realtimeInput"] != nil })
        let restored = try XCTUnwrap(sockets[3].events.compactMap { $0["clientContent"] as? [String: Any] }.first)
        XCTAssertEqual((restored["turns"] as? [[String: Any]])?.count, 5)
        sockets[3].loseConnection()
        try await eventually { socketCount == 5 }
        try sockets[4].deliver(["setupComplete": [:] as [String: Any]])
        try await eventually { voice.state.isReadyForSpeech }
        XCTAssertTrue(voice.state.muted)
        XCTAssertEqual(voice.transcript.lines.count, 4)
        XCTAssertFalse(sockets[4].events.contains { $0["realtimeInput"] != nil })

        // A brief successful handshake does not grant an unlimited budget of reconnects.
        sockets[4].loseConnection()
        try await eventually { socketCount == 6 }
        try sockets[5].deliver(["setupComplete": [:] as [String: Any]])
        try await eventually { voice.state.isReadyForSpeech }
        sockets[5].loseConnection()
        try await eventually { !voice.state.isRunning || socketCount > 6 }
        XCTAssertEqual(socketCount, 6)
        XCTAssertFalse(voice.state.isRunning)
        XCTAssertNotNil(voice.state.lastFailure)
        XCTAssertEqual(voice.transcript.lines.count, 4)
    }
}
