@preconcurrency import AVFAudio
import Foundation
import Observation
import os

/// Convert the microphone's negotiated hardware format before it leaves the audio callback.
final class VoiceInputConverter: @unchecked Sendable {
    private let converter: AVAudioConverter
    // Each input tap owns a converter. A route rebuild installs a new one.
    private let stateLock = NSLock()
    private var outputBuffer: AVAudioPCMBuffer?
    private var silence = Data()
    private let framesReceived = OSAllocatedUnfairLock(initialState: 0)
    var capturedFrames: Int { framesReceived.withLock { $0 } }
    private let target: AVAudioFormat

    init?(_ input: AVAudioFormat, rate: Double) {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: target) else {
            return nil
        }
        self.target = target
        self.converter = converter
    }

    private func convert(_ source: AVAudioPCMBuffer) -> Data? {
        let capacity = AVAudioFrameCount(ceil(Double(source.frameLength) * target.sampleRate / source.format.sampleRate)) + 20
        // The converter uses the capacity to determine how many output frames to request.
        if outputBuffer?.frameCapacity != capacity {
            outputBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
        }
        guard let output = outputBuffer else { return nil }
        output.frameLength = 0
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return source
        }
        guard status != .error, let samples = output.int16ChannelData?[0], output.frameLength > 0 else { return nil }
        return Data(bytes: samples, count: Int(output.frameLength) * 2)
    }

    func tap(_ continuation: AsyncStream<Data>.Continuation, muted: VoiceCaptureMute) -> AVAudioNodeTapBlock {
        { [self] buffer, _ in
            let payload: Data? = stateLock.withLock {
                guard let bytes = convert(buffer) else { return nil }
                framesReceived.withLock { $0 += bytes.count / 2 }
                if muted.muted.load(ordering: .relaxed) {
                    if silence.count != bytes.count { silence = Data(count: bytes.count) }
                    return silence
                }
                return bytes
            }
            if let payload { continuation.yield(payload) }
        }
    }
}

/// Lightweight 24kHz -> 16kHz PCM16 mono linear resampler so full-duplex 24kHz VoiceProcessingAudioIO
/// (and 24kHz PracticeMicrophoneGate) can feed 16kHz protocols like Gemini Live without losing AEC.
enum PCM16Resampler {
    static func downsample24kTo16k(_ pcm24k: Data) -> Data {
        let inSamples = pcm24k.count / 2
        guard inSamples >= 3 else { return Data() }
        let outSamples = (inSamples * 2) / 3
        var out = Data(count: outSamples * 2)
        pcm24k.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return }
                for j in 0..<outSamples {
                    // Exact 1.5x step: j * 3 / 2
                    let num = j * 3
                    let i0 = num / 2
                    let half = (num & 1) == 1
                    let s0 = Int32(Int16(littleEndian: srcBase.loadUnaligned(fromByteOffset: i0 * 2, as: Int16.self)))
                    let sample: Int16
                    if half, i0 + 1 < inSamples {
                        let s1 = Int32(Int16(littleEndian: srcBase.loadUnaligned(fromByteOffset: (i0 + 1) * 2, as: Int16.self)))
                        sample = Int16(clamping: (s0 + s1) / 2)
                    } else {
                        sample = Int16(clamping: s0)
                    }
                    dstBase.storeBytes(of: sample.littleEndian, toByteOffset: j * 2, as: Int16.self)
                }
            }
        }
        return out
    }

    static func normalizedAudioLevel(_ pcm16: Data) -> Double {
        let frames = pcm16.count / 2
        guard frames > 0 else { return 0 }
        let step = max(1, frames / 64)
        var sum = 0.0
        var count = 0
        pcm16.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in stride(from: 0, to: frames, by: step) {
                let val = Double(Int16(littleEndian: base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768.0
                sum += val * val
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        let rms = sqrt(sum / Double(count))
        return min(1.0, pow(rms * 4.2, 0.65))
    }
}

/// Manages full-duplex CoreAudio I/O, echo cancellation fallback, and WebSocket-preserving Bluetooth/headset hot-swaps.
@MainActor
final class VoiceAudioPipeline {
    struct RouteState: Equatable {
        let builtInSpeakerActive: Bool
        let echoCancelled: Bool
    }

    private let pcmInput: AsyncStream<Data>?
    private let captureMuted: VoiceCaptureMute
    private var masterStream = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(32))

    var onSystemInterruption: (@MainActor () -> Void)?
    var onSystemInterruptionEnded: (@MainActor (_ shouldResume: Bool) -> Void)?
    var onPlaybackGraphWillRebuild: (@MainActor () -> Void)?
    private var engine: AVAudioEngine?
    private var engineObserver: NotificationObserverToken?
    private var output: VoiceProcessingAudioIO?
    var duplex: VoiceProcessingAudioIO? { engine == nil ? output : nil }
    private var forwarderTask: Task<Void, Never>?
    private var inputWatchdog: Task<Void, Never>?
    private var routeDebounceTask: Task<Void, Never>?
    private var audioSessionToken: UUID?
    private var observers: [NotificationObserverToken] = []

    private var activeInputSampleRate: Int = 24_000
    private var isCoachingMode = false
    private var isVoiceProcessingEnabled = true
    private var announcedReady = false
    private var graphHasCapturedAudio = false
    private var fallbackDisabledVoiceProcessingForCurrentRoute = false
    private var suppressRouteRebuildUntil: ContinuousClock.Instant?

    private(set) var builtInSpeakerActive = false
    private(set) var echoCancelledInputEnabled = false
    private(set) var routeSwitchCount = 0

    var frames: AsyncStream<Data> {
        pcmInput ?? masterStream.stream
    }

    /// Sample rate of PCM frames emitted on `frames` when capturing from hardware.
    private(set) var emittedCaptureSampleRate: Int = 24_000

    var isRunning: Bool {
        duplex?.isRunning == true || engine?.isRunning == true
    }

    var capturesDeviceMicrophone: Bool { pcmInput == nil }

    var speakerRecentlyRendered: Bool { output?.speakerRecentlyRendered == true }

    var firstOutputTime: UInt64? { output?.firstOutputTime }
    var gapCount: Int? { duplex?.gapCount }
    var longestGapFrames: Int? { duplex?.longestGapFrames }

    init(pcmInput: AsyncStream<Data>?, captureMuted: VoiceCaptureMute) {
        self.pcmInput = pcmInput
        self.captureMuted = captureMuted
    }

    func start(
        inputSampleRate: Int,
        coaching: Bool,
        onFirstAudioCaptured: @escaping @MainActor () async throws -> Void,
        onRouteChanged: @escaping @MainActor (RouteState) -> Void,
        onFatalError: @escaping @MainActor (String) -> Void
    ) async throws {
        stop()
        masterStream = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(32))
        activeInputSampleRate = inputSampleRate
        isCoachingMode = coaching
        announcedReady = false
        graphHasCapturedAudio = false
        fallbackDisabledVoiceProcessingForCurrentRoute = false
        suppressRouteRebuildUntil = nil

        try await activateSessionAndBuildGraph(
            voiceProcessing: true,
            onFirstAudioCaptured: onFirstAudioCaptured,
            onRouteChanged: onRouteChanged,
            onFatalError: onFatalError
        )
    }

    private func activateSessionAndBuildGraph(
        voiceProcessing: Bool,
        onFirstAudioCaptured: @escaping @MainActor () async throws -> Void,
        onRouteChanged: @escaping @MainActor (RouteState) -> Void,
        onFatalError: @escaping @MainActor (String) -> Void
    ) async throws {
        isVoiceProcessingEnabled = voiceProcessing
        graphHasCapturedAudio = false
        suppressRouteRebuildUntil = ContinuousClock.now + .milliseconds(500)
        let audio = AVAudioSession.sharedInstance()
        let usesMicrophone = pcmInput == nil

        let token = audioSessionToken ?? UUID()
        audioSessionToken = token
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            VoiceAudioSession.shared.activate(owner: token, perform: {
                if usesMicrophone {
                    try audio.setCategory(.playAndRecord, mode: voiceProcessing ? .voiceChat : .default,
                                          options: [.defaultToSpeaker, .allowBluetoothHFP])
                    if !voiceProcessing, #available(iOS 18.2, *), audio.isEchoCancelledInputAvailable {
                        try? audio.setPrefersEchoCancelledInput(true)
                    }
                } else {
                    try audio.setCategory(.playback, mode: .default)
                }
                try audio.setActive(true)
            }) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        try Task.checkCancellation()
        guard audioSessionToken == token else { throw CancellationError() }

        refreshRouteFlags(from: audio, voiceProcessing: voiceProcessing)
        onRouteChanged(RouteState(builtInSpeakerActive: builtInSpeakerActive, echoCancelled: echoCancelledInputEnabled))

        if usesMicrophone && observers.isEmpty {
            installSystemObservers(
                onFirstAudioCaptured: onFirstAudioCaptured,
                onRouteChanged: onRouteChanged,
                onFatalError: onFatalError
            )
        }

        try buildAudioNodes(
            voiceProcessing: voiceProcessing,
            onFirstAudioCaptured: onFirstAudioCaptured,
            onRouteChanged: onRouteChanged,
            onFatalError: onFatalError
        )
    }

    private func refreshRouteFlags(from audio: AVAudioSession, voiceProcessing: Bool) {
        builtInSpeakerActive = audio.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        if voiceProcessing {
            echoCancelledInputEnabled = true
        } else if #available(iOS 18.2, *) {
            echoCancelledInputEnabled = audio.isEchoCancelledInputEnabled
        } else {
            echoCancelledInputEnabled = false
        }
    }

    private func buildAudioNodes(
        voiceProcessing: Bool,
        onFirstAudioCaptured: @escaping @MainActor () async throws -> Void,
        onRouteChanged: @escaping @MainActor (RouteState) -> Void,
        onFatalError: @escaping @MainActor (String) -> Void
    ) throws {
        if output != nil { onPlaybackGraphWillRebuild?() }
        tearDownNodesOnly()

        var captureFramesCounter: (() -> Int)?
        var watchdogRate = activeInputSampleRate

        if pcmInput == nil && voiceProcessing {
            let io = VoiceProcessingAudioIO(
                coaching: isCoachingMode,
                captureMuted: captureMuted
            )
            do {
                try io.start()
            } catch {
                try fallbackWithoutVoiceProcessing(onFirstAudioCaptured: onFirstAudioCaptured, onRouteChanged: onRouteChanged, onFatalError: onFatalError)
                return
            }
            output = io
            emittedCaptureSampleRate = 24_000
            watchdogRate = 24_000
            captureFramesCounter = { io.capturedFrames }
            let continuation = masterStream.continuation
            forwarderTask = Task {
                for await chunk in io.microphone {
                    if Task.isCancelled { break }
                    continuation.yield(chunk)
                }
            }
        } else {
            let newEngine = AVAudioEngine()
            let io = VoiceProcessingAudioIO(immediatePlayback: true)
            guard let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1) else {
                throw ModelTaskError.invalid(String(localized: "音频格式不可用"))
            }
            if pcmInput == nil {
                let input = newEngine.inputNode
                do {
                    try input.setVoiceProcessingEnabled(voiceProcessing)
                } catch where voiceProcessing {
                    try fallbackWithoutVoiceProcessing(onFirstAudioCaptured: onFirstAudioCaptured, onRouteChanged: onRouteChanged, onFatalError: onFatalError)
                    return
                }
                let hwFormat = input.outputFormat(forBus: 0)
                guard hwFormat.sampleRate > 0,
                      hwFormat.channelCount > 0,
                      let converter = VoiceInputConverter(hwFormat, rate: Double(activeInputSampleRate)) else {
                    throw ModelTaskError.invalid(String(localized: "音频格式不可用"))
                }
                emittedCaptureSampleRate = activeInputSampleRate
                watchdogRate = activeInputSampleRate
                captureFramesCounter = { converter.capturedFrames }
                input.installTap(
                    onBus: 0,
                    bufferSize: 1024,
                    format: hwFormat,
                    block: converter.tap(masterStream.continuation, muted: captureMuted)
                )
            } else {
                emittedCaptureSampleRate = activeInputSampleRate
            }
            let newPlayer = try Self.makePlaybackSource(io)
            newEngine.attach(newPlayer)
            newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: playbackFormat)
            engine = newEngine
            output = io
            engineObserver = NotificationObserverToken(
                name: .AVAudioEngineConfigurationChange,
                object: newEngine,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleHotRouteRebuild(
                        onFirstAudioCaptured: onFirstAudioCaptured,
                        onRouteChanged: onRouteChanged,
                        onFatalError: onFatalError
                    )
                }
            }
            newEngine.prepare()
            do {
                try newEngine.start()
            } catch {
                tearDownNodesOnly()
                throw error
            }
        }

        if let captureFramesCounter {
            startWatchdog(
                captureFrames: captureFramesCounter,
                captureRate: watchdogRate,
                voiceProcessing: voiceProcessing,
                onFirstAudioCaptured: onFirstAudioCaptured,
                onRouteChanged: onRouteChanged,
                onFatalError: onFatalError
            )
        }
    }

    private func fallbackWithoutVoiceProcessing(
        onFirstAudioCaptured: @escaping @MainActor () async throws -> Void,
        onRouteChanged: @escaping @MainActor (RouteState) -> Void,
        onFatalError: @escaping @MainActor (String) -> Void
    ) throws {
        isVoiceProcessingEnabled = false
        fallbackDisabledVoiceProcessingForCurrentRoute = true
        suppressRouteRebuildUntil = ContinuousClock.now + .milliseconds(500)
        if pcmInput == nil, let token = audioSessionToken {
            let audio = AVAudioSession.sharedInstance()
            VoiceAudioSession.shared.activate(owner: token, perform: {
                try audio.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
                if #available(iOS 18.2, *), audio.isEchoCancelledInputAvailable {
                    try? audio.setPrefersEchoCancelledInput(true)
                }
            }, completion: { _ in })
        }
        refreshRouteFlags(from: .sharedInstance(), voiceProcessing: false)
        onRouteChanged(RouteState(builtInSpeakerActive: builtInSpeakerActive, echoCancelled: echoCancelledInputEnabled))
        try buildAudioNodes(
            voiceProcessing: false,
            onFirstAudioCaptured: onFirstAudioCaptured,
            onRouteChanged: onRouteChanged,
            onFatalError: onFatalError
        )
    }

    private func startWatchdog(
        captureFrames: @escaping () -> Int,
        captureRate: Int,
        voiceProcessing: Bool,
        onFirstAudioCaptured: @escaping @MainActor () async throws -> Void,
        onRouteChanged: @escaping @MainActor (RouteState) -> Void,
        onFatalError: @escaping @MainActor (String) -> Void
    ) {
        inputWatchdog?.cancel()
        inputWatchdog = Task { [weak self] in
            var previousFrames = 0
            // Fast-path startup readiness: announce ready as soon as initial audio frames arrive (~50-150ms)
            // instead of forcing a 2-second stall on every voice call, while preserving the 2-second stall fallback.
            let startupDeadline = ContinuousClock.now + .seconds(2)
            while !Task.isCancelled {
                guard let self else { return }
                if !self.graphHasCapturedAudio {
                    let currentFrames = captureFrames()
                    if currentFrames > 0 {
                        self.graphHasCapturedAudio = true
                        previousFrames = currentFrames
                        if !self.announcedReady {
                            self.announcedReady = true
                            do {
                                try await onFirstAudioCaptured()
                            } catch {
                                if Task.isCancelled, error is CancellationError { return }
                                onFatalError(error.localizedDescription)
                                return
                            }
                        }
                        break
                    }
                    if ContinuousClock.now >= startupDeadline {
                        if voiceProcessing {
                            self.fallbackDisabledVoiceProcessingForCurrentRoute = true
                            do {
                                try await self.activateSessionAndBuildGraph(
                                    voiceProcessing: false,
                                    onFirstAudioCaptured: onFirstAudioCaptured,
                                    onRouteChanged: onRouteChanged,
                                    onFatalError: onFatalError
                                )
                            } catch {
                                if Task.isCancelled, error is CancellationError { return }
                                onFatalError(error.localizedDescription)
                            }
                        } else {
                            onFatalError(String(localized: "麦克风没有提供音频，请检查输入设备后重试。"))
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                    continue
                }
                break
            }

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                if self.routeDebounceTask != nil { continue }
                let currentFrames = captureFrames()
                if currentFrames - previousFrames >= captureRate / 2 {
                    previousFrames = currentFrames
                    continue
                }
                onFatalError(String(localized: "麦克风没有提供音频，请检查输入设备后重试。"))
                return
            }
        }
    }

    private func installSystemObservers(
        onFirstAudioCaptured: @escaping @MainActor () async throws -> Void,
        onRouteChanged: @escaping @MainActor (RouteState) -> Void,
        onFatalError: @escaping @MainActor (String) -> Void
    ) {
        observers.forEach { $0.invalidate() }
        observers = [
            NotificationObserverToken(
                name: AVAudioSession.interruptionNotification,
                queue: .main
            ) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                Task { @MainActor [weak self] in
                    guard let self, self.audioSessionToken != nil else { return }
                    switch raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
                    case .began:
                        if let onSystemInterruption = self.onSystemInterruption { onSystemInterruption() }
                        else { onFatalError(String(localized: "通话被系统音频中断。")) }
                    case .ended:
                        let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
                        self.onSystemInterruptionEnded?(shouldResume)
                    default:
                        break
                    }
                }
            },
            NotificationObserverToken(
                name: AVAudioSession.routeChangeNotification,
                queue: .main
            ) { [weak self] note in
                let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch reason {
                    case .newDeviceAvailable, .oldDeviceUnavailable:
                        self.fallbackDisabledVoiceProcessingForCurrentRoute = false
                        self.scheduleHotRouteRebuild(
                            onFirstAudioCaptured: onFirstAudioCaptured,
                            onRouteChanged: onRouteChanged,
                            onFatalError: onFatalError
                        )
                    case .routeConfigurationChange:
                        self.scheduleHotRouteRebuild(
                            onFirstAudioCaptured: onFirstAudioCaptured,
                            onRouteChanged: onRouteChanged,
                            onFatalError: onFatalError
                        )
                    default:
                        self.refreshRouteFlags(from: .sharedInstance(), voiceProcessing: self.isVoiceProcessingEnabled)
                        onRouteChanged(RouteState(
                            builtInSpeakerActive: self.builtInSpeakerActive,
                            echoCancelled: self.echoCancelledInputEnabled
                        ))
                    }
                }
            },
            NotificationObserverToken(name: AVAudioSession.mediaServicesWereResetNotification, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.fallbackDisabledVoiceProcessingForCurrentRoute = false
                    self?.scheduleHotRouteRebuild(onFirstAudioCaptured: onFirstAudioCaptured,
                                                  onRouteChanged: onRouteChanged, onFatalError: onFatalError)
                }
            }
        ]
    }

    /// Rebuilds the CoreAudio input/output nodes in-place without closing the WebSocket or ending `frames`.
    private func scheduleHotRouteRebuild(
        onFirstAudioCaptured: @escaping @MainActor () async throws -> Void,
        onRouteChanged: @escaping @MainActor (RouteState) -> Void,
        onFatalError: @escaping @MainActor (String) -> Void
    ) {
        guard audioSessionToken != nil, pcmInput == nil else { return }
        if let until = suppressRouteRebuildUntil, ContinuousClock.now < until { return }
        routeDebounceTask?.cancel()
        routeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self, self.audioSessionToken != nil else { return }
            defer {
                if !Task.isCancelled { self.routeDebounceTask = nil }
            }
            do {
                self.routeSwitchCount += 1
                try await self.activateSessionAndBuildGraph(
                    voiceProcessing: !self.fallbackDisabledVoiceProcessingForCurrentRoute,
                    onFirstAudioCaptured: onFirstAudioCaptured,
                    onRouteChanged: onRouteChanged,
                    onFatalError: onFatalError
                )
            } catch {
                if !Task.isCancelled, self.audioSessionToken != nil { onFatalError(String(localized: "音频设备切换失败，请重试通话。")) }
            }
        }
    }

    // MARK: - Playback Controls

    // Keep the graph running through interruptions. The render thread pulls
    // PCM from the same bounded queue as VoiceProcessingIO and never waits.
    nonisolated static func makePlaybackSource(_ io: VoiceProcessingAudioIO) throws -> AVAudioSourceNode {
        guard let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                      channels: 1, interleaved: true) else {
            throw ModelTaskError.invalid(String(localized: "音频格式不可用"))
        }
        return AVAudioSourceNode(format: pcm) { _, _, frames, list in
            let buffer = list.pointee.mBuffers
            guard let data = buffer.mData, Int(buffer.mDataByteSize) >= Int(frames) * 2 else {
                return kAudio_ParamError
            }
            io.render(into: data, count: Int(frames) * 2)
            return noErr
        }
    }

    func setDucked(_ ducked: Bool) { output?.setDucked(ducked) }
    func beginPlaybackItem() { output?.beginItem() }
    func finishEnqueuingPlayback() { output?.finishEnqueuing() }
    func enqueuePCM24kMonoInt16(_ data: Data) -> Int { output?.enqueue(data) ?? 0 }
    func playedFrames() -> AVAudioFramePosition { output?.renderedFrames ?? 0 }
    func stopAndDiscardPlayback(resumePlayer: Bool) {
        output?.discardPlayback()
        if !resumePlayer && engine != nil {
            if pcmInput == nil {
                engine?.inputNode.removeTap(onBus: 0)
            }
            engine?.stop()
            engine = nil
            output?.stop()
            output = nil
        }
    }

    private func tearDownNodesOnly() {
        engineObserver?.invalidate()
        engineObserver = nil
        inputWatchdog?.cancel()
        inputWatchdog = nil
        forwarderTask?.cancel()
        forwarderTask = nil
        if pcmInput == nil {
            engine?.inputNode.removeTap(onBus: 0)
        }
        engine?.stop()
        engine = nil
        output?.stop()
        output = nil
    }

    func stop() {
        routeDebounceTask?.cancel()
        routeDebounceTask = nil
        observers.forEach { $0.invalidate() }
        observers.removeAll()
        tearDownNodesOnly()
        masterStream.continuation.finish()
        if let token = audioSessionToken {
            audioSessionToken = nil
            VoiceAudioSession.shared.release(owner: token)
        }
    }
}
