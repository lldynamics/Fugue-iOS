import AVFAudio
import Foundation
import FugueCore
import FugueLLM
import os

/// Owns the microphone capture pump, acoustic gating, mute zeroing, tap-to-talk buffering,
/// and automatic/manual turn-mode transitions.
@MainActor
final class LiveVoiceTurnController {
    let captureMuted = VoiceCaptureMute()

    private var replyDeadline: Task<Void, Never>?
    var replyTimeout: Duration = .seconds(20)

    func expectReply(state: LiveVoiceCallState) {
        replyDeadline?.cancel()
        let generation = state.phase.generation
        let timeout = replyTimeout
        state.manualTurn = .waiting
        replyDeadline = Task { @MainActor [weak self, weak state] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, let state, state.phase.generation == generation,
                  state.isReadyForSpeech, state.manualTurn == .waiting else { return }
            state.manualTurn = .idle
            state.status = String(localized: "等待回应超时，可以重新发言。", table: "VoiceMemory")
            self.replyDeadline = nil
        }
    }

    func receivedReply(state: LiveVoiceCallState) {
        guard state.manualTurn == .waiting else { return }
        replyDeadline?.cancel()
        replyDeadline = nil
        state.manualTurn = .idle
        state.status = String(localized: "点「我来说」开始下一句。")
    }

    private var sender: Task<Void, Never>?
    private var captureEpoch: UInt64 = 0
    private(set) var turnAudio = Data()
    var automaticUtterance: String?
    var waitingForCommit = false
    var learnerTurnEndedAt: UInt64?

    var hasBufferedAudio: Bool { !turnAudio.isEmpty }

    func resetForStart() {
        cancel()
        setMuted(false)
        turnAudio.removeAll()
        automaticUtterance = nil
        waitingForCommit = false
        learnerTurnEndedAt = nil
    }

    func setMuted(_ muted: Bool) {
        captureEpoch &+= 1
        captureMuted.muted.store(muted, ordering: .relaxed)
    }

    func cancel() {
        replyDeadline?.cancel()
        replyDeadline = nil
        sender?.cancel()
        sender = nil
    }

    func discardRecordedAudio(state: LiveVoiceCallState) {
        turnAudio.removeAll()
        if state.manualTurn == .recording {
            state.manualTurn = .idle
        }
    }

    func startCapturePump(
        pipeline: VoiceAudioPipeline,
        generationID id: UUID,
        isCoaching: Bool,
        isInChat: Bool,
        state: LiveVoiceCallState,
        meters: LiveVoiceAudioMeters,
        transport: LiveVoiceTransport,
        adapterProvider: @escaping @MainActor () -> (any RealtimeVoiceProtocolAdapter)?,
        observeMicrophoneProvider: @escaping @MainActor () -> ((Data) -> Void)?,
        onFail: @escaping @MainActor (Error) -> Void
    ) {
        sender?.cancel()
        sender = Task { @MainActor [weak self, weak state, weak meters] in
            guard let self, let state, let meters else { return }
            do {
                var automaticPacket = Data()
                var microphoneGate = PracticeMicrophoneGate()
                var wasMuted = state.muted
                var captureRate = pipeline.emittedCaptureSampleRate
                for await rawBytes in pipeline.frames {
                    try Task.checkCancellation()
                    guard state.phase.generation == id else { return }

                    if wasMuted != state.muted || captureRate != pipeline.emittedCaptureSampleRate {
                        automaticPacket.removeAll(keepingCapacity: true)
                        microphoneGate.reset()
                        pipeline.setDucked(false)
                        wasMuted = state.muted
                        captureRate = pipeline.emittedCaptureSampleRate
                    }
                    let epoch = captureEpoch
                    let targetRate = adapterProvider()?.inputSampleRate ?? 24_000
                    let effectiveBytes: Data
                    let manualPCM: Data?
                    if state.muted {
                        manualPCM = nil
                        meters.inputAudioLevel = 0
                        effectiveBytes = Data(repeating: 0, count: rawBytes.count)
                    } else {
                        let prepared = await Self.prepareCapture(rawBytes, sourceRate: captureRate,
                                                                 manualRate: state.usesTapTurns ? targetRate : nil)
                        try Task.checkCancellation()
                        guard epoch == captureEpoch, state.phase.generation == id, !state.muted,
                              captureRate == pipeline.emittedCaptureSampleRate else { continue }
                        meters.inputAudioLevel = prepared.level
                        manualPCM = prepared.manual
                        effectiveBytes = rawBytes
                    }
                    observeMicrophoneProvider()?(effectiveBytes)
                    try transport.validateOutbound()

                    if state.sendingText || state.changingTurnMode || !state.isReadyForSpeech {
                        pipeline.setDucked(false)
                        automaticPacket.removeAll(keepingCapacity: true)
                        microphoneGate.reset()
                        continue
                    }

                    let maxTurnBytes = targetRate * 2 * 60

                    if state.usesTapTurns {
                        automaticPacket.removeAll(keepingCapacity: true)
                        microphoneGate.reset()
                        pipeline.setDucked(false)
                        guard state.manualTurn == .recording || state.manualTurn == .preparing,
                              !state.isFinishing,
                              !state.muted,
                              self.turnAudio.count < maxTurnBytes else {
                            continue
                        }
                        guard let converted = manualPCM, !converted.isEmpty else { continue }
                        self.turnAudio.append(converted.prefix(maxTurnBytes - self.turnAudio.count))
                        if self.turnAudio.count == maxTurnBytes { state.status = String(localized: "已录满一分钟，点「说完了」发送。") }
                        continue
                    }

                    if state.isFinishing {
                        automaticPacket.removeAll(keepingCapacity: true)
                        continue
                    }

                    var packet = effectiveBytes
                    if pipeline.duplex != nil {
                        if state.muted && (isCoaching || isInChat) { continue }
                        automaticPacket.append(packet)
                        if automaticPacket.count < 1_920 { continue }
                        packet = automaticPacket
                        automaticPacket.removeAll(keepingCapacity: true)
                    }
                    if pipeline.capturesDeviceMicrophone && !state.muted {
                        let speakerAudible = pipeline.builtInSpeakerActive && pipeline.speakerRecentlyRendered
                        let filtered = microphoneGate.process(packet, speakerAudible: speakerAudible, sampleRate: captureRate)
                        pipeline.setDucked(microphoneGate.shouldDuck)
                        guard let gated = filtered else { continue }
                        packet = gated
                    }
                    guard let currentSocket = transport.socket, let currentAdapter = adapterProvider() else { continue }
                    let muted = state.muted
                    let frame = try await Self.encodeAudio(packet, sourceRate: captureRate, adapter: currentAdapter)
                    try Task.checkCancellation()
                    guard let frame, epoch == captureEpoch, state.phase.generation == id, transport.isCurrentSocket(currentSocket),
                          state.isReadyForSpeech, !state.isFinishing, !state.changingTurnMode, !state.sendingText,
                          !state.usesTapTurns, state.muted == muted else { continue }
                    try transport.validateOutbound()
                    try await currentSocket.send(.string(frame))
                }
            } catch {
                if state.phase.generation == id, !Task.isCancelled { onFail(error) }
            }
        }
    }

    func flushAutomaticTurn(config: RealtimeSessionConfiguration, adapter: (any RealtimeVoiceProtocolAdapter)?, socket: any LiveVoiceSocket, transport: LiveVoiceTransport) async throws {
        guard let adapter else { return }
        let pending = automaticUtterance
        for frame in adapter.flushAutomaticTurnFrames(for: config) {
            try Task.checkCancellation()
            guard transport.isCurrentSocket(socket), pending == automaticUtterance else { break }
            try transport.validateOutbound()
            try await transport.send(frame, to: socket)
        }
    }

    func switchToTapTurns(
        config: RealtimeSessionConfiguration,
        state: LiveVoiceCallState,
        isSessionManagedTurns: Bool,
        transport: LiveVoiceTransport,
        adapterProvider: @MainActor () -> (any RealtimeVoiceProtocolAdapter)?,
        updateAdapter: @MainActor (any RealtimeVoiceProtocolAdapter) -> Void,
        rotateSocket: @MainActor (_ tapToTalk: Bool, _ generationID: UUID) async throws -> Void,
        onFail: @MainActor (Error) -> Void
    ) async {
        guard isSessionManagedTurns,
              state.isReadyForSpeech,
              !state.usesTapTurns,
              !state.changingTurnMode, !state.sendingText,
              !state.isFinishing,
              let socket = transport.socket,
              let initialAdapter = adapterProvider(),
              let id = state.phase.generation else {
            return
        }
        state.changingTurnMode = true
        var awaitingNewSocket = false
        defer {
            if !awaitingNewSocket, state.phase.generation == id { state.changingTurnMode = false }
        }
        do {
            try transport.validateOutbound()
            if automaticUtterance != nil {
                try await flushAutomaticTurn(config: config, adapter: initialAdapter, socket: socket, transport: transport)
                guard try await waitWhile(ticks: 25, generationID: id, state: state, { automaticUtterance != nil }) else { return }
                guard automaticUtterance == nil else {
                    state.changingTurnMode = false
                    state.status = String(localized: "请等当前发言结束后再次切换。")
                    return
                }
            }
            guard state.phase.generation == id, !state.isFinishing,
                  var currentAdapter = adapterProvider() else { return }

            if currentAdapter.supportsInPlaceTurnModeSwitch {
                let frames = currentAdapter.prepareSwitchToTapTurnsFrames()
                updateAdapter(currentAdapter)
                try await sendFrames(frames, to: socket, transport: transport)
                guard try await waitWhile(ticks: 50, generationID: id, state: state, { state.changingTurnMode }) else { return }
                if state.phase.generation == id && state.changingTurnMode {
                    onFail(ModelTaskError.invalid(String(localized: "语音服务未确认发言方式。")))
                }
            } else {
                try await rotateSocket(true, id)
                awaitingNewSocket = true
            }
        } catch {
            failIfCurrent(error, generationID: id, state: state, onFail: onFail)
        }
    }

    func switchToAutomaticTurns(
        state: LiveVoiceCallState,
        isSessionManagedTurns: Bool,
        config: RealtimeSessionConfiguration,
        transport: LiveVoiceTransport,
        adapter: (any RealtimeVoiceProtocolAdapter)?,
        updateAdapter: @MainActor (any RealtimeVoiceProtocolAdapter) -> Void,
        rotateSocket: @MainActor (_ tapToTalk: Bool, _ generationID: UUID) async throws -> Void,
        onFail: @MainActor (Error) -> Void
    ) async {
        guard isSessionManagedTurns,
              state.isReadyForSpeech,
              state.usesTapTurns,
              !state.speakerRequiresTapTurns,
              !state.changingTurnMode, !state.sendingText,
              !state.isFinishing,
              state.manualTurn == .idle,
              let socket = transport.socket,
              var currentAdapter = adapter,
              let id = state.phase.generation else {
            return
        }
        state.changingTurnMode = true
        var awaitingNewSocket = false
        defer {
            if !awaitingNewSocket, state.phase.generation == id { state.changingTurnMode = false }
        }
        do {
            try transport.validateOutbound()
            if currentAdapter.supportsInPlaceTurnModeSwitch {
                let frames = currentAdapter.prepareSwitchToAutomaticTurnsFrames(for: config)
                updateAdapter(currentAdapter)
                try await sendFrames(frames, to: socket, transport: transport)
                guard try await waitWhile(ticks: 50, generationID: id, state: state, { state.changingTurnMode }) else { return }
                if state.phase.generation == id && state.changingTurnMode {
                    onFail(ModelTaskError.invalid(String(localized: "语音服务未确认发言方式。")))
                }
            } else {
                try await rotateSocket(false, id)
                awaitingNewSocket = true
            }
        } catch {
            failIfCurrent(error, generationID: id, state: state, onFail: onFail)
        }
    }

    func beginManualTurn(
        state: LiveVoiceCallState,
        transport: LiveVoiceTransport,
        adapter: (any RealtimeVoiceProtocolAdapter)?,
        interruptPlayback: @MainActor () -> [String: Any]?,
        cancelActiveResponse: @MainActor () async throws -> Void,
        saveCheckpoint: @MainActor () throws -> Void,
        onFail: @MainActor (Error) -> Void
    ) async {
        guard state.canStartManualTurn,
              let socket = transport.socket,
              let id = state.phase.generation else {
            return
        }
        captureEpoch &+= 1
        turnAudio.removeAll(keepingCapacity: true)
        state.manualTurn = .preparing
        let truncate = interruptPlayback()
        do {
            try transport.validateOutbound()
            try await cancelActiveResponse()
            if let truncate { try await transport.send(truncate, to: socket) }
            if let adapter { try await sendFrames(adapter.manualTurnBeginFrames(), to: socket, transport: transport) }
            guard state.phase.generation == id, !state.isFinishing else { return }
            state.manualTurn = .recording
            try saveCheckpoint()
            state.status = String(localized: "正在听你说")
        } catch {
            failIfCurrent(error, generationID: id, state: state, onFail: onFail)
        }
    }

    func submitManualTurn(
        state: LiveVoiceCallState,
        isInChat: Bool,
        transport: LiveVoiceTransport,
        adapter: (any RealtimeVoiceProtocolAdapter)?,
        saveCheckpoint: @MainActor () throws -> Void,
        onFail: @MainActor (Error) -> Void
    ) async {
        guard state.manualTurn == .recording,
              let socket = transport.socket,
              let adapter,
              let id = state.phase.generation else {
            return
        }
        captureEpoch &+= 1
        let audio = turnAudio
        turnAudio = Data()
        let minBytes = (adapter.inputSampleRate * 2) / 10 // 100 ms minimum utterance
        guard audio.count >= minBytes else {
            state.manualTurn = .idle
            do { try saveCheckpoint() }
            catch { onFail(error); return }
            state.status = String(localized: "这句太短，请再说一次。")
            return
        }
        expectReply(state: state)
        learnerTurnEndedAt = DispatchTime.now().uptimeNanoseconds
        state.status = isInChat ? String(localized: "正在等待回应…") : String(localized: "正在等待陪练回应…")
        do {
            waitingForCommit = true
            let submission = try await Self.encodeSubmission(audio, adapter: adapter)
            for frame in submission.commit {
                try Task.checkCancellation()
                guard state.phase.generation == id, transport.isCurrentSocket(socket) else { return }
                try transport.validateOutbound()
                try await socket.send(.string(frame))
            }
            for frame in submission.trigger {
                try Task.checkCancellation()
                guard state.phase.generation == id, !state.isFinishing, transport.isCurrentSocket(socket) else { return }
                try transport.validateOutbound()
                try await socket.send(.string(frame))
            }
        } catch {
            failIfCurrent(error, generationID: id, state: state, onFail: onFail)
        }
    }

    @concurrent
    private static func prepareCapture(_ pcm: Data, sourceRate: Int, manualRate: Int?) async -> (level: Double, manual: Data?) {
        (PCM16Resampler.normalizedAudioLevel(pcm),
         manualRate.map { resampledIfNeeded(pcm, sourceRate: sourceRate, targetRate: $0) })
    }

    @concurrent
    private static func encodeSubmission(_ pcm: Data, adapter: any RealtimeVoiceProtocolAdapter) async throws
        -> (commit: [String], trigger: [String]) {
        let submission = adapter.manualTurnSubmission(pcmBytes: pcm)
        func encode(_ frame: [String: Any]) throws -> String {
            try Task.checkCancellation()
            return try String(decoding: JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
        }
        return try (submission.commitFrames.map(encode), submission.triggerFrames.map(encode))
    }

    @concurrent
    private static func encodeAudio(_ data: Data, sourceRate: Int, adapter: any RealtimeVoiceProtocolAdapter) async throws -> String? {
        let pcm = resampledIfNeeded(data, sourceRate: sourceRate, targetRate: adapter.inputSampleRate)
        guard !pcm.isEmpty else { return nil }
        let json = try JSONSerialization.data(withJSONObject: adapter.audioAppendFrame(pcmBytes: pcm))
        return String(decoding: json, as: UTF8.self)
    }

    nonisolated private static func resampledIfNeeded(_ data: Data, sourceRate: Int, targetRate: Int) -> Data {
        sourceRate == 24_000 && targetRate == 16_000 ? PCM16Resampler.downsample24kTo16k(data) : data
    }

    private func sendFrames(_ frames: [[String: Any]], to socket: any LiveVoiceSocket, transport: LiveVoiceTransport) async throws {
        for frame in frames { try await transport.send(frame, to: socket) }
    }

    private func waitWhile(ticks: Int, generationID id: UUID, state: LiveVoiceCallState, _ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<ticks where condition() {
            guard state.phase.generation == id, !state.isFinishing else { return false }
            try await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    private func failIfCurrent(_ error: Error, generationID id: UUID, state: LiveVoiceCallState, onFail: @MainActor (Error) -> Void) {
        if state.phase.generation == id { onFail(error) }
    }
}
