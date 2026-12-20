@preconcurrency import AVFAudio
import Foundation
import FugueCore
import FugueLLM
import SwiftData
import UIKit

/// Composition root assembling the orthogonal observable slices (`state`, `meters`, `transcript`)
/// and non-observable domain collaborators for a single realtime voice connection.
@MainActor
final class LiveVoiceRuntime {
    let state = LiveVoiceCallState()
    let meters = LiveVoiceAudioMeters()
    let transcript = LiveVoiceTranscriptStore()

    let transport: LiveVoiceTransport
    let playback = LiveVoicePlaybackTracker()
    let turns = LiveVoiceTurnController()
    let multimodal = LiveVoiceMultimodalDispatcher()
    let usageRecorder = RealtimeUsageRecorder()

    var checkpoint: (([LiveVoiceLine]) throws -> Void)?
    var observeMicrophone: ((Data) -> Void)?

    var toolHandler: (@MainActor (_ callID: String, _ name: String, _ argumentsJSON: String) async -> (label: String, outputJSON: String))? {
        get { multimodal.toolHandler }
        set { multimodal.toolHandler = newValue }
    }
    var isToolResultAuthorized: (@MainActor (_ name: String) -> Bool)? {
        get { multimodal.isToolResultAuthorized }
        set { multimodal.isToolResultAuthorized = newValue }
    }

    private let pcmInput: AsyncStream<Data>?
    private let requestMicrophone: @Sendable () async -> Bool
    private var audioPipeline: VoiceAudioPipeline?
    private var activeAdapter: (any RealtimeVoiceProtocolAdapter)?
    private var activeBackend: RealtimeVoiceBackend = .openAI
    private var modeSetupDeadline: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var reconnectAttempts = 0
    private var initialHistory: [RealtimeHistoryTurn] = []
    private var activeConfig = RealtimeSessionConfiguration(model: "")

    private var inChat = false
    private var coaching = false
    private var needsGreeting = false
    private weak var activeProviderRef: ProviderConfig?
    private var practiceCall: PracticeCall?
    private var checkpointTimer: Task<Void, Never>?
    private var credentialsObserver: NotificationObserverToken?
    private var providerAuthorizationObserver: NotificationObserverToken?

    private var activeResponse: String?
    private var cancelledResponses = Set<String>()
    private var cancelEventIDs = Set<String>()

    init(
        pcmInput: AsyncStream<Data>? = nil,
        registry: LiveVoiceRegistry = .shared,
        requestMicrophone: @escaping @Sendable () async -> Bool = { await AVAudioApplication.requestRecordPermission() },
        makeSocket: @escaping LiveVoiceTransport.SocketFactory = { session, request in
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 4 * 1024 * 1024
            return socket
        }
    ) {
        self.pcmInput = pcmInput
        self.requestMicrophone = requestMicrophone
        self.transport = LiveVoiceTransport(makeSocket: makeSocket)
        registry.register(self)
        credentialsObserver = NotificationObserverToken(name: .iosBoxCredentialsChanged, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopIfProviderAuthorizationChanged()
            }
        }
        providerAuthorizationObserver = NotificationObserverToken(name: .iosBoxProviderAuthorizationChanged, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopIfProviderAuthorizationChanged()
            }
        }
    }

    isolated deinit {
        if state.isRunning { stop() }
    }

    private func stopIfProviderAuthorizationChanged() {
        guard state.isRunning, let validate = transport.validateProvider else { return }
        do { try validate() } catch {
            stop()
            state.lastFailure = error.localizedDescription
        }
    }

    var audioReady: Bool { audioPipeline?.isRunning == true }
    var routeSwitchCount: Int { audioPipeline?.routeSwitchCount ?? 0 }

    var audibleReplyLatencyMs: Int? {
        guard let start = turns.learnerTurnEndedAt,
              let rendered = audioPipeline?.firstOutputTime,
              rendered >= start else {
            return nil
        }
        return Int((rendered - start) / 1_000_000)
    }

    var speakerGapCount: Int? { audioPipeline?.gapCount }
    var longestSpeakerGapMilliseconds: Int? { audioPipeline?.longestGapFrames.map { $0 / 24 } }

    var outputAudioFrames: Int { playback.outputAudioFrames }
    var renderedItemFrames: AVAudioFramePosition { playback.renderedItemFrames(pipeline: audioPipeline) }
    var finishedPlayingItem: Bool { playback.finishedPlayingItem(pipeline: audioPipeline) }
    var remainingItemFrames: AVAudioFramePosition { playback.remainingItemFrames(pipeline: audioPipeline) }

    func setMuted(_ muted: Bool) {
        state.muted = muted
        turns.setMuted(muted)
        if muted {
            meters.inputAudioLevel = 0
        }
    }

    func toggleMuted() {
        setMuted(!state.muted)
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
        preferences: LiveVoicePreferences = .init(),
        practiceCall: PracticeCall? = nil,
        ledgerConversationID: UUID? = nil,
        isCurrent: () -> Bool = { true }
    ) async {
        guard !state.isRunning, transcript.lines.isEmpty, !AppLockController.shared.effectiveIsLocked() else { return }
        let connectionCheck = provider.transmissionCheck()

        let id = UUID()
        self.practiceCall = practiceCall
        self.activeProviderRef = provider
        let convID = ledgerConversationID ?? practiceCall?.chat.id ?? UUID()
        usageRecorder.configure(
            provider: provider,
            modelID: model,
            conversationID: convID,
            isCoaching: practiceInstructions != nil
        )

        reconnectAttempts = 0
        state.resetForStart(generation: id, tapToTalk: tapToTalk)
        meters.reset()
        transcript.reset()
        playback.reset()
        turns.resetForStart()
        multimodal.reset(state: state)

        coaching = practiceInstructions != nil
        inChat = chatContext != nil
        needsGreeting = coaching && practiceHistory.isEmpty
        activeResponse = nil
        cancelledResponses.removeAll()
        cancelEventIDs.removeAll()

        do {
            try AppCompliance.requireConsent()
            if pcmInput == nil, !(await requestMicrophone()) {
                throw ModelTaskError.invalid(String(localized: "请允许麦克风访问"))
            }
            guard state.phase.generation == id, state.isRunning else { return }
            try connectionCheck()
            let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let backend = LiveVoicePolicy.backend(for: provider),
                  LiveVoicePolicy.supports(provider),
                  !trimmedModel.isEmpty else {
                throw ModelTaskError.invalid(String(localized: "请选择支持实时音频的官方账号和模型"))
            }
            guard isCurrent() else { throw AppCompliance.RequestChanged() }
            try AppCompliance.requireConsent()

            let isCoaching = coaching
            transport.validateSocketConnection = { [weak provider] in
                guard let provider,
                      approval == LiveVoicePolicy.microphoneApproval(provider: provider, model: trimmedModel, coaching: isCoaching) else {
                    throw AppCompliance.RequestChanged()
                }
                try connectionCheck()
            }
            let originalAddress = provider.baseURL
            let originalProtocol = provider.protocolType
            let originalAccount = provider.credentialID
            transport.validateProvider = { [weak provider] in
                guard let provider,
                      provider.modelContext != nil, !provider.isDeleted, provider.isEnabled,
                      provider.baseURL == originalAddress, provider.protocolType == originalProtocol,
                      provider.credentialID == originalAccount,
                      approval == LiveVoicePolicy.microphoneApproval(provider: provider, model: trimmedModel, coaching: isCoaching) else {
                    throw AppCompliance.RequestChanged()
                }
                try connectionCheck()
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

            var config = RealtimeSessionConfiguration(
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
            preferences.apply(to: &config, backend: backend)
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
            recoveryTask?.cancel()
            recoveryTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, self.state.phase == .connecting(generation: id) else { return }
                self.fail(URLError(.timedOut).localizedDescription)
            }
        } catch {
            if state.phase.generation == id {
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
        try await transport.openAndReceive(
            adapter: adapter,
            provider: provider,
            config: config,
            generationID: id,
            state: state,
            onFrame: { [weak self] json, socket in
                guard let self else { return }
                try await self.processIncomingFrame(json, socket: socket, generationID: id)
            },
            onFailure: { [weak self] error, failedGen in
                guard let self, self.state.phase.generation == failedGen else { return }
                self.transportFailed(error)
            }
        )
    }

    private func processIncomingFrame(
        _ json: [String: Any],
        socket: any LiveVoiceSocket,
        generationID id: UUID
    ) async throws {
        guard var adapter = activeAdapter else { return }
        let events = adapter.decodeServerFrame(json, rates: usageRecorder.activeAudioRates)
        activeAdapter = adapter

        for event in events {
            guard state.phase.generation == id, state.isRunning else { return }
            try await handleDecodedEvent(event, socket: socket, generationID: id, requireRunning: true)
        }
    }

    private func handleDecodedEvent(
        _ event: RealtimeServerEvent,
        socket: (any LiveVoiceSocket)?,
        generationID id: UUID?,
        requireRunning: Bool
    ) async throws {
        if try handleSharedEvent(event, requireRunning: requireRunning) {
            // Post-processing for events that may also issue outbound socket frames.
            switch event {
            case .responseCreated(let responseID):
                guard requireRunning, let socket else { return }
                if state.usesTapTurns, state.manualTurn == .preparing || state.manualTurn == .recording {
                    try await cancelResponse(responseID, on: socket)
                }
            default:
                break
            }
            return
        }

        switch event {
        case .setupCompleted:
            guard requireRunning, let socket, let id else { return }
            if let adapter = activeAdapter {
                try await transport.sendValidatedFrames(adapter.postSetupFrames(for: activeConfig), to: socket) {
                    state.isRunning && state.phase.generation == id && transport.isCurrentSocket(socket)
                }
            }
            guard state.phase.generation == id, transport.isCurrentSocket(socket), !state.isFinishing else { return }
            if audioPipeline != nil, state.changingTurnMode, activeAdapter?.supportsInPlaceTurnModeSwitch == false {
                modeSetupDeadline?.cancel()
                modeSetupDeadline = nil
                state.usesTapTurns = activeConfig.usesTapTurns
                state.manualTurn = .idle
                state.changingTurnMode = false
                state.status = state.usesTapTurns ? String(localized: "轮流发言已就绪") : String(localized: "正在通话 · 可以直接插话")
            }
            if audioPipeline == nil {
                state.status = String(localized: "正在检查麦克风…")
                try await startAudioPipeline(socket: socket, generationID: id)
                if pcmInput != nil {
                    try await audioBecameReady(socket)
                }
            }

        case .speechStarted(let itemID):
            let detectedAt = DispatchTime.now().uptimeNanoseconds
            if inChat {
                if let itemID { try transcript.rememberItem(itemID) }
                if let activeResponse { cancelledResponses.insert(activeResponse) }
            }
            if coaching || inChat, let itemID {
                try transcript.rememberItem(itemID)
                turns.automaticUtterance = itemID
                transcript.markPending(itemID)
            }
            let truncate = interruptPlayback()
            state.lastBargeInLocalStopMs = Double(DispatchTime.now().uptimeNanoseconds - detectedAt) / 1_000_000
            if let truncate, let socket {
                try await transport.send(truncate, to: socket)
                try checkpoint?(transcript.lines)
            }
            try savePracticeCheckpoint()

        case .toolCall(let callID, let name, let argumentsJSON):
            guard !state.isFinishing, let socket, let id else { return }
            multimodal.scheduleToolCall(
                callID: callID,
                name: name,
                argumentsJSON: argumentsJSON,
                socket: socket,
                generationID: id,
                state: state,
                transport: transport,
                adapterProvider: { [weak self] in self?.activeAdapter },
                onFail: { [weak self] message in self?.fail(message) }
            )

        default:
            break
        }
    }

    private var tracksTranscriptInterruption: Bool {
        inChat || coaching || practiceCall != nil
    }

    @discardableResult
    private func interruptPlayback(
        markTranscriptInterrupted: Bool? = nil,
        resumePlayer: Bool = true
    ) -> [String: Any]? {
        playback.interrupt(
            pipeline: audioPipeline,
            adapter: activeAdapter,
            transcript: transcript,
            meters: meters,
            state: state,
            markTranscriptInterrupted: markTranscriptInterrupted ?? tracksTranscriptInterruption,
            resumePlayer: resumePlayer
        )
    }

    /// Single shared synchronous event handler serving both live WebSocket frames and `ingestGeminiServerContent(_:)`.
    private func handleSharedEvent(_ event: RealtimeServerEvent, requireRunning: Bool) throws -> Bool {
        switch event {
        case .serverError(let code, let eventID, let message):
            if code == "response_cancel_not_active",
               let eventID,
               cancelEventIDs.remove(eventID) != nil {
                return true
            }
            throw ModelTaskError.invalid(message)

        case .turnModeUpdated(let tapMode):
            if state.changingTurnMode && !state.isFinishing {
                state.changingTurnMode = false
                state.usesTapTurns = tapMode
                activeConfig.usesTapTurns = tapMode
                state.manualTurn = .idle
                state.status = tapMode ? String(localized: "轮流发言已就绪") : String(localized: "正在通话 · 可以直接插话")
            }

        case .itemRegistered(let itemID):
            try transcript.rememberItem(itemID)

        case .usageMeterStarted(let key, let kind):
            if let practiceCall {
                try practiceCall.meter(key, kind: kind)
            } else {
                usageRecorder.meterOpenAI(key, kind: kind)
            }

        case .usageMeterFinished(let key, let kind, let status, let rawUsageJSON, let meter):
            if kind == .practiceTranscription {
                transcript.clearPending(key)
            }
            let usageDict = rawUsageJSON.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            if let practiceCall {
                try practiceCall.meter(key, kind: kind, usage: usageDict, status: status)
            } else {
                usageRecorder.meterOpenAI(key, kind: kind, usage: usageDict, preparsedMeter: meter, status: status)
            }

        case .responseCreated(let responseID):
            activeResponse = responseID
            if requireRunning, state.usesTapTurns, state.manualTurn == .waiting {
                turns.receivedReply(state: state)
            }

        case .audioDelta(let itemID, let responseID, let contentIndex, let pcmData):
            let isCancelledOutput = responseID.map(cancelledResponses.contains) == true
            guard !state.isFinishing, !isCancelledOutput else { return true }
            if requireRunning {
                playback.enqueueAudio(
                    itemID: itemID,
                    contentIndex: contentIndex,
                    pcmData: pcmData,
                    pipeline: audioPipeline,
                    meters: meters
                )
            } else {
                playback.enqueueDirectPCM(pcmData, pipeline: audioPipeline)
            }

        case .audioDone(let itemID):
            playback.finishItem(itemID, pipeline: audioPipeline, meters: meters)

        case .speechStopped:
            turns.learnerTurnEndedAt = DispatchTime.now().uptimeNanoseconds

        case .inputAudioCommitted(let itemID):
            if let itemID { try transcript.rememberItem(itemID) }
            if turns.automaticUtterance == itemID { turns.automaticUtterance = nil }
            turns.waitingForCommit = false
            if coaching || inChat, let itemID { transcript.markPending(itemID) }
            try savePracticeCheckpoint()

        case .transcriptFailed(let itemID):
            if let itemID { transcript.clearPending(itemID) }
            transcript.markIncomplete()
            try savePracticeCheckpoint()

        case .transcriptDelta(let itemID, let responseID, let role, let text, let isFinal, let replacesExisting):
            let isCancelledOutput = responseID.map(cancelledResponses.contains) == true
            if role == .assistant {
                guard !state.isFinishing, !isCancelledOutput, !playback.isDiscarded(itemID) else { return true }
                try transcript.transcribe(item: itemID, role: .assistant, text: text, replaceIfExisting: replacesExisting, final: isFinal)
                if isFinal {
                    transcript.clearPending(itemID)
                    try savePracticeCheckpoint()
                    try checkpoint?(transcript.lines)
                }
            } else {
                if (activeAdapter?.suppressesInterimUserTranscriptsInCoaching == true) && !isFinal && !inChat && requireRunning {
                    return true
                }
                try transcript.transcribe(item: itemID, role: .user, text: text, replaceIfExisting: replacesExisting, final: isFinal)
                if isFinal {
                    transcript.clearPending(itemID)
                    try savePracticeCheckpoint()
                    try checkpoint?(transcript.lines)
                }
            }

        case .transcriptFinalized(let itemID, let role):
            if role == .user, turns.automaticUtterance == itemID {
                turns.automaticUtterance = nil
            }
            if transcript.finalize(item: itemID) {
                turns.waitingForCommit = false
                try savePracticeCheckpoint()
                try checkpoint?(transcript.lines)
            }

        case .interrupted(let itemID):
            meters.outputAudioLevel = 0
            transcript.markInterrupted(item: itemID)
            _ = interruptPlayback(markTranscriptInterrupted: !requireRunning || tracksTranscriptInterruption)
            try savePracticeCheckpoint()
            try checkpoint?(transcript.lines)

        case .toolCallCancelled(let callIDs):
            multimodal.cancelToolCalls(callIDs, state: state)

        case .responseFinished(let responseID, let errorMessage):
            if let errorMessage {
                throw ModelTaskError.invalid(errorMessage)
            }
            if responseID == activeResponse {
                activeResponse = nil
            }
            meters.outputAudioLevel = 0

        case .geminiTurnActivityStarted:
            usageRecorder.rotateClosedGeminiTurnIfNeeded(startsNewTurnActivity: true)

        case .geminiUsageUpdated(let meter):
            usageRecorder.recordGeminiMeter(meter)

        case .geminiTurnCompleted(let status):
            activeResponse = nil
            turns.waitingForCommit = false
            meters.outputAudioLevel = 0
            if !state.isFinishing { turns.receivedReply(state: state) }
            usageRecorder.finishGeminiTurn(status: status)

        case .setupCompleted, .speechStarted, .toolCall:
            return false
        }
        return true
    }

    private func startAudioPipeline(socket: any LiveVoiceSocket, generationID id: UUID) async throws {
        guard let adapter = activeAdapter else { return }
        let pipeline = VoiceAudioPipeline(pcmInput: pcmInput, captureMuted: turns.captureMuted)
        audioPipeline = pipeline
        pipeline.onSystemInterruption = { [weak self] in
            guard let self, self.state.phase.generation == id else { return }
            self.pauseForInterruption()
        }
        pipeline.onSystemInterruptionEnded = { [weak self] shouldResume in
            guard let self, shouldResume, case .paused = self.state.phase,
                  UIApplication.shared.applicationState == .active else { return }
            self.resumePausedCall(delay: .milliseconds(300))
        }
        // The old graph is about to drop queued audio and restart its frame clock.
        // Measure the heard prefix before teardown and detach the old playback item.
        pipeline.onPlaybackGraphWillRebuild = { [weak self] in
            guard let self, self.state.phase.generation == id else { return }
            let truncate = self.interruptPlayback(resumePlayer: false)
            if let truncate, let ws = self.transport.socket {
                Task { @MainActor [weak self] in
                    guard let self, self.transport.isCurrentSocket(ws), self.state.phase.generation == id else { return }
                    do {
                        try self.transport.validateOutbound()
                        try await self.transport.send(truncate, to: ws)
                    } catch {
                        if self.transport.isCurrentSocket(ws) { self.fail(error.localizedDescription) }
                    }
                }
            }
        }

        try await pipeline.start(
            inputSampleRate: adapter.inputSampleRate,
            coaching: coaching,
            onFirstAudioCaptured: { [weak self] in
                guard let self, self.state.phase.generation == id, let currentSocket = self.transport.socket else { return }
                try await self.audioBecameReady(currentSocket)
            },
            onRouteChanged: { [weak self] route in
                guard let self, self.state.phase.generation == id else { return }
                self.activeConfig.builtInSpeakerActive = route.builtInSpeakerActive
                if self.coaching && self.pcmInput == nil,
                   self.state.updateSpeakerRestriction(route.builtInSpeakerActive && !route.echoCancelled) {
                    Task { @MainActor in
                        guard self.state.phase.generation == id, self.state.speakerRequiresTapTurns else { return }
                        await self.switchToTapTurns()
                    }
                }
            },
            onFatalError: { [weak self] message in
                guard let self, self.state.phase.generation == id else { return }
                self.fail(message)
            }
        )

        guard state.phase.generation == id, state.isRunning else { throw CancellationError() }

        turns.startCapturePump(
            pipeline: pipeline,
            generationID: id,
            isCoaching: coaching,
            isInChat: inChat,
            state: state,
            meters: meters,
            transport: transport,
            adapterProvider: { [weak self] in self?.activeAdapter },
            observeMicrophoneProvider: { [weak self] in self?.observeMicrophone },
            onFail: { [weak self] error in self?.transportFailed(error) }
        )
    }

    private func audioBecameReady(_ socket: any LiveVoiceSocket) async throws {
        guard case .connecting(let id) = state.phase, !state.isFinishing else { return }
        recoveryTask?.cancel()
        recoveryTask = nil
        reconnectAttempts = 0
        state.phase = .active(generation: id)
        state.resumeClock()
        if state.connectedAt == nil { state.connectedAt = Date() }
        if let practiceCall {
            practiceCall.connected()
            try savePracticeCheckpoint()
            checkpointTimer?.cancel()
            checkpointTimer = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(15))
                    guard !Task.isCancelled, let self, self.state.phase.generation == id else { return }
                    do { try self.savePracticeCheckpoint() }
                    catch { self.fail(error.localizedDescription); return }
                }
            }
        }
        if state.speakerRequiresTapTurns {
            await switchToTapTurns()
            guard state.isRunning, state.usesTapTurns, !state.isFinishing else { return }
        }
        state.status = state.usesTapTurns ? String(localized: "轮流发言已就绪") : String(localized: "正在通话 · 可以直接插话")
        if needsGreeting, let adapter = activeAdapter {
            needsGreeting = false
            activeConfig.needsInitialGreeting = false
            if state.usesTapTurns { turns.expectReply(state: state) }
            try await transport.sendValidatedFrames(
                adapter.greetingFrames(for: RealtimeSessionConfiguration(
                    model: activeConfig.model,
                    instructions: activeConfig.instructions,
                    history: activeConfig.history,
                    usesTapTurns: state.usesTapTurns,
                    isCoaching: coaching,
                    isInChat: inChat,
                    practiceLanguage: activeConfig.practiceLanguage,
                    builtInSpeakerActive: activeConfig.builtInSpeakerActive,
                    needsInitialGreeting: true,
                    tools: activeConfig.tools
                )),
                to: socket,
                shouldContinue: { state.phase.generation == id && state.isRunning }
            )
        }
    }

    /// Switches to manual tap-to-talk while retaining the current conversation.
    func switchToTapTurns() async {
        await turns.switchToTapTurns(
            config: activeConfig,
            state: state,
            isSessionManagedTurns: coaching || inChat,
            transport: transport,
            adapterProvider: { [weak self] in self?.activeAdapter },
            updateAdapter: { [weak self] updated in self?.activeAdapter = updated },
            rotateSocket: { [weak self] tapMode, genID in
                try await self?.rotateSocketForTurnMode(tapToTalk: tapMode, generationID: genID)
            },
            onFail: { [weak self] error in self?.transportFailed(error) }
        )
    }

    /// Switches back to automatic server VAD when echo cancellation allows hands-free speaking.
    func switchToAutomaticTurns() async {
        await turns.switchToAutomaticTurns(
            state: state,
            isSessionManagedTurns: coaching || inChat,
            config: activeConfig,
            transport: transport,
            adapter: activeAdapter,
            rotateSocket: { [weak self] tapMode, genID in
                try await self?.rotateSocketForTurnMode(tapToTalk: tapMode, generationID: genID)
            },
            onFail: { [weak self] error in self?.transportFailed(error) }
        )
        if !state.usesTapTurns {
            activeConfig.usesTapTurns = false
        }
    }

    private func rotateSocketForTurnMode(tapToTalk: Bool, generationID id: UUID) async throws {
        guard let provider = activeProviderRef else { throw LLMError.unavailableModel }
        _ = interruptPlayback()
        transport.close()

        let updatedConfig = continuationConfig(tapToTalk: tapToTalk)
        activeConfig = updatedConfig

        let newAdapter = RealtimeVoiceAdapterFactory.makeAdapter(for: activeBackend)
        activeAdapter = newAdapter
        try await openSocketAndStartReceiver(adapter: newAdapter, provider: provider, config: updatedConfig, generationID: id)
        awaitModeConfirmation(id)
    }

    private func continuationConfig(tapToTalk: Bool) -> RealtimeSessionConfiguration {
        let currentTurns = transcript.lines
            .filter { $0.isFinal && !$0.text.isEmpty && !$0.interrupted }
            .map { RealtimeHistoryTurn(role: $0.role, text: $0.text) }
        var updatedConfig = activeConfig
        var remaining = 24_000
        var recent: [RealtimeHistoryTurn] = []
        for turn in (initialHistory + currentTurns).reversed() {
            guard remaining > 0 else { break }
            let text = String(turn.text.suffix(remaining))
            recent.append(RealtimeHistoryTurn(role: turn.role, text: text))
            remaining -= text.count
        }
        updatedConfig.history = recent.reversed()
        updatedConfig.usesTapTurns = tapToTalk
        updatedConfig.needsInitialGreeting = false
        return updatedConfig
    }

    private func awaitModeConfirmation(_ id: UUID) {
        // The setup-complete event releases capture after postSetupFrames have sent history.
        guard state.changingTurnMode, let socket = transport.socket else { return }
        modeSetupDeadline?.cancel()
        modeSetupDeadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.transport.isCurrentSocket(socket), self.state.phase.generation == id,
                  self.state.changingTurnMode, !self.state.isFinishing else { return }
            self.fail(String(localized: "语音服务未确认发言方式。"))
        }
    }

    private func transportFailed(_ error: Error) {
        let network = error as NSError
        guard network.domain == NSURLErrorDomain,
              [NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet,
               NSURLErrorCannotConnectToHost].contains(network.code),
              state.connectedAt != nil, !state.isFinishing, reconnectAttempts < 2 else {
            fail(error.localizedDescription)
            return
        }
        reconnectAttempts += 1
        pauseForInterruption()
        resumePausedCall(delay: .seconds(reconnectAttempts))
    }

    // Rotate the generation before closing the old socket. Its late callbacks must
    // never end the replacement call, or submit a previous utterance twice.
    func pauseForInterruption() {
        guard state.isRunning, !state.isFinishing else { return }
        if case .paused = state.phase { return }
        state.pauseClock()
        practiceCall?.pause()
        state.phase = .paused(generation: UUID())
        state.sendingText = false
        recoveryTask?.cancel()
        modeSetupDeadline?.cancel()
        checkpointTimer?.cancel()
        turns.cancel()
        if turns.waitingForCommit || turns.hasBufferedAudio { transcript.markIncomplete() }
        transcript.abandonPending()
        turns.waitingForCommit = false
        turns.automaticUtterance = nil
        turns.discardRecordedAudio(state: state)
        state.manualTurn = .idle
        state.changingTurnMode = false
        activeResponse = nil
        needsGreeting = false
        interruptPlayback(resumePlayer: false)
        audioPipeline?.stop()
        audioPipeline = nil
        transport.close()
        multimodal.reset(state: state)
        meters.reset()
        if practiceCall == nil { usageRecorder.finalizeActiveRecords() }
        state.status = String(localized: "通话被系统音频中断。")
        do {
            try checkpoint?(transcript.lines)
            try savePracticeCheckpoint()
        } catch { fail(error.localizedDescription) }
    }

    func resumePausedCall(delay: Duration = .zero) {
        guard case .paused(let id) = state.phase else { return }
        state.phase = .connecting(generation: id)
        state.status = String(localized: "正在重新连接…", table: "VoiceMemory")
        recoveryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.state.phase == .connecting(generation: id) else { return }
            guard let provider = self.activeProviderRef else { self.stop(); return }
            guard UIApplication.shared.applicationState == .active || self.pcmInput != nil else {
                self.state.phase = .paused(generation: id)
                return
            }
            do {
                try self.transport.validateOutbound()
                let config = self.continuationConfig(tapToTalk: self.state.usesTapTurns)
                self.activeConfig = config
                let adapter = RealtimeVoiceAdapterFactory.makeAdapter(for: self.activeBackend)
                self.activeAdapter = adapter
                try await self.openSocketAndStartReceiver(adapter: adapter, provider: provider, config: config, generationID: id)
                try await Task.sleep(for: .seconds(10))
                if self.state.phase == .connecting(generation: id) { self.transportFailed(URLError(.timedOut)) }
            } catch {
                if !Task.isCancelled, self.state.phase.generation == id { self.transportFailed(error) }
            }
        }
    }

    func beginManualTurn() async {
        await turns.beginManualTurn(
            state: state,
            transport: transport,
            adapter: activeAdapter,
            interruptPlayback: { [weak self] in
                self?.interruptPlayback()
            },
            cancelActiveResponse: { [weak self] in
                guard let self, let response = self.activeResponse, let socket = self.transport.socket else { return }
                try await self.cancelResponse(response, on: socket)
            },
            saveCheckpoint: { [weak self] in
                try self?.savePracticeCheckpoint()
            },
            onFail: { [weak self] error in self?.transportFailed(error) }
        )
    }

    private func cancelResponse(_ response: String, on socket: any LiveVoiceSocket) async throws {
        guard cancelledResponses.insert(response).inserted else { return }
        let eventID = UUID().uuidString
        guard let frame = activeAdapter?.cancelResponseFrame(responseID: response, eventID: eventID) else { return }
        cancelEventIDs.insert(eventID)
        try await transport.send(frame, to: socket)
    }

    func submitManualTurn() async {
        await turns.submitManualTurn(
            state: state,
            isInChat: inChat,
            transport: transport,
            adapter: activeAdapter,
            saveCheckpoint: { [weak self] in
                try self?.savePracticeCheckpoint()
            },
            onFail: { [weak self] error in self?.transportFailed(error) }
        )
    }

    func finishPractice() async {
        await finishWithTranscript()
    }

    func finishWithTranscript() async {
        guard let id = state.phase.generation, state.isRunning, !state.isFinishing else { return }
        let wasReadyForSpeech = state.phase.isReadyForSpeech
        state.phase = .finishing(generation: id)
        if tracksTranscriptInterruption {
            _ = interruptPlayback(markTranscriptInterrupted: true, resumePlayer: false)
        }
        audioPipeline?.stopAndDiscardPlayback(resumePlayer: false)
        turns.discardRecordedAudio(state: state)
        state.status = String(localized: "正在保存最后一句…")
        if !state.usesTapTurns, wasReadyForSpeech, let socket = transport.socket {
            try? await turns.flushAutomaticTurn(config: activeConfig, adapter: activeAdapter, socket: socket, transport: transport)
        }
        if practiceCall != nil || coaching, let activeResponse, let socket = transport.socket {
            try? await cancelResponse(activeResponse, on: socket)
        }
        for tick in 0..<40 {
            if Task.isCancelled { break }
            guard state.phase.generation == id else { return }
            if !turns.waitingForCommit
                && !transcript.hasPendingTranscripts
                && (activeResponse == nil || (practiceCall == nil && !coaching))
                && (state.usesTapTurns || tick >= 8) {
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard state.phase.generation == id else { return }
        if turns.waitingForCommit || transcript.hasPendingTranscripts {
            transcript.markIncomplete()
        }
        state.finishedPracticeNormally = !Task.isCancelled
        stop()
    }

    @discardableResult
    func sendText(_ raw: String) async -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard turns.automaticUtterance == nil else {
            state.status = String(localized: "请等当前发言结束后再发送文字。", table: "VoiceMemory")
            return false
        }
        guard !text.isEmpty, text.count <= 4000,
              state.isReadyForSpeech, !state.changingTurnMode, !state.sendingText,
              state.manualTurn == .idle,
              let adapter = activeAdapter, let socket = transport.socket,
              let id = state.phase.generation else { return false }
        state.sendingText = true
        defer { if state.phase.generation == id { state.sendingText = false } }
        func current() -> Bool {
            state.phase.generation == id && state.isReadyForSpeech && transport.isCurrentSocket(socket)
        }
        do {
            try transport.validateOutbound()
            let truncate = interruptPlayback()
            if let activeResponse { try await cancelResponse(activeResponse, on: socket) }
            if let truncate, current() { try await transport.send(truncate, to: socket) }
            let key = UUID().uuidString
            guard current() else { return false }
            try transcript.rememberItem(key)
            if state.usesTapTurns { turns.expectReply(state: state) }
            turns.learnerTurnEndedAt = DispatchTime.now().uptimeNanoseconds
            try await transport.sendValidatedFrames(adapter.textInputFrames(text), to: socket, shouldContinue: current)
            guard current() else { return false }
            try transcript.transcribe(item: key, role: .user, text: text, replaceIfExisting: false, final: true)
            try checkpoint?(transcript.lines)
            try savePracticeCheckpoint()
            return true
        } catch {
            if current() { transportFailed(error) }
            return false
        }
    }

    /// Encodes a captured camera photo or book page into a compact metadata-stripped JPEG and streams it into the live call.
    func sendImage(_ image: UIImage, caption: String? = nil, triggerResponse: Bool = true) async {
        await multimodal.sendImage(
            image,
            caption: caption,
            triggerResponse: triggerResponse,
            state: state,
            transport: transport,
            adapter: activeAdapter
        )
    }

    /// Sends a pre-encoded JPEG frame into the active realtime voice session.
    func sendImageFrame(jpegData: Data, caption: String? = nil, triggerResponse: Bool = true) async throws {
        try await multimodal.sendImageFrame(
            jpegData: jpegData,
            caption: caption,
            triggerResponse: triggerResponse,
            state: state,
            transport: transport,
            adapter: activeAdapter
        )
    }

    private func fail(_ message: String) {
        stop()
        state.lastFailure = message
        state.status = message
    }

    func stop() {
        recoveryTask?.cancel()
        recoveryTask = nil
        if tracksTranscriptInterruption {
            _ = interruptPlayback(markTranscriptInterrupted: true, resumePlayer: false)
        }
        checkpointTimer?.cancel()
        checkpointTimer = nil
        modeSetupDeadline?.cancel()
        modeSetupDeadline = nil
        multimodal.reset(state: state)
        if (coaching || inChat) && (turns.waitingForCommit || transcript.hasPendingTranscripts || turns.hasBufferedAudio) {
            transcript.markIncomplete()
        }
        state.markEnded()
        turns.cancel()
        turns.discardRecordedAudio(state: state)
        transport.reset()
        audioPipeline?.stop()
        audioPipeline = nil
        meters.reset()
        state.status = String(localized: "通话已结束")
        if practiceCall == nil {
            usageRecorder.finalizeActiveRecords()
        }
        if inChat, !transcript.lines.isEmpty {
            try? checkpoint?(transcript.lines)
        }
        do { try savePracticeIfNeeded() }
        catch { state.lastFailure = error.localizedDescription }
    }

    // MARK: - Direct Metering & ServerContent Hooks (Single Unified Pipeline)

    func configureStandaloneMetering(provider: ProviderConfig, modelID: String, conversationID: UUID) {
        activeProviderRef = provider
        activeBackend = LiveVoicePolicy.backend(for: provider) ?? .openAI
        activeAdapter = RealtimeVoiceAdapterFactory.makeAdapter(for: activeBackend)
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

    /// Feeds raw Gemini `serverContent` payloads directly into the unified protocol event pipeline.
    func ingestGeminiServerContent(_ content: [String: Any]) {
        if activeAdapter == nil {
            activeAdapter = GeminiLiveVoiceAdapter()
        }
        guard var adapter = activeAdapter else { return }
        let events = adapter.decodeServerFrame(["serverContent": content], rates: usageRecorder.activeAudioRates)
        activeAdapter = adapter
        do {
            for event in events {
                _ = try handleSharedEvent(event, requireRunning: false)
            }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func savePracticeCheckpoint() throws {
        try practiceCall?.checkpoint(
            transcript.lines,
            incomplete: transcript.incompleteTranscript,
            tapToTalk: state.speakerRequiresTapTurns ? nil : state.usesTapTurns,
            interrupted: transcript.interruptedTutorLines,
            pending: turns.waitingForCommit || transcript.hasPendingTranscripts || state.manualTurn == .recording
        )
    }

    func savePracticeIfNeeded() throws {
        try practiceCall?.close(self, completed: state.finishedPracticeNormally)
        practiceCall = nil
    }
}
