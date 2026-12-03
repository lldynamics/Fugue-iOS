import AVFAudio
import Foundation
import FugueCore
import FugueLLM
import os

/// Owns the microphone capture pump, acoustic gating, mute zeroing, tap-to-talk buffering,
/// and automatic/manual turn-mode transitions.
@MainActor
final class LiveVoiceTurnController {
    let captureMuted = OSAllocatedUnfairLock(initialState: false)

    private var sender: Task<Void, Never>?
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
        captureMuted.withLock { $0 = muted }
    }

    func cancel() {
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
        onFail: @escaping @MainActor (String) -> Void
    ) {
        sender?.cancel()
        sender = Task { @MainActor [weak self, weak state, weak meters] in
            guard let self, let state, let meters else { return }
            do {
                var automaticPacket = Data()
                var microphoneGate = PracticeMicrophoneGate()
                for await rawBytes in pipeline.frames {
                    try Task.checkCancellation()
                    guard state.phase.generation == id else { return }

                    let effectiveBytes: Data
                    if state.muted {
                        microphoneGate.reset()
                        meters.inputAudioLevel = 0
                        effectiveBytes = Data(repeating: 0, count: rawBytes.count)
                    } else {
                        meters.inputAudioLevel = PCM16Resampler.normalizedAudioLevel(rawBytes)
                        effectiveBytes = rawBytes
                    }
                    observeMicrophoneProvider()?(effectiveBytes)
                    try transport.validateOutbound()

                    if isCoaching && !state.isReadyForSpeech { continue }

                    let targetRate = adapterProvider()?.inputSampleRate ?? 24_000
                    let maxTurnBytes = targetRate * 2 * 60

                    if state.usesTapTurns {
                        guard state.manualTurn == .recording,
                              !state.isFinishing,
                              !state.muted,
                              self.turnAudio.count < maxTurnBytes else {
                            continue
                        }
                        let converted = (pipeline.emittedCaptureSampleRate == 24_000 && targetRate == 16_000)
                            ? PCM16Resampler.downsample24kTo16k(effectiveBytes)
                            : effectiveBytes
                        guard !converted.isEmpty else { continue }
                        self.turnAudio.append(converted.prefix(maxTurnBytes - self.turnAudio.count))
                        if self.turnAudio.count == maxTurnBytes {
                            state.status = String(localized: "已录满一分钟，点「说完了」发送。")
                        }
                        continue
                    }

                    if state.isFinishing || state.changingTurnMode {
                        automaticPacket.removeAll(keepingCapacity: true)
                        continue
                    }

                    var dataToSend: Data
                    if pipeline.duplex != nil {
                        automaticPacket.append(effectiveBytes)
                        if automaticPacket.count < 1_920 { continue }
                        var chunk24k = automaticPacket
                        automaticPacket.removeAll(keepingCapacity: true)
                        if isCoaching || isInChat {
                            if state.muted { continue }
                            let speakerAudible = pipeline.builtInSpeakerActive && pipeline.speakerRecentlyRendered
                            guard let gated = microphoneGate.process(chunk24k, speakerAudible: speakerAudible) else {
                                continue
                            }
                            chunk24k = gated
                        }
                        dataToSend = (targetRate == 16_000) ? PCM16Resampler.downsample24kTo16k(chunk24k) : chunk24k
                    } else {
                        dataToSend = (pipeline.emittedCaptureSampleRate == 24_000 && targetRate == 16_000)
                            ? PCM16Resampler.downsample24kTo16k(effectiveBytes)
                            : effectiveBytes
                    }

                    if state.muted {
                        dataToSend = Data(repeating: 0, count: dataToSend.count)
                    }
                    guard !dataToSend.isEmpty,
                          let currentSocket = transport.socket,
                          let currentAdapter = adapterProvider() else {
                        continue
                    }
                    try await transport.send(currentAdapter.audioAppendFrame(pcmBytes: dataToSend), to: currentSocket)
                }
            } catch {
                if state.phase.generation == id && !Task.isCancelled {
                    onFail(error.localizedDescription)
                }
            }
        }
    }

    func flushAutomaticTurn(
        adapter: (any RealtimeVoiceProtocolAdapter)?,
        socket: any LiveVoiceSocket,
        transport: LiveVoiceTransport
    ) async throws {
        guard let adapter else { return }
        for frame in adapter.flushAutomaticTurnFrames() {
            try await transport.send(frame, to: socket)
        }
    }

    func switchToTapTurns(
        state: LiveVoiceCallState,
        isSessionManagedTurns: Bool,
        transport: LiveVoiceTransport,
        adapter: (any RealtimeVoiceProtocolAdapter)?,
        updateAdapter: @MainActor (any RealtimeVoiceProtocolAdapter) -> Void,
        rotateSocket: @MainActor (_ tapToTalk: Bool, _ generationID: UUID) async throws -> Void,
        onFail: @MainActor (String) -> Void
    ) async {
        guard isSessionManagedTurns,
              state.isReadyForSpeech,
              !state.usesTapTurns,
              !state.changingTurnMode,
              !state.isFinishing,
              let socket = transport.socket,
              var currentAdapter = adapter,
              let id = state.phase.generation else {
            return
        }
        state.changingTurnMode = true
        do {
            try transport.validateOutbound()
            if automaticUtterance != nil {
                try await flushAutomaticTurn(adapter: currentAdapter, socket: socket, transport: transport)
                for _ in 0..<25 where automaticUtterance != nil {
                    guard state.phase.generation == id, !state.isFinishing else { return }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard automaticUtterance == nil else {
                    state.changingTurnMode = false
                    state.status = String(localized: "请等当前发言结束后再次切换。")
                    return
                }
            }
            guard state.phase.generation == id, !state.isFinishing else { return }

            if currentAdapter.supportsInPlaceTurnModeSwitch {
                let frames = currentAdapter.prepareSwitchToTapTurnsFrames()
                updateAdapter(currentAdapter)
                for frame in frames {
                    try await transport.send(frame, to: socket)
                }
                for _ in 0..<50 where state.changingTurnMode {
                    guard state.phase.generation == id, !state.isFinishing else { return }
                    try await Task.sleep(for: .milliseconds(100))
                }
                if state.phase.generation == id && state.changingTurnMode {
                    onFail(String(localized: "语音服务未确认发言方式。"))
                }
            } else {
                try await rotateSocket(true, id)
            }
        } catch {
            if state.phase.generation == id {
                onFail(error.localizedDescription)
            }
        }
    }

    func switchToAutomaticTurns(
        state: LiveVoiceCallState,
        isSessionManagedTurns: Bool,
        isCoaching: Bool,
        builtInSpeakerActive: Bool,
        transport: LiveVoiceTransport,
        adapter: (any RealtimeVoiceProtocolAdapter)?,
        rotateSocket: @MainActor (_ tapToTalk: Bool, _ generationID: UUID) async throws -> Void,
        onFail: @MainActor (String) -> Void
    ) async {
        guard isSessionManagedTurns,
              state.isReadyForSpeech,
              state.usesTapTurns,
              !state.speakerRequiresTapTurns,
              !state.changingTurnMode,
              !state.isFinishing,
              state.manualTurn == .idle,
              let socket = transport.socket,
              let currentAdapter = adapter,
              let id = state.phase.generation else {
            return
        }
        state.changingTurnMode = true
        do {
            try transport.validateOutbound()
            if currentAdapter.supportsInPlaceTurnModeSwitch {
                for frame in currentAdapter.switchToAutomaticTurnsFrames(
                    isCoaching: isCoaching,
                    builtInSpeakerActive: builtInSpeakerActive
                ) {
                    try await transport.send(frame, to: socket)
                }
                state.changingTurnMode = false
                state.usesTapTurns = false
                state.manualTurn = .idle
                state.status = String(localized: "正在通话 · 可以直接插话")
            } else {
                try await rotateSocket(false, id)
            }
        } catch {
            if state.phase.generation == id {
                onFail(error.localizedDescription)
            }
        }
    }

    func beginManualTurn(
        state: LiveVoiceCallState,
        transport: LiveVoiceTransport,
        adapter: (any RealtimeVoiceProtocolAdapter)?,
        interruptPlayback: @MainActor () -> [String: Any]?,
        cancelActiveResponse: @MainActor () async throws -> Void,
        saveCheckpoint: @MainActor () throws -> Void,
        onFail: @MainActor (String) -> Void
    ) async {
        guard state.usesTapTurns,
              state.isReadyForSpeech,
              !state.isFinishing,
              state.manualTurn == .idle,
              let socket = transport.socket,
              let id = state.phase.generation else {
            return
        }
        state.manualTurn = .preparing
        let truncate = interruptPlayback()
        do {
            try transport.validateOutbound()
            try await cancelActiveResponse()
            if let truncate {
                try await transport.send(truncate, to: socket)
            }
            if let adapter {
                for frame in adapter.manualTurnBeginFrames() {
                    try await transport.send(frame, to: socket)
                }
            }
            guard state.phase.generation == id, !state.isFinishing else { return }
            turnAudio.removeAll(keepingCapacity: true)
            state.manualTurn = .recording
            try saveCheckpoint()
            state.status = String(localized: "正在听你说")
        } catch {
            if state.phase.generation == id {
                onFail(error.localizedDescription)
            }
        }
    }

    func submitManualTurn(
        state: LiveVoiceCallState,
        isInChat: Bool,
        transport: LiveVoiceTransport,
        adapter: (any RealtimeVoiceProtocolAdapter)?,
        saveCheckpoint: @MainActor () throws -> Void,
        onFail: @MainActor (String) -> Void
    ) async {
        guard state.manualTurn == .recording,
              let socket = transport.socket,
              let adapter,
              let id = state.phase.generation else {
            return
        }
        let audio = turnAudio
        turnAudio = Data()
        let minBytes = (adapter.inputSampleRate * 2) / 10 // 100 ms minimum utterance
        guard audio.count >= minBytes else {
            state.manualTurn = .idle
            do { try saveCheckpoint() }
            catch { onFail(error.localizedDescription); return }
            state.status = String(localized: "这句太短，请再说一次。")
            return
        }
        state.manualTurn = .waiting
        learnerTurnEndedAt = DispatchTime.now().uptimeNanoseconds
        state.status = isInChat ? String(localized: "正在等待回应…") : String(localized: "正在等待陪练回应…")
        do {
            waitingForCommit = true
            let submission = adapter.manualTurnSubmission(pcmBytes: audio)
            for frame in submission.commitFrames {
                guard state.phase.generation == id else { return }
                try transport.validateOutbound()
                try await transport.send(frame, to: socket)
            }
            for frame in submission.triggerFrames {
                guard state.phase.generation == id, !state.isFinishing else { return }
                try transport.validateOutbound()
                try await transport.send(frame, to: socket)
            }
        } catch {
            if state.phase.generation == id {
                onFail(error.localizedDescription)
            }
        }
    }
}
