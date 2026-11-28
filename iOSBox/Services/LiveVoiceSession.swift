@preconcurrency import AVFAudio
import Foundation
import Observation
import os
import SwiftData

/// Convert the microphone's negotiated hardware format before it leaves the audio callback.
final class VoiceInputConverter: @unchecked Sendable {
    let converter: AVAudioConverter
    private let framesReceived = OSAllocatedUnfairLock(initialState: 0)
    var capturedFrames: Int { framesReceived.withLock { $0 } }
    let target: AVAudioFormat
    init?(_ input: AVAudioFormat, rate: Double) {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: target) else { return nil }
        self.target = target
        self.converter = converter
    }
    func convert(_ source: AVAudioPCMBuffer) -> Data? {
        let capacity = AVAudioFrameCount(ceil(Double(source.frameLength)*target.sampleRate/source.format.sampleRate)) + 20
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return source
        }
        guard status != .error, let samples = output.int16ChannelData?[0], output.frameLength > 0 else { return nil }
        return Data(bytes: samples, count: Int(output.frameLength)*2)
    }
    func tap(_ continuation: AsyncStream<Data>.Continuation, muted: OSAllocatedUnfairLock<Bool>) -> AVAudioNodeTapBlock {
        { [self] buffer, _ in
            guard let bytes = convert(buffer) else { return }
            framesReceived.withLock { $0 += bytes.count / 2 }
            continuation.yield(muted.withLock { $0 } ? Data(repeating: 0, count: bytes.count) : bytes)
        }
    }
}

protocol LiveVoiceSocket: AnyObject, Sendable {
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
}

extension URLSessionWebSocketTask: LiveVoiceSocket {}

@MainActor @Observable final class LiveVoiceSession {
    private static let instances = NSHashTable<LiveVoiceSession>.weakObjects()

    static func stopForPrivacyLock() {
        for session in instances.allObjects where session.running { session.stop() }
    }

    struct Line: Identifiable {
        var id = UUID()
        let role: MessageRole
        var text: String
        var itemOrder: Int? = nil
        var startedAt = Date()
        var interrupted = false
        var isFinal = false
    }
    var lines: [Line] = []
    private let captureMuted = OSAllocatedUnfairLock(initialState: false)
    var muted = false {
        didSet {
            let value = muted
            captureMuted.withLock { $0 = value }
        }
    }
    @ObservationIgnored var checkpoint: (([Line]) throws -> Void)?
    private var inChat = false
    var status = ""
    private(set) var lastFailure: String?
    var running = false
    private var generation = UUID()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var duplex: VoiceProcessingAudioIO?
    private var socket: (any LiveVoiceSocket)?
    private var session: URLSession?
    private var sender: Task<Void, Never>?
    private var receiver: Task<Void, Never>?
    private var audioStream: AsyncStream<Data>.Continuation?
    private var validateProvider: (() throws -> Void)?
    private var audioSessionToken: UUID?
    private var inputWatchdog: Task<Void, Never>?
    private var routeObserver: NotificationObserverToken?
    private var sessionObservers: [NotificationObserverToken] = []
    private var builtInSpeakerActive = false
    private var utteranceEnded = true
    @ObservationIgnored private weak var activeProviderRef: ProviderConfig?
    @ObservationIgnored private var activeModelID = ""
    @ObservationIgnored private var activeConversationID = UUID()
    @ObservationIgnored private var standaloneMeterRequests: [String: RequestRecord] = [:]
    @ObservationIgnored private var standaloneMeterRows: [UUID: PracticeMeterRecord] = [:]
    @ObservationIgnored private var activeGeminiRecord: RequestRecord?
    @ObservationIgnored private var activeGeminiMeterRow: PracticeMeterRecord?
    @ObservationIgnored private var closedGeminiTurnStatus: RequestStatus? = nil

    /// An injected PCM stream uses the same encoder, socket, VAD and speaker as microphone input.
    @ObservationIgnored private let pcmInput: AsyncStream<Data>?
    @ObservationIgnored var observeMicrophone: ((Data) -> Void)?
    typealias SocketFactory = (URLSession, URLRequest) -> any LiveVoiceSocket
    @ObservationIgnored private let makeSocket: SocketFactory
    init(pcmInput: AsyncStream<Data>? = nil, makeSocket: @escaping SocketFactory = { session, request in
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 4 * 1024 * 1024
        return socket
    }) {
        self.pcmInput = pcmInput
        self.makeSocket = makeSocket
        Self.instances.add(self)
    }

    enum ManualTurn { case idle, preparing, recording, waiting }
    private(set) var manualTurn = ManualTurn.idle
    private(set) var readyForSpeech = false
    private(set) var isFinishing = false
    private(set) var incompleteTranscript = false
    private(set) var usesTapTurns = false
    private(set) var changingTurnMode = false
    private(set) var speakerRequiresTapTurns = false
    private var automaticUtterance: String?
    private var needsGreeting = false
    private var coaching = false
    @ObservationIgnored private var practiceCall: PracticeCall?
    @ObservationIgnored private var checkpointTimer: Task<Void, Never>?
    private(set) var finishedPracticeNormally = false
    private var learnerTurnEndedAt: UInt64?
    private(set) var lastBargeInLocalStopMs: Double?
    var audibleReplyLatencyMs: Int? {
        guard let start = learnerTurnEndedAt, let rendered = duplex?.firstOutputTime, rendered >= start else { return nil }
        return Int((rendered - start) / 1_000_000)
    }
    var speakerGapCount: Int? { duplex?.gapCount }
    var interruptedTutorLines: Set<UUID> { Set(lines.filter { $0.role == .assistant && $0.interrupted }.map(\.id)) }
    @ObservationIgnored private var turnAudio = Data()
    private var activeResponse: String?
    private var cancelledResponses = Set<String>()
    private var cancelEventIDs = Set<String>()
    private var waitingForCommit = false
    private var pendingTranscripts = Set<String>()
    private static let maxTurnBytes = 24_000 * 2 * 60
    static let chatTranscriptionModel = "gpt-4o-mini-transcribe"
    static let practiceTranscriptionModel = "gpt-4o-transcribe"


    var audioReady: Bool { duplex?.isRunning == true || engine?.isRunning == true }
    private var playbackItem: String?
    private var discardedItem: String?
    private var playbackStart: AVAudioFramePosition = 0
    private var playbackFrames: AVAudioFramePosition = 0
    private var receivedPlaybackEnd = false
    private var playbackContentIndex = 0
    private var realtimeItems: [String: (order: Int, startedAt: Date)] = [:]
    private(set) var interruptedPlaybackCount = 0
    private(set) var outputAudioFrames = 0

    static func isOpenAI(_ provider: ProviderConfig) -> Bool {
        provider.protocolType == .openAIResponses && officialHost(provider) == "api.openai.com"
    }

    private static func officialHost(_ provider: ProviderConfig) -> String? {
        guard let url = URLComponents(string: provider.baseURL), url.scheme?.lowercased() == "https",
              url.port == nil || url.port == 443 else { return nil }
        return url.host?.lowercased()
    }

    static func supports(_ provider: ProviderConfig) -> Bool {
        provider.hasConfiguredChatAPI && !provider.apiKey.isEmpty &&
        (isOpenAI(provider) || (provider.protocolType == .gemini && officialHost(provider) == "generativelanguage.googleapis.com"))
    }

    func start(provider: ProviderConfig, model: String, practiceInstructions: String? = nil,
               practiceLanguage: String? = nil, tapToTalk: Bool = false,
               chatContext: ConversationVoiceContext? = nil, practiceCall: PracticeCall? = nil,
               ledgerConversationID: UUID? = nil,
               isCurrent: () -> Bool = { true }) async {
        guard !running, lines.isEmpty, !AppLockController.shared.effectiveIsLocked() else { return }
        running = true
        self.practiceCall = practiceCall
        self.activeProviderRef = provider
        self.activeModelID = model
        self.activeConversationID = ledgerConversationID ?? practiceCall?.chat.id ?? UUID()
        self.standaloneMeterRequests.removeAll()
        self.standaloneMeterRows.removeAll()
        self.activeGeminiRecord = nil
        self.activeGeminiMeterRow = nil
        self.closedGeminiTurnStatus = nil
        finishedPracticeNormally = false
        learnerTurnEndedAt = nil
        lastBargeInLocalStopMs = nil
        lastFailure = nil
        usesTapTurns = tapToTalk
        changingTurnMode = false
        speakerRequiresTapTurns = false
        automaticUtterance = nil
        coaching = practiceInstructions != nil
        inChat = chatContext != nil
        muted = false
        needsGreeting = coaching
        readyForSpeech = false
        isFinishing = false
        incompleteTranscript = false
        manualTurn = .idle
        turnAudio.removeAll()
        pendingTranscripts.removeAll()
        activeResponse = nil
        cancelledResponses.removeAll()
        cancelEventIDs.removeAll()
        waitingForCommit = false
        realtimeItems.removeAll()
        interruptedPlaybackCount = 0; outputAudioFrames = 0
        receivedPlaybackEnd = false
        playbackItem = nil; discardedItem = nil; playbackStart = 0; playbackFrames = 0
        let id = UUID(); generation = id
        do {
            try AppCompliance.requireConsent()
            if pcmInput == nil, !(await AVAudioApplication.requestRecordPermission()) { throw ModelTaskError.invalid(String(localized: "请允许麦克风访问")) }
            guard generation == id, running else { return }
            guard Self.supports(provider), !model.isEmpty else { throw ModelTaskError.invalid(String(localized: "请选择支持实时音频的官方账号和模型")) }
            guard isCurrent() else { throw AppCompliance.RequestChanged() }
            try AppCompliance.requireConsent()
            let openAI = Self.isOpenAI(provider)
            guard !inChat || openAI else { throw LLMError.unavailableModel }
            guard openAI || (!coaching && !usesTapTurns) else { throw LLMError.unavailableModel }
            let originalAddress = provider.baseURL
            let originalProtocol = provider.protocolType
            validateProvider = { [weak provider] in
                guard let provider, provider.modelContext != nil, !provider.isDeleted, provider.isEnabled,
                      provider.protocolType == originalProtocol, provider.baseURL == originalAddress else { throw LLMError.unavailableModel }
            }
            let url: URL
            if openAI {
                var components = URLComponents(string: "wss://api.openai.com/v1/realtime")!
                components.queryItems = [URLQueryItem(name: "model", value: model)]
                guard let endpoint = components.url else { throw LLMError.unavailableModel }
                url = endpoint
            } else {
                url = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
            }
            var request = URLRequest(url: url, timeoutInterval: 30)
            if openAI {
                request.setValue("Bearer " + provider.apiKey, forHTTPHeaderField: "Authorization")
            } else { request.setValue(provider.apiKey, forHTTPHeaderField: "x-goog-api-key") }
            LLMClient.applyCustomHeaders(provider.resolvedCustomHeaders, to: &request)
            let session = URLSession(configuration: .ephemeral, delegate: SameOriginRedirectDelegate.shared, delegateQueue: nil)
            self.session = session
            let socket = makeSocket(session, request); self.socket = socket
            socket.resume()
            if openAI {
                var vad: [String: Any] = ["type": "server_vad", "create_response": true, "interrupt_response": true]
                if coaching { vad["silence_duration_ms"] = 800 }
                let builtInSpeaker = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
                let speakerPractice = coaching && pcmInput == nil && builtInSpeaker
                if speakerPractice { vad["threshold"] = 0.625 }
                var transcription = ["model": coaching ? Self.practiceTranscriptionModel : Self.chatTranscriptionModel]
                if coaching, let practiceLanguage, let language = Locale(identifier: "en").localizedString(forIdentifier: practiceLanguage) {
                    transcription["prompt"] = "This is a spoken \(language) lesson. Transcribe the learner verbatim, including short interruptions, repetitions, grammar mistakes and switches to another language. Preserve the words they actually said."
                }
                var input: [String: Any] = ["format": ["type": "audio/pcm", "rate": 24000],
                    "transcription": transcription,
                    "turn_detection": usesTapTurns ? NSNull() as Any : vad]
                if speakerPractice { input["noise_reduction"] = ["type": "far_field"] }
                var setup: [String: Any] = ["type": "realtime", "output_modalities": ["audio"], "audio": ["input": input]]
                setup["instructions"] = chatContext?.instructions ?? practiceInstructions
                try await Self.send(["type": "session.update", "session": setup], to: socket)
                for turn in chatContext?.history ?? [] {
                    guard running, generation == id else { return }
                    try validateProvider?()
                    try AppCompliance.requireConsent()
                    try await Self.send(turn.event, to: socket)
                }
            } else {
                let setup = ["model": model.hasPrefix("models/") ? model : "models/" + model,
                             "generationConfig": ["responseModalities": ["AUDIO"]],
                             "inputAudioTranscription": [:], "outputAudioTranscription": [:]] as [String: Any]
                try await Self.send(["setup": setup], to: socket)
            }
            guard generation == id else { return }
            status = String(localized: "正在连接语音模型…")
            receiver = Task {
                do {
                    while !Task.isCancelled {
                        let frame = try await socket.receive()
                        guard generation == id else { return }
                        let data: Data
                        switch frame { case .data(let d): data = d; case .string(let s): data = Data(s.utf8); @unknown default: continue }
                        guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                        if let error = event["error"] as? [String: Any] {
                            // The server may finish a response while our targeted cancellation is in flight.
                            if error["code"] as? String == "response_cancel_not_active",
                               let eventID = error["event_id"] as? String, cancelEventIDs.remove(eventID) != nil { continue }
                            throw ModelTaskError.invalid(error["message"] as? String ?? String(localized: "语音服务发生错误"))
                        }
                        if (event["setupComplete"] != nil || (openAI && event["type"] as? String == "session.updated")) && audioSessionToken == nil {
                            status = String(localized: "正在检查麦克风…")
                            try await startAudio(socket, id: id, openAI: openAI)
                            if pcmInput != nil { try await audioBecameReady(socket) }
                        }
                        if openAI {
                            try await receiveOpenAI(event, socket: socket)
                        } else {
                            if let content = event["serverContent"] as? [String: Any] {
                                rotateClosedGeminiTurnIfNeeded(for: content)
                            }
                            if let usageMeta = event["usageMetadata"] as? [String: Any] {
                                recordGeminiUsage(usageMeta)
                            }
                        }
                        if let content = event["serverContent"] as? [String: Any] { receive(content) }
                    }
                } catch { if generation == id { fail(error.localizedDescription) } }
            }
        } catch { if generation == id { fail(error.localizedDescription) } }
    }

    private static func send(_ json: [String: Any], to socket: any LiveVoiceSocket) async throws {
        try await socket.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)))
    }
    private func startAudio(_ socket: any LiveVoiceSocket, id: UUID, openAI: Bool, voiceProcessing: Bool = true) async throws {
        let audio = AVAudioSession.sharedInstance()
        let usesMicrophone = pcmInput == nil
        let token = UUID()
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
        guard generation == id, running else { throw CancellationError() }
        builtInSpeakerActive = audio.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        if openAI, coaching || inChat, pcmInput == nil {
            routeObserver?.invalidate()
            routeObserver = NotificationObserverToken(
                name: AVAudioSession.routeChangeNotification,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == id else { return }
                    self.builtInSpeakerActive = AVAudioSession.sharedInstance().currentRoute.outputs.contains {
                        $0.portType == .builtInSpeaker
                    }
                }
            }
        }
        if coaching && openAI && !usesTapTurns && !voiceProcessing && pcmInput == nil {
            var echoCancelled = false
            if #available(iOS 18.2, *) { echoCancelled = audio.isEchoCancelledInputEnabled }
            speakerRequiresTapTurns = builtInSpeakerActive && !echoCancelled
        }
        if pcmInput == nil {
            sessionObservers.forEach { $0.invalidate() }
            sessionObservers = [
                NotificationObserverToken(
                    name: AVAudioSession.interruptionNotification,
                    queue: .main
                ) { [weak self] note in
                    let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == id else { return }
                        if raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began {
                            self.fail(String(localized: "通话被系统音频中断。"))
                        }
                    }
                },
                NotificationObserverToken(
                    name: .AVAudioEngineConfigurationChange,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == id else { return }
                        if let engine = self.engine, !engine.isRunning {
                            self.fail(String(localized: "音频设备已切换，请重新开始通话。"))
                        }
                    }
                }
            ]
        }
        let captureRate = openAI ? 24000 : 16000
        let frames: AsyncStream<Data>
        var captureFrames: (() -> Int)?
        if pcmInput == nil && openAI && voiceProcessing {
            let io = VoiceProcessingAudioIO(bufferMilliseconds: coaching ? 2_400 : 240, captureMuted: captureMuted)
            do { try io.start() }
            catch {
                try await startAudio(socket, id: id, openAI: openAI, voiceProcessing: false)
                return
            }
            duplex = io
            frames = io.microphone
            captureFrames = { io.capturedFrames }
        } else {
            let engine = AVAudioEngine(), player = AVAudioPlayerNode()
            guard let playback = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1) else { throw ModelTaskError.invalid(String(localized: "音频格式不可用")) }
            if let pcmInput { frames = pcmInput }
            else {
                let input = engine.inputNode
                do { try input.setVoiceProcessingEnabled(voiceProcessing) }
                catch where voiceProcessing {
                    try await startAudio(socket, id: id, openAI: openAI, voiceProcessing: false)
                    return
                }
                let format = input.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0, let convert = VoiceInputConverter(format, rate: Double(captureRate)) else { throw ModelTaskError.invalid(String(localized: "音频格式不可用")) }
                captureFrames = { convert.capturedFrames }
                let stream = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(10))
                frames = stream.stream
                audioStream = stream.continuation
                input.installTap(onBus: 0, bufferSize: 1024, format: format, block: convert.tap(stream.continuation, muted: captureMuted))
            }
            engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: playback)
            self.engine = engine; self.player = player
            engine.prepare(); try engine.start(); player.play()
        }
        if let captureFrames {
            inputWatchdog = Task { [weak self] in
                var previousFrames = 0
                var announced = false
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, let self, generation == id else { return }
                    let currentFrames = captureFrames()
                    if currentFrames - previousFrames >= captureRate / 2 {
                        if !announced {
                            announced = true
                            do { try await audioBecameReady(socket) }
                            catch {
                                if generation == id { fail(error.localizedDescription) }
                                return
                            }
                        }
                        previousFrames = currentFrames
                        continue
                    }
                    // A duplex graph can render a single buffer before its input clock stalls.
                    if voiceProcessing && !announced {
                        stopAudioGraph()
                        do { try await startAudio(socket, id: id, openAI: openAI, voiceProcessing: false) }
                        catch { if generation == id { fail(error.localizedDescription) } }
                    } else {
                        fail(String(localized: "麦克风没有提供音频，请检查输入设备后重试。"))
                    }
                    return
                }
            }
        }
        sender = Task {
            do {
                var automaticPacket = Data()
                var microphoneGate = PracticeMicrophoneGate()
                for await bytes in frames {
                    try Task.checkCancellation()
                    let effectiveBytes: Data
                    if muted {
                        microphoneGate.reset()
                        effectiveBytes = Data(repeating: 0, count: bytes.count)
                    } else {
                        effectiveBytes = bytes
                    }
                    observeMicrophone?(effectiveBytes)
                    try AppCompliance.requireConsent()
                    try validateProvider?()
                    if coaching && !readyForSpeech { continue }
                    if usesTapTurns {
                        guard manualTurn == .recording, !isFinishing, !muted, turnAudio.count < Self.maxTurnBytes else { continue }
                        turnAudio.append(effectiveBytes.prefix(Self.maxTurnBytes - turnAudio.count))
                        if turnAudio.count == Self.maxTurnBytes {
                            status = String(localized: "已录满一分钟，点「说完了」发送。")
                        }
                        continue
                    }
                    if isFinishing || changingTurnMode { automaticPacket.removeAll(keepingCapacity: true); continue }
                    if openAI {
                        if duplex != nil {
                            // The hardware callback may be only a few milliseconds; coalesce it before each socket send.
                            automaticPacket.append(effectiveBytes)
                            if automaticPacket.count < 1_920 { continue }
                        }
                        var data = duplex == nil ? effectiveBytes : automaticPacket
                        automaticPacket.removeAll(keepingCapacity: true)
                        if (coaching || inChat), let duplex {
                            if muted {
                                continue
                            }
                            guard let gated = microphoneGate.process(data, speakerAudible: builtInSpeakerActive && duplex.speakerRecentlyRendered) else { continue }
                            data = gated
                        }
                        if muted { data = Data(repeating: 0, count: data.count) }
                        try await Self.send(["type": "input_audio_buffer.append", "audio": data.base64EncodedString()], to: socket)
                        continue
                    }
                    try await Self.send(["realtimeInput": ["audio": ["mimeType":"audio/pcm;rate=16000", "data":effectiveBytes.base64EncodedString()]]], to: socket)
                }
            } catch { if generation == id && !Task.isCancelled { fail(error.localizedDescription) } }
        }
    }

    private func audioBecameReady(_ socket: any LiveVoiceSocket) async throws {
        guard !readyForSpeech, !isFinishing else { return }
        readyForSpeech = true
        if let practiceCall {
            practiceCall.connected()
            try savePracticeCheckpoint()
            let id = generation
            checkpointTimer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(15))
                    guard !Task.isCancelled, let self, generation == id else { return }
                    do { try savePracticeCheckpoint() } catch { fail(error.localizedDescription); return }
                }
            }
        }
        if speakerRequiresTapTurns {
            // Raw speaker capture otherwise sends the tutor's own voice back to VAD as a learner turn.
            await switchToTapTurns()
            guard running, usesTapTurns, !isFinishing else { return }
        }
        status = usesTapTurns ? String(localized: "轮流发言已就绪") : String(localized: "正在通话 · 可以直接插话")
        if needsGreeting {
            needsGreeting = false
            if usesTapTurns { manualTurn = .waiting }
            try validateProvider?()
            try AppCompliance.requireConsent()
            try await Self.send(["type": "response.create"], to: socket)
        }
    }

    /// Change turn detection on the existing practice session, retaining the conversation.
    func switchToTapTurns() async {
        guard coaching, readyForSpeech, !usesTapTurns, !changingTurnMode, !isFinishing, let socket else { return }
        let id = generation
        changingTurnMode = true
        do {
            try AppCompliance.requireConsent()
            try validateProvider?()
            if automaticUtterance != nil {
                try await flushAutomaticTurn(socket)
                for _ in 0..<25 where automaticUtterance != nil {
                    guard generation == id, !isFinishing else { return }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard automaticUtterance == nil else {
                    changingTurnMode = false
                    status = String(localized: "请等当前发言结束后再次切换。")
                    return
                }
            }
            guard generation == id, !isFinishing else { return }
            let input: [String: Any] = ["turn_detection": NSNull()]
            try await Self.send(["type": "session.update", "session": ["type": "realtime", "audio": ["input": input]]], to: socket)
            for _ in 0..<50 where changingTurnMode {
                guard generation == id, !isFinishing else { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            if generation == id && changingTurnMode { fail(String(localized: "语音服务未确认发言方式。")) }
        } catch { if generation == id { fail(error.localizedDescription) } }
    }

    private func flushAutomaticTurn(_ socket: any LiveVoiceSocket) async throws {
        // The microphone is already gated. One second of silence closes an open VAD turn.
        let silence = Data(repeating: 0, count: 48_000).base64EncodedString()
        try await Self.send(["type": "input_audio_buffer.append", "audio": silence], to: socket)
    }

    /// In manual mode the speaker stays silent throughout the learner's turn. Only that turn's PCM is sent.
    func beginManualTurn() async {
        guard usesTapTurns, readyForSpeech, !isFinishing, manualTurn == .idle, let socket else { return }
        let id = generation
        manualTurn = .preparing
        let truncate = interruptPlayback()
        do {
            try validateProvider?()
            try AppCompliance.requireConsent()
            if let response = activeResponse { try await cancelResponse(response, on: socket) }
            if let truncate { try await Self.send(truncate, to: socket) }
            guard generation == id, !isFinishing else { return }
            turnAudio.removeAll(keepingCapacity: true)
            manualTurn = .recording
            try savePracticeCheckpoint()
            status = String(localized: "正在听你说")
        } catch { if generation == id { fail(error.localizedDescription) } }
    }

    private func cancelResponse(_ response: String, on socket: any LiveVoiceSocket) async throws {
        guard cancelledResponses.insert(response).inserted else { return }
        let eventID = UUID().uuidString
        cancelEventIDs.insert(eventID)
        try await Self.send(["type": "response.cancel", "response_id": response, "event_id": eventID], to: socket)
    }

    func submitManualTurn() async {
        guard manualTurn == .recording, let socket else { return }
        let audio = turnAudio
        turnAudio = Data()
        guard audio.count >= 4_800 else {
            manualTurn = .idle
            do { try savePracticeCheckpoint() } catch { fail(error.localizedDescription); return }
            status = String(localized: "这句太短，请再说一次。")
            return
        }
        let id = generation
        manualTurn = .waiting
        learnerTurnEndedAt = DispatchTime.now().uptimeNanoseconds
        status = String(localized: "正在等待陪练回应…")
        do {
            waitingForCommit = true
            for offset in stride(from: 0, to: audio.count, by: 48_000) {
                guard generation == id else { return }
                try AppCompliance.requireConsent()
                try validateProvider?()
                let chunk = audio[offset..<min(offset + 48_000, audio.count)]
                try await Self.send(["type": "input_audio_buffer.append", "audio": chunk.base64EncodedString()], to: socket)
            }
            try await Self.send(["type": "input_audio_buffer.commit"], to: socket)
            if !isFinishing { try await Self.send(["type": "response.create"], to: socket) }
        } catch { if generation == id { fail(error.localizedDescription) } }
    }

    func finishPractice() async { await finishWithTranscript() }

    /// Drain the final user transcript before closing the realtime socket.
    func finishWithTranscript() async {
        guard running, !isFinishing else { return }
        isFinishing = true
        let id = generation
        if inChat || practiceCall != nil { _ = interruptPlayback(resumePlayer: false) }
        player?.stop()
        duplex?.discardPlayback()
        if manualTurn == .recording { turnAudio.removeAll(); manualTurn = .idle }
        status = String(localized: "正在保存最后一句…")
        if !usesTapTurns, readyForSpeech, let socket {
            try? await flushAutomaticTurn(socket)
        }
        if practiceCall != nil, let activeResponse, let socket { try? await cancelResponse(activeResponse, on: socket) }
        for tick in 0..<40 {
            guard generation == id, !Task.isCancelled else { return }
            if !waitingForCommit && pendingTranscripts.isEmpty && (activeResponse == nil || practiceCall == nil) && (usesTapTurns || tick >= 8) { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard generation == id else { return }
        incompleteTranscript = incompleteTranscript || waitingForCommit || !pendingTranscripts.isEmpty
        finishedPracticeNormally = true
        stop()
    }

    private func playedFrames() -> AVAudioFramePosition {
        if let duplex { return duplex.renderedFrames }
        guard let time = player?.lastRenderTime, let position = player?.playerTime(forNodeTime: time) else { return 0 }
        return position.sampleTime
    }

    var renderedItemFrames: AVAudioFramePosition {
        max(0, min(playbackFrames, playedFrames() - playbackStart))
    }

    var longestSpeakerGapMilliseconds: Int? { duplex.map { $0.longestGapFrames / 24 } }
    var finishedPlayingItem: Bool { receivedPlaybackEnd && playbackFrames > 0 && renderedItemFrames == playbackFrames }
    var remainingItemFrames: AVAudioFramePosition { playbackFrames - renderedItemFrames }

    private func rememberItem(_ id: String) {
        if realtimeItems[id] == nil { realtimeItems[id] = (realtimeItems.count, Date()) }
    }

    // Input transcriptions may finish after the assistant has already started speaking.
    private func transcribe(item: String, role: MessageRole, text: String, final: Bool = false) {
        guard !text.isEmpty else { return }
        rememberItem(item)
        guard let turn = realtimeItems[item] else { return }
        let order = turn.order
        if let index = lines.lastIndex(where: { $0.itemOrder == order }) {
            if final { lines[index].text = text } else { lines[index].text += text }
            lines[index].isFinal = final
        } else {
            let index = lines.firstIndex { ($0.itemOrder ?? -1) > order } ?? lines.endIndex
            lines.insert(Line(role: role, text: text, itemOrder: order, startedAt: turn.startedAt, isFinal: final), at: index)
        }
    }

    private func receiveOpenAI(_ event: [String: Any], socket: any LiveVoiceSocket) async throws {
        let item = event["item_id"] as? String
        let responseID = event["response_id"] as? String
        let isCancelledOutput = responseID.map(cancelledResponses.contains) == true
        switch event["type"] as? String {
        case "session.updated" where changingTurnMode && !isFinishing:
            changingTurnMode = false
            usesTapTurns = true
            manualTurn = .idle
            status = String(localized: "轮流发言已就绪")
        case "conversation.item.added", "conversation.item.created":
            if let details = event["item"] as? [String: Any], let id = details["id"] as? String { rememberItem(id) }
        case "response.created":
            if let response = event["response"] as? [String: Any] { activeResponse = response["id"] as? String }
            if let activeResponse {
                if let practiceCall {
                    try practiceCall.meter(activeResponse, kind: .practiceVoice)
                } else {
                    meterStandaloneRealtime(activeResponse, kind: .practiceVoice)
                }
            }
            if usesTapTurns, manualTurn == .preparing || manualTurn == .recording, let activeResponse {
                // A reply to the last automatic turn can start after the switch has been acknowledged.
                try await cancelResponse(activeResponse, on: socket)
                return
            }
            if usesTapTurns && manualTurn == .waiting {
                manualTurn = .idle
                status = String(localized: "点「我来说」开始下一句。")
            }
        case "response.output_audio.delta":
            guard !isFinishing, !isCancelledOutput, let item, item != discardedItem, let data = event["delta"] as? String else { return }
            if playbackItem != item {
                duplex?.beginItem()
                receivedPlaybackEnd = false
                playbackStart = max(playedFrames(), playbackStart + playbackFrames)
                playbackFrames = 0
                playbackItem = item
                playbackContentIndex = event["content_index"] as? Int ?? 0
            }
            let frames = playPCM(data)
            playbackFrames += AVAudioFramePosition(frames)
            outputAudioFrames += frames
        case "input_audio_buffer.speech_started":
            let detectedAt = DispatchTime.now().uptimeNanoseconds
            if inChat {
                if let item { rememberItem(item) }
                // VAD cancels generation server-side. Drop packets already in flight for that response.
                if let activeResponse { cancelledResponses.insert(activeResponse) }
            }
            if coaching || inChat, let item {
                automaticUtterance = item
                pendingTranscripts.insert(item)
            }
            if let truncate = interruptPlayback() {
                lastBargeInLocalStopMs = Double(DispatchTime.now().uptimeNanoseconds - detectedAt) / 1_000_000
                try await Self.send(truncate, to: socket)
                try checkpoint?(lines)
            }
            try savePracticeCheckpoint()
        case "input_audio_buffer.speech_stopped":
            learnerTurnEndedAt = DispatchTime.now().uptimeNanoseconds
        case "response.output_audio.done":
            if let item, item == playbackItem {
                receivedPlaybackEnd = true
                duplex?.finishEnqueuing()
            }
        case "input_audio_buffer.committed":
            if inChat, let item { rememberItem(item) }
            if automaticUtterance == item { automaticUtterance = nil }
            waitingForCommit = false
            if coaching || inChat, let item { pendingTranscripts.insert(item) }
            if let item {
                if let practiceCall {
                    try practiceCall.meter(item, kind: .practiceTranscription)
                } else {
                    meterStandaloneRealtime(item, kind: .practiceTranscription)
                }
            }
            try savePracticeCheckpoint()
        case "conversation.item.input_audio_transcription.failed":
            if let item { pendingTranscripts.remove(item) }
            incompleteTranscript = true
            if let item {
                if let practiceCall {
                    try practiceCall.meter(item, kind: .practiceTranscription, status: .failed)
                } else {
                    meterStandaloneRealtime(item, kind: .practiceTranscription, status: .failed)
                }
            }
            try savePracticeCheckpoint()
        case "response.output_audio_transcript.delta":
            if !isFinishing, !isCancelledOutput, let item, item != discardedItem, let text = event["delta"] as? String {
                transcribe(item: item, role: .assistant, text: text)
            }
        case "response.output_audio_transcript.done":
            if !isFinishing, !isCancelledOutput, let item, item != discardedItem, let text = event["transcript"] as? String {
                transcribe(item: item, role: .assistant, text: text, final: true)
                try savePracticeCheckpoint()
                try checkpoint?(lines)
            }
        case "conversation.item.input_audio_transcription.delta":
            if inChat, let item, let text = event["delta"] as? String {
                transcribe(item: item, role: .user, text: text)
            }
        case "conversation.item.input_audio_transcription.completed":
            if let item { pendingTranscripts.remove(item) }
            if let item {
                if let practiceCall {
                    try practiceCall.meter(item, kind: .practiceTranscription, usage: event["usage"] as? [String: Any], status: .succeeded)
                } else {
                    meterStandaloneRealtime(item, kind: .practiceTranscription, usage: event["usage"] as? [String: Any], status: .succeeded)
                }
            }
            if let item, let text = event["transcript"] as? String {
                transcribe(item: item, role: .user, text: text, final: true)
                try savePracticeCheckpoint()
                try checkpoint?(lines)
            }
        case "response.done":
            if let response = event["response"] as? [String: Any], let id = response["id"] as? String {
                let status: RequestStatus = switch response["status"] as? String {
                case "completed": .succeeded
                case "cancelled": .cancelled
                case "failed": .failed
                default: .incomplete
                }
                if let practiceCall {
                    try practiceCall.meter(id, kind: .practiceVoice, usage: response["usage"] as? [String: Any], status: status)
                } else {
                    meterStandaloneRealtime(id, kind: .practiceVoice, usage: response["usage"] as? [String: Any], status: status)
                }
            }
            if let response = event["response"] as? [String: Any], response["status"] as? String == "failed" {
                let details = response["status_details"] as? [String: Any]
                let error = details?["error"] as? [String: Any]
                throw ModelTaskError.invalid(error?["message"] as? String ?? String(localized: "语音服务发生错误"))
            }
            if let response = event["response"] as? [String: Any], response["id"] as? String == activeResponse {
                activeResponse = nil
            }
            utteranceEnded = true
        default: break
        }
    }

    private func interruptPlayback(resumePlayer: Bool = true) -> [String: Any]? {
        guard let item = playbackItem else { return nil }
        let heard = renderedItemFrames
        let pending = playbackFrames - heard
        let cutShort = pending > 0 || !receivedPlaybackEnd
        if inChat || practiceCall != nil, cutShort, let index = lines.lastIndex(where: { $0.itemOrder == realtimeItems[item]?.order }) {
            lines[index].interrupted = true
        }
        if cutShort { discardedItem = item }
        player?.stop()
        if resumePlayer, engine?.isRunning == true {
            player?.play()
        }
        duplex?.discardPlayback()
        playbackItem = nil
        playbackFrames = 0
        receivedPlaybackEnd = false
        playbackStart = 0
        utteranceEnded = true
        guard cutShort else { return nil }
        interruptedPlaybackCount += 1
        return ["type": "conversation.item.truncate", "item_id": item,
                "content_index": playbackContentIndex, "audio_end_ms": heard * 1000 / 24000]
    }

    private func rotateClosedGeminiTurnIfNeeded(for content: [String: Any]) {
        let startsNewTurnActivity = content["modelTurn"] != nil
            || content["inputTranscription"] != nil
            || content["outputTranscription"] != nil
        guard let closedStatus = closedGeminiTurnStatus, startsNewTurnActivity else { return }
        if let record = activeGeminiRecord, record.status == .running {
            record.finish(closedStatus, elapsedMs: max(1, Int(Date().timeIntervalSince(record.startedAt) * 1000)))
            if let ctx = activeProviderRef?.modelContext, PersistenceController.canCommitUserData(in: ctx) {
                try? ctx.save()
            }
        }
        activeGeminiRecord = nil
        activeGeminiMeterRow = nil
        closedGeminiTurnStatus = nil
    }

    func receive(_ content: [String: Any]) {
        rotateClosedGeminiTurnIfNeeded(for: content)
        if content["interrupted"] as? Bool == true {
            player?.stop()
            if engine?.isRunning == true {
                player?.play()
            }
            utteranceEnded = true
            finishGeminiTurn(status: .cancelled)
        }
        for (key, role) in [("inputTranscription", MessageRole.user), ("outputTranscription", .assistant)] {
            if let trans = content[key] as? [String: Any], let text = trans["text"] as? String, !text.isEmpty {
                if !utteranceEnded, let last = lines.indices.last, lines[last].role == role { lines[last].text += text }
                else { lines.append(Line(role: role, text: text)) }
                utteranceEnded = false
            }
        }
        if content["turnComplete"] as? Bool == true {
            utteranceEnded = true
            finishGeminiTurn(status: .succeeded)
        }
        guard let turn = content["modelTurn"] as? [String: Any], let parts = turn["parts"] as? [[String: Any]] else { return }
        for part in parts {
            guard let blob = part["inlineData"] as? [String: Any], let mime = blob["mimeType"] as? String,
                  mime.hasPrefix("audio/pcm"), let base64 = blob["data"] as? String else { continue }
            outputAudioFrames += playPCM(base64)
        }
    }

    private func playPCM(_ base64: String) -> Int {
        guard let data = Data(base64Encoded: base64), data.count >= 2, data.count.isMultiple(of: 2) else { return 0 }
        if let duplex { duplex.enqueue(data); return data.count / 2 }
        guard engine?.isRunning == true,
              let player, let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count / 2)),
              let samples = buffer.floatChannelData?[0] else { return 0 }
        buffer.frameLength = buffer.frameCapacity
        data.withUnsafeBytes { bytes in
            for i in 0..<Int(buffer.frameLength) {
                samples[i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 2*i, as: Int16.self))) / 32768
            }
        }
        player.scheduleBuffer(buffer)
        return Int(buffer.frameLength)
    }
    private func stopAudioGraph() {
        sessionObservers.forEach { $0.invalidate() }
        sessionObservers.removeAll()
        routeObserver?.invalidate()
        routeObserver = nil
        inputWatchdog?.cancel()
        inputWatchdog = nil
        sender?.cancel()
        sender = nil
        audioStream?.finish(); audioStream = nil
        if pcmInput == nil { engine?.inputNode.removeTap(onBus: 0) }
        player?.stop(); engine?.stop(); engine = nil; player = nil
        duplex?.stop(); duplex = nil
        if let token = audioSessionToken {
            audioSessionToken = nil
            VoiceAudioSession.shared.release(owner: token)
        }
    }

    private func fail(_ message: String) {
        stop()
        lastFailure = message
        status = message
    }

    func stop() {
        if inChat || practiceCall != nil { _ = interruptPlayback(resumePlayer: false) }
        checkpointTimer?.cancel(); checkpointTimer = nil
        if (coaching || inChat) && (waitingForCommit || !pendingTranscripts.isEmpty || !turnAudio.isEmpty) {
            incompleteTranscript = true
        }
        generation = UUID(); validateProvider = nil
        sender?.cancel(); receiver?.cancel(); sender = nil; receiver = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        session?.invalidateAndCancel(); session = nil
        stopAudioGraph()
        turnAudio = Data()
        readyForSpeech = false
        isFinishing = false
        changingTurnMode = false
        manualTurn = .idle
        running = false; utteranceEnded = true; status = String(localized: "通话已结束")
        finalizeStandaloneMeters()
        do { try savePracticeIfNeeded() } catch { lastFailure = error.localizedDescription }
    }

    func configureStandaloneMetering(provider: ProviderConfig, modelID: String, conversationID: UUID) {
        activeProviderRef = provider
        activeModelID = modelID
        activeConversationID = conversationID
        standaloneMeterRequests.removeAll()
        standaloneMeterRows.removeAll()
        activeGeminiRecord = nil
        activeGeminiMeterRow = nil
        closedGeminiTurnStatus = nil
    }

    func meterStandaloneRealtime(
        _ key: String,
        kind: RequestKind,
        usage: [String: Any]? = nil,
        status: RequestStatus = .running
    ) {
        guard let provider = activeProviderRef,
              !provider.isDeleted,
              let context = provider.modelContext,
              PersistenceController.canCommitUserData(in: context) else { return }
        let id = kind.rawValue + "/" + key
        let record: RequestRecord
        if let existing = standaloneMeterRequests[id] {
            guard existing.status == .running, status != .running else { return }
            record = existing
        } else {
            let modelID = kind == .practiceTranscription ? "gpt-4o-mini-transcribe" : activeModelID
            let spec = provider.models.first { $0.id == modelID } ?? ModelSpec(id: modelID)
            record = RequestRecord(
                target: provider.makeTarget(for: spec),
                spec: spec,
                conversationID: activeConversationID,
                messageID: UUID(),
                kind: kind
            )
            record.isStreamed = false
            context.insert(record)
            standaloneMeterRequests[id] = record
            if let row = try? PracticeMeterRecord(requestID: record.id, meter: .init(usage: nil, kind: kind, rates: spec.audioRates)) {
                context.insert(row)
                standaloneMeterRows[record.id] = row
            }
        }
        if status != .running {
            if let row = standaloneMeterRows[record.id] {
                let rates = (try? JSONDecoder().decode(PracticeMeter.self, from: row.data))?.rates
                let meter = PracticeMeter(usage: usage, kind: kind, rates: rates)
                record.promptTokens = meter.input
                record.completionTokens = meter.output
                record.cachedTokens = meter.cached
                if let encoded = try? JSONEncoder().encode(meter) {
                    row.data = encoded
                }
            }
            record.finish(status, elapsedMs: max(0, Int(Date().timeIntervalSince(record.startedAt) * 1000)))
        }
        try? context.save()
    }

    func recordGeminiUsage(_ usageMeta: [String: Any]) {
        guard practiceCall == nil,
              let provider = activeProviderRef,
              !provider.isDeleted,
              let context = provider.modelContext,
              PersistenceController.canCommitUserData(in: context) else { return }
        let prompt = LLMUsage.combined(
            usageMeta["promptTokenCount"] as? Int,
            usageMeta["toolUsePromptTokenCount"] as? Int
        )
        let candidates = LLMUsage.combined(
            (usageMeta["responseTokenCount"] as? Int) ?? (usageMeta["candidatesTokenCount"] as? Int),
            usageMeta["thoughtsTokenCount"] as? Int
        )
        let cached = LLMUsage.valid(usageMeta["cachedContentTokenCount"] as? Int)
        guard prompt != nil || candidates != nil else { return }

        func audioTokenCount(in details: Any?) -> Int? {
            guard let list = details as? [[String: Any]], !list.isEmpty else { return nil }
            var sum = 0
            var sawModality = false
            for entry in list {
                guard let rawModality = entry["modality"] as? String else { continue }
                sawModality = true
                if rawModality.uppercased() == "AUDIO", let count = LLMUsage.valid(entry["tokenCount"] as? Int) {
                    sum = LLMUsage.saturatedSum(sum, count)
                }
            }
            return sawModality ? LLMUsage.valid(sum) : nil
        }

        let audioIn = audioTokenCount(in: usageMeta["promptTokensDetails"]) ?? prompt
        let audioOut = audioTokenCount(in: usageMeta["responseTokensDetails"] ?? usageMeta["candidatesTokensDetails"]) ?? candidates
        let cachedAudio = audioTokenCount(in: usageMeta["cacheTokensDetails"]) ?? cached

        let spec = provider.models.first { $0.id == activeModelID } ?? ModelSpec(id: activeModelID)
        let record: RequestRecord
        if let existing = activeGeminiRecord {
            record = existing
        } else {
            let created = RequestRecord(
                target: provider.makeTarget(for: spec),
                spec: spec,
                conversationID: activeConversationID,
                messageID: UUID(),
                kind: .practiceVoice
            )
            created.isStreamed = false
            context.insert(created)
            activeGeminiRecord = created
            record = created
            if let row = try? PracticeMeterRecord(requestID: created.id, meter: PracticeMeter(rates: spec.audioRates)) {
                context.insert(row)
                activeGeminiMeterRow = row
            }
        }

        record.promptTokens = prompt
        record.completionTokens = candidates
        record.cachedTokens = cached
        if let row = activeGeminiMeterRow {
            let meter = PracticeMeter(
                input: prompt,
                output: candidates,
                audioInput: audioIn.map { min($0, prompt ?? $0) },
                audioOutput: audioOut.map { min($0, candidates ?? $0) },
                cached: cached,
                cachedAudio: cachedAudio.map { min($0, min(cached ?? $0, audioIn ?? $0)) },
                rates: spec.audioRates
            )
            if let encoded = try? JSONEncoder().encode(meter) {
                row.data = encoded
            }
        }
        if let closedStatus = closedGeminiTurnStatus, record.status == .running {
            record.finish(closedStatus, elapsedMs: max(1, Int(Date().timeIntervalSince(record.startedAt) * 1000)))
        }
        try? context.save()
    }

    private func finishGeminiTurn(status: RequestStatus) {
        closedGeminiTurnStatus = status
        guard let record = activeGeminiRecord, record.status == .running else { return }
        record.finish(status, elapsedMs: max(1, Int(Date().timeIntervalSince(record.startedAt) * 1000)))
        if let ctx = activeProviderRef?.modelContext, PersistenceController.canCommitUserData(in: ctx) {
            try? ctx.save()
        }
    }

    private func finalizeStandaloneMeters() {
        var mutated = false
        let now = Date()
        for request in standaloneMeterRequests.values where request.status == .running {
            request.finish(.interrupted, elapsedMs: max(0, Int(now.timeIntervalSince(request.startedAt) * 1000)), now: now)
            mutated = true
        }
        if let gemini = activeGeminiRecord, gemini.status == .running {
            gemini.finish(closedGeminiTurnStatus ?? .interrupted, elapsedMs: max(1, Int(now.timeIntervalSince(gemini.startedAt) * 1000)), now: now)
            mutated = true
        }
        if mutated, let ctx = activeProviderRef?.modelContext, PersistenceController.canCommitUserData(in: ctx) {
            try? ctx.save()
        }
        standaloneMeterRequests.removeAll()
        standaloneMeterRows.removeAll()
        activeGeminiRecord = nil
        activeGeminiMeterRow = nil
        closedGeminiTurnStatus = nil
    }

    private func savePracticeCheckpoint() throws {
        try practiceCall?.checkpoint(lines, incomplete: incompleteTranscript, tapToTalk: speakerRequiresTapTurns ? nil : usesTapTurns, interrupted: interruptedTutorLines,
                                     pending: waitingForCommit || !pendingTranscripts.isEmpty || manualTurn == .recording)
    }

    func savePracticeIfNeeded() throws {
        try practiceCall?.close(self, completed: finishedPracticeNormally)
        practiceCall = nil
    }
}
