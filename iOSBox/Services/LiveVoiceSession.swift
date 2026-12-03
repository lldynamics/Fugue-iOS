@preconcurrency import AVFAudio
import Foundation
import FugueCore
import FugueLLM
import Observation
import os
import SwiftData
import UIKit

protocol LiveVoiceSocket: AnyObject, Sendable {
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
}

extension URLSessionWebSocketTask: LiveVoiceSocket {}

@MainActor
@Observable
final class LiveVoiceSession {
    private static let instances = NSHashTable<LiveVoiceSession>.weakObjects()

    static func stopForPrivacyLock() {
        for session in instances.allObjects where session.running {
            session.stop()
        }
    }

    struct Line: Identifiable, Equatable, Sendable {
        var id = UUID()
        let role: MessageRole
        var text: String
        var itemOrder: Int? = nil
        var startedAt = Date()
        var interrupted = false
        var isFinal = false
    }

    enum ManualTurn: Equatable {
        case idle, preparing, recording, waiting
    }

    static let chatTranscriptionModel = RealtimeVoiceHostPolicy.openAIChatTranscriptionModel
    static let practiceTranscriptionModel = RealtimeVoiceHostPolicy.openAIPracticeTranscriptionModel

    var lines: [Line] = []
    private let captureMuted = OSAllocatedUnfairLock(initialState: false)
    var muted = false {
        didSet {
            let value = muted
            captureMuted.withLock { $0 = value }
            if value { inputAudioLevel = 0 }
        }
    }

    @ObservationIgnored var checkpoint: (([Line]) throws -> Void)?
    var status = ""
    private(set) var lastFailure: String?
    var running = false
    private(set) var connectedAt: Date?
    private(set) var endedAt: Date?
    var elapsedCallSeconds: TimeInterval {
        guard let connectedAt else { return 0 }
        return max(0, (endedAt ?? Date()).timeIntervalSince(connectedAt))
    }
    private(set) var inputAudioLevel: Double = 0
    private(set) var outputAudioLevel: Double = 0

    private(set) var manualTurn = ManualTurn.idle
    private(set) var readyForSpeech = false
    private(set) var isFinishing = false
    private(set) var incompleteTranscript = false
    private(set) var usesTapTurns = false
    private(set) var changingTurnMode = false
    private(set) var speakerRequiresTapTurns = false
    private(set) var finishedPracticeNormally = false
    private(set) var lastBargeInLocalStopMs: Double?
    private(set) var interruptedPlaybackCount = 0
    private(set) var outputAudioFrames = 0
    private(set) var sentImageFrameCount = 0
    private(set) var lastSharedImageThumbnail: Data?
    private(set) var activeToolCallLabel: String?
    private(set) var executedToolCallCount = 0

    @ObservationIgnored var toolHandler: (@MainActor (_ callID: String, _ name: String, _ argumentsJSON: String) async -> (label: String, outputJSON: String))?
    @ObservationIgnored private var activeToolTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeToolLabels: [String: String] = [:]
    private static let maximumToolCallsPerSession = 24
    private static let maximumImageFrameBytes = 2 * 1024 * 1024

    @ObservationIgnored private let pcmInput: AsyncStream<Data>?
    @ObservationIgnored var observeMicrophone: ((Data) -> Void)?
    typealias SocketFactory = (URLSession, URLRequest) -> any LiveVoiceSocket
    @ObservationIgnored private let makeSocket: SocketFactory

    @ObservationIgnored private var audioPipeline: VoiceAudioPipeline?
    @ObservationIgnored private let usageRecorder = RealtimeUsageRecorder()
    @ObservationIgnored private var directGeminiAdapter = GeminiLiveVoiceAdapter()
    @ObservationIgnored private var activeAdapter: (any RealtimeVoiceProtocolAdapter)?
    @ObservationIgnored private var activeBackend: RealtimeVoiceBackend = .openAI
    @ObservationIgnored private var initialHistory: [RealtimeHistoryTurn] = []
    @ObservationIgnored private var activeConfig = RealtimeSessionConfiguration(model: "")

    private var generation = UUID()
    private var inChat = false
    private var coaching = false
    private var needsGreeting = false
    private var socket: (any LiveVoiceSocket)?
    private var session: URLSession?
    private var sender: Task<Void, Never>?
    private var receiver: Task<Void, Never>?
    private var validateProvider: (() throws -> Void)?
    private var validateSocketConnection: (() throws -> Void)?
    @ObservationIgnored private weak var activeProviderRef: ProviderConfig?
    @ObservationIgnored private var practiceCall: PracticeCall?
    @ObservationIgnored private var checkpointTimer: Task<Void, Never>?

    private var learnerTurnEndedAt: UInt64?
    private var automaticUtterance: String?
    @ObservationIgnored private var turnAudio = Data()
    private var activeResponse: String?
    private var cancelledResponses = Set<String>()
    private var cancelEventIDs = Set<String>()
    private var waitingForCommit = false
    private var pendingTranscripts = Set<String>()

    private var playbackItem: String?
    private var discardedItem: String?
    private var playbackStart: AVAudioFramePosition = 0
    private var playbackFrames: AVAudioFramePosition = 0
    private var receivedPlaybackEnd = false
    private var playbackContentIndex = 0
    private var realtimeItems: [String: (order: Int, startedAt: Date)] = [:]
    private var transcriptBytes = 0
    private static let maximumTranscriptBytes = 512 * 1024
    private static let maximumRealtimeItems = 1_024
    private static let transcriptLimitMessage = String(localized: "本次通话已达到转写上限。已保留此前的内容，请开始新的通话。")

    init(
        pcmInput: AsyncStream<Data>? = nil,
        makeSocket: @escaping SocketFactory = { session, request in
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 4 * 1024 * 1024
            return socket
        }
    ) {
        self.pcmInput = pcmInput
        self.makeSocket = makeSocket
        Self.instances.add(self)
    }

    var audioReady: Bool { audioPipeline?.isRunning == true }
    var routeSwitchCount: Int { audioPipeline?.routeSwitchCount ?? 0 }

    var audibleReplyLatencyMs: Int? {
        guard let start = learnerTurnEndedAt,
              let rendered = audioPipeline?.firstOutputTime,
              rendered >= start else {
            return nil
        }
        return Int((rendered - start) / 1_000_000)
    }

    var speakerGapCount: Int? { audioPipeline?.gapCount }
    var longestSpeakerGapMilliseconds: Int? { audioPipeline?.longestGapFrames.map { $0 / 24 } }

    var interruptedTutorLines: Set<UUID> {
        Set(lines.filter { $0.role == .assistant && $0.interrupted }.map(\.id))
    }

    var renderedItemFrames: AVAudioFramePosition {
        let played = audioPipeline?.playedFrames() ?? 0
        return max(0, min(playbackFrames, played - playbackStart))
    }

    var finishedPlayingItem: Bool {
        receivedPlaybackEnd && playbackFrames > 0 && renderedItemFrames == playbackFrames
    }

    var remainingItemFrames: AVAudioFramePosition {
        playbackFrames - renderedItemFrames
    }

    static func backend(for provider: ProviderConfig) -> RealtimeVoiceBackend? {
        RealtimeVoiceHostPolicy.backend(protocolType: provider.protocolType, baseURL: provider.baseURL)
    }

    static func isOpenAI(_ provider: ProviderConfig) -> Bool {
        backend(for: provider) == .openAI
    }

    static func isGemini(_ provider: ProviderConfig) -> Bool {
        backend(for: provider) == .gemini
    }

    static func supports(_ provider: ProviderConfig) -> Bool {
        provider.hasConfiguredChatAPI && !provider.apiKey.isEmpty && backend(for: provider) != nil
    }

    static func microphoneApproval(provider: ProviderConfig, model: String, coaching: Bool) -> AutomaticAIRecipientPlan.Entry {
        let mode = coaching ? "practice" : "chat"
        return .init(purpose: .realtimeMicrophone, friendKey: nil, targetID: "\(mode):\(model)",
                     recipient: AppCompliance.recipient(provider: provider.name, model: model, baseURL: provider.baseURL),
                     connection: AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider), requiresConsent: true)
    }

    func start(
        provider: ProviderConfig,
        model: String,
        approval: AutomaticAIRecipientPlan.Entry,
        practiceInstructions: String? = nil,
        practiceLanguage: String? = nil,
        practiceHistory: [RealtimeHistoryTurn] = [],
        tapToTalk: Bool = false,
        chatContext: ConversationVoiceContext? = nil,
        tools: [LLMToolDefinition] = [],
        practiceCall: PracticeCall? = nil,
        ledgerConversationID: UUID? = nil,
        isCurrent: () -> Bool = { true }
    ) async {
        guard !running, lines.isEmpty, !AppLockController.shared.effectiveIsLocked() else { return }
        running = true
        self.practiceCall = practiceCall
        self.activeProviderRef = provider
        let convID = ledgerConversationID ?? practiceCall?.chat.id ?? UUID()
        usageRecorder.configure(
            provider: provider,
            modelID: model,
            conversationID: convID,
            isCoaching: practiceInstructions != nil
        )
        directGeminiAdapter = GeminiLiveVoiceAdapter()
        connectedAt = nil
        endedAt = nil
        inputAudioLevel = 0
        outputAudioLevel = 0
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
        needsGreeting = coaching && practiceHistory.isEmpty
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
        transcriptBytes = 0
        interruptedPlaybackCount = 0
        outputAudioFrames = 0
        sentImageFrameCount = 0
        lastSharedImageThumbnail = nil
        activeToolCallLabel = nil
        executedToolCallCount = 0
        activeToolTasks.values.forEach { $0.cancel() }
        activeToolTasks.removeAll()
        activeToolLabels.removeAll()
        receivedPlaybackEnd = false
        playbackItem = nil
        discardedItem = nil
        playbackStart = 0
        playbackFrames = 0

        let id = UUID()
        generation = id

        do {
            try AppCompliance.requireConsent()
            if pcmInput == nil, !(await AVAudioApplication.requestRecordPermission()) {
                throw ModelTaskError.invalid(String(localized: "请允许麦克风访问"))
            }
            guard generation == id, running else { return }
            let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let backend = Self.backend(for: provider), Self.supports(provider), !trimmedModel.isEmpty else {
                throw ModelTaskError.invalid(String(localized: "请选择支持实时音频的官方账号和模型"))
            }
            guard isCurrent() else { throw AppCompliance.RequestChanged() }
            try AppCompliance.requireConsent()

            let isCoaching = coaching
            let connectionCheck = provider.transmissionCheck()
            validateSocketConnection = { [weak provider] in
                guard let provider,
                      approval == Self.microphoneApproval(provider: provider, model: trimmedModel, coaching: isCoaching) else {
                    throw AppCompliance.RequestChanged()
                }
                try connectionCheck()
            }
            let originalAddress = provider.baseURL
            let originalProtocol = provider.protocolType
            let originalAccount = provider.credentialID
            validateProvider = { [weak provider] in
                guard let provider,
                      provider.modelContext != nil, !provider.isDeleted, provider.isEnabled,
                      provider.baseURL == originalAddress, provider.protocolType == originalProtocol,
                      provider.credentialID == originalAccount else {
                    throw AppCompliance.RequestChanged()
                }
                try AppCompliance.requireConsent()
                guard AppCompliance.hasAcceptedAutomaticRecipients([approval.scope]) else { throw AppCompliance.ConsentRequired() }
                guard !AppLockController.shared.effectiveIsLocked() else { throw AppCompliance.ConsentRequired() }
            }

            let builtInSpeaker = pcmInput == nil && AVAudioSession.sharedInstance().currentRoute.outputs.contains {
                $0.portType == .builtInSpeaker
            }
            let seededHistory: [RealtimeHistoryTurn]
            if let chatContext {
                seededHistory = chatContext.history.map { RealtimeHistoryTurn(role: $0.role, text: $0.text) }
            } else {
                seededHistory = practiceHistory
            }

            let config = RealtimeSessionConfiguration(
                model: trimmedModel,
                instructions: chatContext?.instructions ?? practiceInstructions,
                history: seededHistory,
                usesTapTurns: tapToTalk,
                isCoaching: coaching,
                isInChat: inChat,
                practiceLanguage: practiceLanguage,
                builtInSpeakerActive: builtInSpeaker,
                needsInitialGreeting: needsGreeting,
                tools: tools
            )
            activeBackend = backend
            initialHistory = config.history
            activeConfig = config

            let adapter = RealtimeVoiceAdapterFactory.makeAdapter(for: backend)
            activeAdapter = adapter

            try await openSocketAndStartReceiver(
                adapter: adapter,
                provider: provider,
                config: config,
                generationID: id
            )
        } catch {
            if generation == id {
                fail(error.localizedDescription)
            }
        }
    }

    private func openSocketAndStartReceiver(
        adapter: any RealtimeVoiceProtocolAdapter,
        provider: ProviderConfig,
        config: RealtimeSessionConfiguration,
        generationID id: UUID
    ) async throws {
        try validateProvider?()
        try validateSocketConnection?()
        let request = try adapter.makeWebSocketRequest(
            apiKey: provider.apiKey,
            customHeaders: provider.resolvedCustomHeaders,
            config: config
        )
        let urlSession = URLSession(configuration: .ephemeral, delegate: SameOriginRedirectDelegate.shared, delegateQueue: nil)
        self.session = urlSession
        let ws = makeSocket(urlSession, request)
        self.socket = ws
        ws.resume()

        for frame in adapter.connectFrames(for: config) {
            guard running, generation == id else { return }
            try validateProvider?()
            try AppCompliance.requireConsent()
            try await Self.send(frame, to: ws)
        }
        guard generation == id else { return }
        if !readyForSpeech {
            status = String(localized: "正在连接语音模型…")
        }

        receiver?.cancel()
        receiver = Task { [weak self] in
            guard let self else { return }
            do {
                while !Task.isCancelled {
                    let frame = try await ws.receive()
                    guard self.generation == id, self.socket === ws else { return }
                    let data: Data
                    switch frame {
                    case .data(let d): data = d
                    case .string(let s): data = Data(s.utf8)
                    @unknown default: continue
                    }
                    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    try await self.processIncomingFrame(json, socket: ws, generationID: id)
                }
            } catch {
                if self.generation == id && self.socket === ws && !Task.isCancelled {
                    self.fail(error.localizedDescription)
                }
            }
        }
    }

    private func processIncomingFrame(
        _ json: [String: Any],
        socket: any LiveVoiceSocket,
        generationID id: UUID
    ) async throws {
        guard var adapter = activeAdapter else { return }
        if activeBackend == .gemini, let content = json["serverContent"] as? [String: Any] {
            let startsActivity = content["modelTurn"] != nil
                || content["inputTranscription"] != nil
                || content["outputTranscription"] != nil
            usageRecorder.rotateClosedGeminiTurnIfNeeded(startsNewTurnActivity: startsActivity)
        }

        let events = adapter.decodeServerFrame(json, rates: usageRecorder.activeAudioRates)
        activeAdapter = adapter

        for event in events {
            guard generation == id, running else { return }
            try await handleDecodedEvent(event, rawFrame: json, socket: socket, generationID: id)
        }
    }

    private func handleDecodedEvent(
        _ event: RealtimeServerEvent,
        rawFrame: [String: Any],
        socket: any LiveVoiceSocket,
        generationID id: UUID
    ) async throws {
        switch event {
        case .serverError(let code, let eventID, let message):
            if code == "response_cancel_not_active",
               let eventID,
               cancelEventIDs.remove(eventID) != nil {
                return
            }
            throw ModelTaskError.invalid(message)

        case .setupCompleted:
            if let adapter = activeAdapter {
                for postFrame in adapter.postSetupFrames(for: activeConfig) {
                    guard running, generation == id else { return }
                    try validateProvider?()
                    try AppCompliance.requireConsent()
                    try await Self.send(postFrame, to: socket)
                }
            }
            if audioPipeline == nil {
                status = String(localized: "正在检查麦克风…")
                try await startAudioPipeline(socket: socket, generationID: id)
                if pcmInput != nil {
                    try await audioBecameReady(socket)
                }
            }

        case .turnModeUpdated(let tapMode):
            if changingTurnMode && !isFinishing {
                changingTurnMode = false
                usesTapTurns = tapMode
                activeConfig.usesTapTurns = tapMode
                manualTurn = .idle
                status = tapMode ? String(localized: "轮流发言已就绪") : String(localized: "正在通话 · 可以直接插话")
            }

        case .itemRegistered(let itemID):
            try rememberItem(itemID)

        case .responseCreated(let responseID):
            activeResponse = responseID
            if activeBackend == .openAI {
                if let practiceCall {
                    try practiceCall.meter(responseID, kind: .practiceVoice)
                } else {
                    usageRecorder.meterOpenAI(responseID, kind: .practiceVoice)
                }
            }
            if usesTapTurns, manualTurn == .preparing || manualTurn == .recording {
                try await cancelResponse(responseID, on: socket)
                return
            }
            if usesTapTurns && manualTurn == .waiting {
                manualTurn = .idle
                status = String(localized: "点「我来说」开始下一句。")
            }

        case .audioDelta(let itemID, let responseID, let contentIndex, let pcmData):
            let isCancelledOutput = responseID.map(cancelledResponses.contains) == true
            guard !isFinishing, !isCancelledOutput, itemID != discardedItem else { return }
            if playbackItem != itemID {
                audioPipeline?.beginPlaybackItem()
                receivedPlaybackEnd = false
                let played = audioPipeline?.playedFrames() ?? 0
                playbackStart = max(played, playbackStart + playbackFrames)
                playbackFrames = 0
                playbackItem = itemID
                playbackContentIndex = contentIndex
            }
            outputAudioLevel = PCM16Resampler.normalizedAudioLevel(pcmData)
            let frames = audioPipeline?.enqueuePCM24kMonoInt16(pcmData) ?? 0
            playbackFrames += AVAudioFramePosition(frames)
            outputAudioFrames += frames

        case .audioDone(let itemID):
            if itemID == playbackItem {
                receivedPlaybackEnd = true
                outputAudioLevel = 0
                audioPipeline?.finishEnqueuingPlayback()
            }

        case .speechStarted(let itemID):
            let detectedAt = DispatchTime.now().uptimeNanoseconds
            if inChat {
                if let itemID { try rememberItem(itemID) }
                if let activeResponse { cancelledResponses.insert(activeResponse) }
            }
            if coaching || inChat, let itemID {
                try rememberItem(itemID)
                automaticUtterance = itemID
                pendingTranscripts.insert(itemID)
            }
            if let truncate = interruptPlayback() {
                lastBargeInLocalStopMs = Double(DispatchTime.now().uptimeNanoseconds - detectedAt) / 1_000_000
                try await Self.send(truncate, to: socket)
                try checkpoint?(lines)
            }
            try savePracticeCheckpoint()

        case .speechStopped:
            learnerTurnEndedAt = DispatchTime.now().uptimeNanoseconds

        case .inputAudioCommitted(let itemID):
            if let itemID { try rememberItem(itemID) }
            if automaticUtterance == itemID { automaticUtterance = nil }
            waitingForCommit = false
            if coaching || inChat, let itemID { pendingTranscripts.insert(itemID) }
            if activeBackend == .openAI, let itemID {
                if let practiceCall {
                    try practiceCall.meter(itemID, kind: .practiceTranscription)
                } else {
                    usageRecorder.meterOpenAI(itemID, kind: .practiceTranscription)
                }
            }
            try savePracticeCheckpoint()

        case .transcriptFailed(let itemID):
            if let itemID { pendingTranscripts.remove(itemID) }
            incompleteTranscript = true
            try savePracticeCheckpoint()

        case .transcriptionFinished(let itemID, let status, let rawUsageJSON, let meter):
            pendingTranscripts.remove(itemID)
            let usageDict = rawUsageJSON.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            if activeBackend == .openAI {
                if let practiceCall {
                    try practiceCall.meter(itemID, kind: .practiceTranscription, usage: usageDict, status: status)
                } else {
                    usageRecorder.meterOpenAI(itemID, kind: .practiceTranscription, usage: usageDict, preparsedMeter: meter, status: status)
                }
            }

        case .transcriptDelta(let itemID, let role, let text, let isFinal):
            let responseID = rawFrame["response_id"] as? String
            let isCancelledOutput = responseID.map(cancelledResponses.contains) == true
            if role == .assistant {
                guard !isFinishing, !isCancelledOutput, itemID != discardedItem else { return }
                // OpenAI sends cumulative final text on `.done`, whereas Gemini sends incremental deltas then `.transcriptFinalized`.
                try transcribe(item: itemID, role: .assistant, text: text, replaceIfExisting: isFinal && activeBackend == .openAI, final: isFinal)
                if isFinal {
                    try savePracticeCheckpoint()
                    try checkpoint?(lines)
                }
            } else {
                if activeBackend == .openAI && !isFinal && !inChat {
                    return
                }
                try transcribe(item: itemID, role: .user, text: text, replaceIfExisting: isFinal && activeBackend == .openAI, final: isFinal)
                if isFinal {
                    try savePracticeCheckpoint()
                    try checkpoint?(lines)
                }
            }

        case .transcriptFinalized(let itemID, _):
            if let order = realtimeItems[itemID]?.order,
               let idx = lines.lastIndex(where: { $0.itemOrder == order }) {
                lines[idx].isFinal = true
                pendingTranscripts.remove(itemID)
                waitingForCommit = false
                try savePracticeCheckpoint()
                try checkpoint?(lines)
            }

        case .interrupted(let itemID):
            outputAudioLevel = 0
            if let itemID, let order = realtimeItems[itemID]?.order,
               let idx = lines.lastIndex(where: { $0.itemOrder == order }) {
                lines[idx].interrupted = true
            }
            _ = interruptPlayback()
            try savePracticeCheckpoint()
            try checkpoint?(lines)

        case .toolCall(let callID, let name, let argumentsJSON):
            guard !isFinishing else { return }
            scheduleInCallToolExecution(
                callID: callID,
                name: name,
                argumentsJSON: argumentsJSON,
                socket: socket,
                generationID: id
            )

        case .toolCallCancelled(let callIDs):
            for callID in callIDs {
                activeToolTasks.removeValue(forKey: callID)?.cancel()
                activeToolLabels.removeValue(forKey: callID)
            }
            activeToolCallLabel = activeToolLabels.values.first

        case .responseFinished(let responseID, let status, let rawUsageJSON, let meter, let errorMessage):
            if activeBackend == .openAI, let responseID {
                let usageDict = rawUsageJSON.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
                if let practiceCall {
                    try practiceCall.meter(responseID, kind: .practiceVoice, usage: usageDict, status: status)
                } else {
                    usageRecorder.meterOpenAI(responseID, kind: .practiceVoice, usage: usageDict, preparsedMeter: meter, status: status)
                }
            }
            if let errorMessage {
                throw ModelTaskError.invalid(errorMessage)
            }
            if responseID == activeResponse {
                activeResponse = nil
            }
            outputAudioLevel = 0

        case .geminiUsageUpdated(let meter):
            usageRecorder.recordGeminiMeter(meter)

        case .geminiTurnCompleted(let status):
            activeResponse = nil
            waitingForCommit = false
            outputAudioLevel = 0
            usageRecorder.finishGeminiTurn(status: status)
        }
    }

    private func startAudioPipeline(socket: any LiveVoiceSocket, generationID id: UUID) async throws {
        guard let adapter = activeAdapter else { return }
        let pipeline = VoiceAudioPipeline(pcmInput: pcmInput, captureMuted: captureMuted)
        audioPipeline = pipeline

        try await pipeline.start(
            inputSampleRate: adapter.inputSampleRate,
            coaching: coaching,
            onFirstAudioCaptured: { [weak self] in
                guard let self, self.generation == id, let currentSocket = self.socket else { return }
                try await self.audioBecameReady(currentSocket)
            },
            onRouteChanged: { [weak self] route in
                guard let self, self.generation == id else { return }
                self.activeConfig.builtInSpeakerActive = route.builtInSpeakerActive
                if self.coaching && !self.usesTapTurns && self.pcmInput == nil {
                    self.speakerRequiresTapTurns = route.builtInSpeakerActive && !route.echoCancelled
                    if self.speakerRequiresTapTurns && self.readyForSpeech {
                        Task { await self.switchToTapTurns() }
                    }
                }
            },
            onFatalError: { [weak self] message in
                guard let self, self.generation == id else { return }
                self.fail(message)
            }
        )

        guard generation == id, running else { throw CancellationError() }

        sender?.cancel()
        sender = Task { [weak self] in
            guard let self else { return }
            do {
                var automaticPacket = Data()
                var microphoneGate = PracticeMicrophoneGate()
                for await rawBytes in pipeline.frames {
                    try Task.checkCancellation()
                    guard self.generation == id else { return }

                    let effectiveBytes: Data
                    if self.muted {
                        microphoneGate.reset()
                        self.inputAudioLevel = 0
                        effectiveBytes = Data(repeating: 0, count: rawBytes.count)
                    } else {
                        self.inputAudioLevel = PCM16Resampler.normalizedAudioLevel(rawBytes)
                        effectiveBytes = rawBytes
                    }
                    self.observeMicrophone?(effectiveBytes)
                    try AppCompliance.requireConsent()
                    try self.validateProvider?()

                    if self.coaching && !self.readyForSpeech { continue }

                    let targetRate = self.activeAdapter?.inputSampleRate ?? 24_000
                    let maxTurnBytes = targetRate * 2 * 60

                    if self.usesTapTurns {
                        guard self.manualTurn == .recording,
                              !self.isFinishing,
                              !self.muted,
                              self.turnAudio.count < maxTurnBytes else {
                            continue
                        }
                        let converted = (pipeline.emittedCaptureSampleRate == 24_000 && targetRate == 16_000)
                            ? PCM16Resampler.downsample24kTo16k(effectiveBytes)
                            : effectiveBytes
                        guard !converted.isEmpty else { continue }
                        self.turnAudio.append(converted.prefix(maxTurnBytes - self.turnAudio.count))
                        if self.turnAudio.count == maxTurnBytes {
                            self.status = String(localized: "已录满一分钟，点「说完了」发送。")
                        }
                        continue
                    }

                    if self.isFinishing || self.changingTurnMode {
                        automaticPacket.removeAll(keepingCapacity: true)
                        continue
                    }

                    var dataToSend: Data
                    if pipeline.duplex != nil {
                        automaticPacket.append(effectiveBytes)
                        if automaticPacket.count < 1_920 { continue }
                        var chunk24k = automaticPacket
                        automaticPacket.removeAll(keepingCapacity: true)
                        if self.coaching || self.inChat {
                            if self.muted { continue }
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

                    if self.muted {
                        dataToSend = Data(repeating: 0, count: dataToSend.count)
                    }
                    guard !dataToSend.isEmpty,
                          let currentSocket = self.socket,
                          let currentAdapter = self.activeAdapter else {
                        continue
                    }
                    try await Self.send(currentAdapter.audioAppendFrame(pcmBytes: dataToSend), to: currentSocket)
                }
            } catch {
                if self.generation == id && !Task.isCancelled {
                    self.fail(error.localizedDescription)
                }
            }
        }
    }

    private func audioBecameReady(_ socket: any LiveVoiceSocket) async throws {
        guard !readyForSpeech, !isFinishing else { return }
        readyForSpeech = true
        if connectedAt == nil { connectedAt = Date() }
        if let practiceCall {
            practiceCall.connected()
            try savePracticeCheckpoint()
            let id = generation
            checkpointTimer?.cancel()
            checkpointTimer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(15))
                    guard !Task.isCancelled, let self, self.generation == id else { return }
                    do { try self.savePracticeCheckpoint() }
                    catch { self.fail(error.localizedDescription); return }
                }
            }
        }
        if speakerRequiresTapTurns {
            await switchToTapTurns()
            guard running, usesTapTurns, !isFinishing else { return }
        }
        status = usesTapTurns ? String(localized: "轮流发言已就绪") : String(localized: "正在通话 · 可以直接插话")
        if needsGreeting, let adapter = activeAdapter {
            needsGreeting = false
            activeConfig.needsInitialGreeting = false
            if usesTapTurns { manualTurn = .waiting }
            for frame in adapter.greetingFrames(for: RealtimeSessionConfiguration(
                model: activeConfig.model,
                instructions: activeConfig.instructions,
                history: activeConfig.history,
                usesTapTurns: usesTapTurns,
                isCoaching: coaching,
                isInChat: inChat,
                practiceLanguage: activeConfig.practiceLanguage,
                builtInSpeakerActive: activeConfig.builtInSpeakerActive,
                needsInitialGreeting: true,
                tools: activeConfig.tools
            )) {
                try validateProvider?()
                try AppCompliance.requireConsent()
                try await Self.send(frame, to: socket)
            }
        }
    }

    /// Switches to manual tap-to-talk while retaining the current conversation.
    func switchToTapTurns() async {
        guard (coaching || inChat), readyForSpeech, !usesTapTurns, !changingTurnMode, !isFinishing, let socket, let adapter = activeAdapter else {
            return
        }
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

            if adapter.supportsInPlaceTurnModeSwitch {
                if var openAIAdapter = adapter as? OpenAIRealtimeVoiceAdapter {
                    openAIAdapter.markExpectingTurnModeUpdate(true)
                    activeAdapter = openAIAdapter
                }
                for frame in adapter.switchToTapTurnsFrames() {
                    try await Self.send(frame, to: socket)
                }
                for _ in 0..<50 where changingTurnMode {
                    guard generation == id, !isFinishing else { return }
                    try await Task.sleep(for: .milliseconds(100))
                }
                if generation == id && changingTurnMode {
                    fail(String(localized: "语音服务未确认发言方式。"))
                }
            } else {
                try await rotateSocketForTurnMode(tapToTalk: true, generationID: id)
            }
        } catch {
            if generation == id { fail(error.localizedDescription) }
        }
    }

    /// Switches back to automatic server VAD when echo cancellation allows hands-free speaking.
    func switchToAutomaticTurns() async {
        guard (coaching || inChat), readyForSpeech, usesTapTurns, !speakerRequiresTapTurns, !changingTurnMode, !isFinishing, manualTurn == .idle, let socket else {
            return
        }
        let id = generation
        changingTurnMode = true
        do {
            try AppCompliance.requireConsent()
            try validateProvider?()
            if activeBackend == .openAI {
                var vad: [String: Any] = ["type": "server_vad", "create_response": true, "interrupt_response": true]
                if coaching { vad["silence_duration_ms"] = 800 }
                let onSpeaker = audioPipeline?.builtInSpeakerActive ?? false
                if onSpeaker { vad["threshold"] = 0.625 }
                var audioInput: [String: Any] = ["turn_detection": vad]
                if onSpeaker { audioInput["noise_reduction"] = ["type": "far_field"] }
                try await Self.send([
                    "type": "session.update",
                    "session": ["type": "realtime", "audio": ["input": audioInput]]
                ], to: socket)
                changingTurnMode = false
                usesTapTurns = false
                activeConfig.usesTapTurns = false
                manualTurn = .idle
                status = String(localized: "正在通话 · 可以直接插话")
            } else {
                try await rotateSocketForTurnMode(tapToTalk: false, generationID: id)
            }
        } catch {
            if generation == id { fail(error.localizedDescription) }
        }
    }

    private func rotateSocketForTurnMode(tapToTalk: Bool, generationID id: UUID) async throws {
        guard let provider = activeProviderRef else { throw LLMError.unavailableModel }
        _ = interruptPlayback()
        receiver?.cancel()
        receiver = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil

        let currentTurns = lines
            .filter { $0.isFinal && !$0.text.isEmpty && !$0.interrupted }
            .map { RealtimeHistoryTurn(role: $0.role, text: $0.text) }
        var updatedConfig = activeConfig
        updatedConfig.history = initialHistory + currentTurns
        updatedConfig.usesTapTurns = tapToTalk
        updatedConfig.needsInitialGreeting = false
        activeConfig = updatedConfig

        let newAdapter = RealtimeVoiceAdapterFactory.makeAdapter(for: activeBackend)
        activeAdapter = newAdapter
        try await openSocketAndStartReceiver(adapter: newAdapter, provider: provider, config: updatedConfig, generationID: id)
        changingTurnMode = false
        usesTapTurns = tapToTalk
        manualTurn = .idle
        status = tapToTalk ? String(localized: "轮流发言已就绪") : String(localized: "正在通话 · 可以直接插话")
    }

    private func flushAutomaticTurn(_ socket: any LiveVoiceSocket) async throws {
        guard let adapter = activeAdapter else { return }
        for frame in adapter.flushAutomaticTurnFrames() {
            try await Self.send(frame, to: socket)
        }
    }

    func beginManualTurn() async {
        guard usesTapTurns, readyForSpeech, !isFinishing, manualTurn == .idle, let socket else { return }
        let id = generation
        manualTurn = .preparing
        let truncate = interruptPlayback()
        do {
            try validateProvider?()
            try AppCompliance.requireConsent()
            if let response = activeResponse {
                try await cancelResponse(response, on: socket)
            }
            if let truncate {
                try await Self.send(truncate, to: socket)
            }
            if let adapter = activeAdapter {
                for frame in adapter.manualTurnBeginFrames() {
                    try await Self.send(frame, to: socket)
                }
            }
            guard generation == id, !isFinishing else { return }
            turnAudio.removeAll(keepingCapacity: true)
            manualTurn = .recording
            try savePracticeCheckpoint()
            status = String(localized: "正在听你说")
        } catch {
            if generation == id { fail(error.localizedDescription) }
        }
    }

    private func cancelResponse(_ response: String, on socket: any LiveVoiceSocket) async throws {
        guard cancelledResponses.insert(response).inserted else { return }
        let eventID = UUID().uuidString
        guard let frame = activeAdapter?.cancelResponseFrame(responseID: response, eventID: eventID) else { return }
        cancelEventIDs.insert(eventID)
        try await Self.send(frame, to: socket)
    }

    func submitManualTurn() async {
        guard manualTurn == .recording, let socket, let adapter = activeAdapter else { return }
        let audio = turnAudio
        turnAudio = Data()
        let minBytes = (adapter.inputSampleRate * 2) / 10 // 100 ms minimum utterance
        guard audio.count >= minBytes else {
            manualTurn = .idle
            do { try savePracticeCheckpoint() }
            catch { fail(error.localizedDescription); return }
            status = String(localized: "这句太短，请再说一次。")
            return
        }
        let id = generation
        manualTurn = .waiting
        learnerTurnEndedAt = DispatchTime.now().uptimeNanoseconds
        status = inChat ? String(localized: "正在等待回应…") : String(localized: "正在等待陪练回应…")
        do {
            waitingForCommit = true
            let frames = adapter.manualTurnSubmitFrames(pcmBytes: audio, triggerResponse: !isFinishing)
            for frame in frames {
                guard generation == id else { return }
                // Check `!isFinishing` immediately before sending the trailing response trigger if finish raced in flight.
                if isFinishing && (frame["type"] as? String == "response.create") {
                    continue
                }
                try AppCompliance.requireConsent()
                try validateProvider?()
                try await Self.send(frame, to: socket)
            }
        } catch {
            if generation == id { fail(error.localizedDescription) }
        }
    }

    func finishPractice() async {
        await finishWithTranscript()
    }

    func finishWithTranscript() async {
        guard running, !isFinishing else { return }
        isFinishing = true
        let id = generation
        if inChat || coaching || practiceCall != nil {
            _ = interruptPlayback(resumePlayer: false)
        }
        audioPipeline?.stopAndDiscardPlayback(resumePlayer: false)
        if manualTurn == .recording {
            turnAudio.removeAll()
            manualTurn = .idle
        }
        status = String(localized: "正在保存最后一句…")
        if !usesTapTurns, readyForSpeech, let socket {
            try? await flushAutomaticTurn(socket)
        }
        if practiceCall != nil || coaching, let activeResponse, let socket {
            try? await cancelResponse(activeResponse, on: socket)
        }
        for tick in 0..<40 {
            guard generation == id, !Task.isCancelled else { return }
            if !waitingForCommit
                && pendingTranscripts.isEmpty
                && (activeResponse == nil || (practiceCall == nil && !coaching))
                && (usesTapTurns || tick >= 8) {
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard generation == id else { return }
        incompleteTranscript = incompleteTranscript || waitingForCommit || !pendingTranscripts.isEmpty
        finishedPracticeNormally = true
        stop()
    }

    private func rememberItem(_ id: String) throws {
        if realtimeItems[id] == nil {
            guard id.utf8.count <= 512, realtimeItems.count < Self.maximumRealtimeItems else {
                incompleteTranscript = true
                throw ModelTaskError.invalid(Self.transcriptLimitMessage)
            }
            realtimeItems[id] = (realtimeItems.count, Date())
        }
    }

    private func transcribe(item: String, role: MessageRole, text: String, replaceIfExisting: Bool, final: Bool) throws {
        guard !text.isEmpty else { return }
        try rememberItem(item)
        guard let turn = realtimeItems[item] else { return }
        let order = turn.order
        let existing = lines.lastIndex(where: { $0.itemOrder == order })
        let oldBytes = replaceIfExisting ? (existing.map { lines[$0].text.utf8.count } ?? 0) : 0
        let newBytes = transcriptBytes - oldBytes + text.utf8.count
        guard newBytes <= Self.maximumTranscriptBytes else {
            incompleteTranscript = true
            throw ModelTaskError.invalid(Self.transcriptLimitMessage)
        }
        transcriptBytes = newBytes
        if let index = existing {
            if replaceIfExisting {
                lines[index].text = text
            } else {
                lines[index].text += text
            }
            lines[index].isFinal = lines[index].isFinal || final
        } else {
            let index = lines.firstIndex { ($0.itemOrder ?? -1) > order } ?? lines.endIndex
            lines.insert(Line(role: role, text: text, itemOrder: order, startedAt: turn.startedAt, isFinal: final), at: index)
        }
    }

    private func interruptPlayback(resumePlayer: Bool = true) -> [String: Any]? {
        guard let item = playbackItem else {
            audioPipeline?.stopAndDiscardPlayback(resumePlayer: resumePlayer)
            return nil
        }
        let heard = renderedItemFrames
        let pending = playbackFrames - heard
        let cutShort = pending > 0 || !receivedPlaybackEnd
        if inChat || coaching || practiceCall != nil,
           cutShort,
           let index = lines.lastIndex(where: { $0.itemOrder == realtimeItems[item]?.order }) {
            lines[index].interrupted = true
        }
        if cutShort { discardedItem = item }
        audioPipeline?.stopAndDiscardPlayback(resumePlayer: resumePlayer)
        playbackItem = nil
        playbackFrames = 0
        receivedPlaybackEnd = false
        playbackStart = 0
        outputAudioLevel = 0
        guard cutShort else { return nil }
        interruptedPlaybackCount += 1
        return activeAdapter?.truncateItemFrame(
            itemID: item,
            contentIndex: playbackContentIndex,
            playedMilliseconds: Int(heard * 1000 / 24_000)
        )
    }

    private func fail(_ message: String) {
        stop()
        lastFailure = message
        status = message
    }

    /// Encodes a captured camera photo or book page into a compact metadata-stripped JPEG and streams it into the live call.
    func sendImage(_ image: UIImage, caption: String? = nil, triggerResponse: Bool = true) async {
        guard running, !isFinishing else { return }
        guard let jpegData = Self.encodeLiveJPEG(image) else {
            status = String(localized: "画面编码失败，请重试。")
            return
        }
        do {
            try await sendImageFrame(jpegData: jpegData, caption: caption, triggerResponse: triggerResponse)
        } catch {
            status = error.localizedDescription
        }
    }

    /// Sends a pre-encoded JPEG frame into the active realtime voice session (OpenAI `input_image` or Gemini `realtimeInput.video`).
    func sendImageFrame(jpegData: Data, caption: String? = nil, triggerResponse: Bool = true) async throws {
        guard running, !isFinishing, let socket, let adapter = activeAdapter else { return }
        guard !jpegData.isEmpty, jpegData.count <= Self.maximumImageFrameBytes else {
            throw ModelTaskError.invalid(String(localized: "画面体积过大，请缩小后重试。"))
        }
        let id = generation
        try AppCompliance.requireConsent()
        try validateProvider?()
        let frames = adapter.imageInputFrames(jpegData: jpegData, caption: caption, triggerResponse: triggerResponse)
        guard !frames.isEmpty else { return }
        for frame in frames {
            guard generation == id, running, !isFinishing else { return }
            try AppCompliance.requireConsent()
            try validateProvider?()
            try await Self.send(frame, to: socket)
        }
        guard generation == id else { return }
        sentImageFrameCount += 1
        lastSharedImageThumbnail = jpegData
        status = String(localized: "已发送画面（第 \(sentImageFrameCount) 张）")
    }

    private func scheduleInCallToolExecution(
        callID: String,
        name: String,
        argumentsJSON: String,
        socket: any LiveVoiceSocket,
        generationID id: UUID
    ) {
        activeToolTasks.removeValue(forKey: callID)?.cancel()
        let fallbackLabel = Self.defaultToolDisplayLabel(for: name)
        activeToolLabels[callID] = fallbackLabel
        activeToolCallLabel = fallbackLabel

        activeToolTasks[callID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.activeToolTasks.removeValue(forKey: callID)
                self.activeToolLabels.removeValue(forKey: callID)
                self.activeToolCallLabel = self.activeToolLabels.values.first
            }

            let outputJSON: String
            if self.executedToolCallCount >= Self.maximumToolCallsPerSession {
                outputJSON = #"{"error":"Tool call limit reached for this voice session."}"#
            } else if let handler = self.toolHandler {
                let result = await handler(callID, name, argumentsJSON)
                if !result.label.isEmpty {
                    self.activeToolLabels[callID] = result.label
                    self.activeToolCallLabel = result.label
                }
                outputJSON = result.outputJSON
            } else {
                outputJSON = #"{"error":"Tool execution is not enabled for this voice session."}"#
            }

            guard !Task.isCancelled,
                  self.generation == id,
                  self.running,
                  !self.isFinishing,
                  self.socket === socket,
                  let adapter = self.activeAdapter else {
                return
            }

            do {
                try AppCompliance.requireConsent()
                try self.validateProvider?()
                let replyFrames = adapter.toolResultFrames(callID: callID, name: name, outputJSON: outputJSON)
                for frame in replyFrames {
                    guard !Task.isCancelled, self.generation == id, self.running, !self.isFinishing else { return }
                    try await Self.send(frame, to: socket)
                }
                self.executedToolCallCount += 1
            } catch {
                if self.generation == id && !Task.isCancelled {
                    self.fail(error.localizedDescription)
                }
            }
        }
    }

    private static func defaultToolDisplayLabel(for toolName: String) -> String {
        switch toolName {
        case "search_documents":
            return String(localized: "检索绑定书籍")
        case "propose_memory":
            return String(localized: "记录个人备忘")
        default:
            return toolName
        }
    }

    static func encodeLiveJPEG(_ image: UIImage, maxDimension: CGFloat = 1024, quality: CGFloat = 0.74) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let longest = max(size.width, size.height)
        let scale = longest > maxDimension ? (maxDimension / longest) : 1.0
        let targetSize = CGSize(
            width: max(16, (size.width * scale).rounded()),
            height: max(16, (size.height * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.jpegData(compressionQuality: quality)
    }

    func stop() {
        if inChat || coaching || practiceCall != nil {
            _ = interruptPlayback(resumePlayer: false)
        }
        checkpointTimer?.cancel()
        checkpointTimer = nil
        activeToolTasks.values.forEach { $0.cancel() }
        activeToolTasks.removeAll()
        activeToolLabels.removeAll()
        activeToolCallLabel = nil
        if (coaching || inChat) && (waitingForCommit || !pendingTranscripts.isEmpty || !turnAudio.isEmpty) {
            incompleteTranscript = true
        }
        generation = UUID()
        validateProvider = nil
        validateSocketConnection = nil
        sender?.cancel()
        receiver?.cancel()
        sender = nil
        receiver = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        audioPipeline?.stop()
        audioPipeline = nil
        turnAudio = Data()
        inputAudioLevel = 0
        outputAudioLevel = 0
        readyForSpeech = false
        isFinishing = false
        changingTurnMode = false
        manualTurn = .idle
        if connectedAt != nil && endedAt == nil {
            endedAt = Date()
        }
        running = false
        status = String(localized: "通话已结束")
        if practiceCall == nil {
            usageRecorder.finalizeActiveRecords()
        }
        do { try savePracticeIfNeeded() }
        catch { lastFailure = error.localizedDescription }
    }

    private static func send(_ json: [String: Any], to socket: any LiveVoiceSocket) async throws {
        let data = try JSONSerialization.data(withJSONObject: json)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    // MARK: - Direct Metering & ServerContent Hooks (Test & Standalone Compatibility)

    func configureStandaloneMetering(provider: ProviderConfig, modelID: String, conversationID: UUID) {
        activeProviderRef = provider
        activeBackend = Self.backend(for: provider) ?? .openAI
        directGeminiAdapter = GeminiLiveVoiceAdapter()
        usageRecorder.configure(provider: provider, modelID: modelID, conversationID: conversationID)
    }

    func meterStandaloneRealtime(
        _ key: String,
        kind: RequestKind,
        usage: [String: Any]? = nil,
        status: RequestStatus = .running
    ) {
        usageRecorder.meterOpenAI(key, kind: kind, usage: usage, status: status)
    }

    func recordGeminiUsage(_ usageMeta: [String: Any]) {
        guard practiceCall == nil else { return }
        usageRecorder.recordGeminiUsage(usageMeta)
    }

    func receive(_ content: [String: Any]) {
        do { try receiveGeminiContent(content) }
        catch { fail(error.localizedDescription) }
    }

    private func receiveGeminiContent(_ content: [String: Any]) throws {
        let startsActivity = content["modelTurn"] != nil
            || content["inputTranscription"] != nil
            || content["outputTranscription"] != nil
        usageRecorder.rotateClosedGeminiTurnIfNeeded(startsNewTurnActivity: startsActivity)

        let events = directGeminiAdapter.decodeServerFrame(["serverContent": content], rates: usageRecorder.activeAudioRates)
        for event in events {
            switch event {
            case .itemRegistered(let itemID):
                try rememberItem(itemID)
            case .transcriptDelta(let itemID, let role, let text, let isFinal):
                try transcribe(item: itemID, role: role, text: text, replaceIfExisting: false, final: isFinal)
            case .transcriptFinalized(let itemID, _):
                if let order = realtimeItems[itemID]?.order,
                   let idx = lines.lastIndex(where: { $0.itemOrder == order }) {
                    lines[idx].isFinal = true
                }
            case .audioDelta(_, _, _, let pcmData):
                outputAudioFrames += audioPipeline?.enqueuePCM24kMonoInt16(pcmData) ?? 0
            case .interrupted(let itemID):
                if let itemID, let order = realtimeItems[itemID]?.order,
                   let idx = lines.lastIndex(where: { $0.itemOrder == order }) {
                    lines[idx].interrupted = true
                }
                audioPipeline?.stopAndDiscardPlayback(resumePlayer: true)
            case .geminiTurnCompleted(let status):
                usageRecorder.finishGeminiTurn(status: status)
            default:
                break
            }
        }
    }

    private func savePracticeCheckpoint() throws {
        try practiceCall?.checkpoint(
            lines,
            incomplete: incompleteTranscript,
            tapToTalk: speakerRequiresTapTurns ? nil : usesTapTurns,
            interrupted: interruptedTutorLines,
            pending: waitingForCommit || !pendingTranscripts.isEmpty || manualTurn == .recording
        )
    }

    func savePracticeIfNeeded() throws {
        try practiceCall?.close(self, completed: finishedPracticeNormally)
        practiceCall = nil
    }
}
