import Foundation
import FugueCore
import FugueLLM
import Observation
import SwiftData
import UIKit

enum CoachStudioTarget: Identifiable, Equatable {
    case dailyEnglishLesson(initialMode: CoachPracticeMode)
    case freePractice(sessionID: UUID, initialMode: CoachPracticeMode)

    var id: String {
        switch self {
        case .dailyEnglishLesson(let m):
            return "daily-\(m.rawValue)"
        case .freePractice(let id, _):
            return "free-\(id.uuidString)"
        }
    }

    var initialMode: CoachPracticeMode {
        switch self { case .dailyEnglishLesson(let m), .freePractice(_, let m): m }
    }
}

@MainActor
@Observable
final class CoachRoleplayController {
    struct ReviewFailureState: Identifiable {
        let id = UUID()
        let message: String
        let archiveAfterReview: Bool
    }

    let target: CoachStudioTarget
    var providers: [ProviderConfig]
    let coach: CoachRuntime
    let speech: CoachSpeechRuntime
    let preferences: AppPreferences
    let voice: LiveVoiceRuntime
    let consent: AIConsentGate
    let onFinishAndArchive: () -> Void

    var mode: CoachPracticeMode
    var realtimeProviderID: UUID?
    var activeProviderName = ""
    var activeRealtimeModelID = ""
    var activeMicrophoneScope: String?
    var realtimeBaselineSeconds: Double = 0
    var callStartedOnce = false
    var includesAIReview = true
    var approvedReviewScope: String?

    var draftInput = ""
    var dictationPrefix = ""
    var isSending = false
    var isReviewingOrArchiving = false
    var slowPlayback = false
    var showHints = false
    var showQuickKeySetup = false
    var errorMessage: String?
    var reviewFailurePrompt: ReviewFailureState?

    @ObservationIgnored private var oldIdleTimer: Bool?
    @ObservationIgnored private var startCallTask: Task<Void, Never>?
    @ObservationIgnored private var finishTask: Task<Void, Never>?
    @ObservationIgnored private var modeTask: Task<Void, Never>?
    @ObservationIgnored private var replyEpoch = UUID()
    @ObservationIgnored private var replyTask: Task<Void, Never>?

    init(
        target: CoachStudioTarget,
        providers: [ProviderConfig],
        coach: CoachRuntime = .shared,
        speech: CoachSpeechRuntime = .shared,
        preferences: AppPreferences = .shared,
        voice: LiveVoiceRuntime = LiveVoiceRuntime(),
        consent: AIConsentGate = AIConsentGate(),
        onFinishAndArchive: @escaping () -> Void = {}
    ) {
        self.target = target
        self.providers = providers
        self.coach = coach
        self.speech = speech
        self.preferences = preferences
        self.voice = voice
        self.consent = consent
        self.onFinishAndArchive = onFinishAndArchive
        self.mode = target.initialMode
    }

    // MARK: - Derived State

    var theme: DS.AccentTheme { preferences.accentTheme }

    var realtimeProviders: [ProviderConfig] {
        providers.filter(LiveVoicePolicy.supports)
    }

    var selectedRealtimeProvider: ProviderConfig? {
        realtimeProviders.first { $0.id == realtimeProviderID } ?? realtimeProviders.first
    }

    var isDailyLesson: Bool { if case .dailyEnglishLesson = target { return true }; return false }
    var freeSession: CoachPracticeSession? {
        if case .freePractice(let id, _) = target { return coach.freeSession(id: id) }
        return nil
    }
    var reviewDestination: CoachReviewDestination? { CoachReviewDestination { [weak self] in self?.resolvedTutorTarget() } }
    private func resolvedTutorTarget() -> CoachTutorTarget? {
        CoachTutorClient.resolveTutorTarget(preferredID: coach.profile.preferredTargetID, providers: providers)
    }
    var usesBeginnerVoiceLesson: Bool {
        mode == .realtime && isDailyLesson && coach.profile.level == .a1
    }
    var beginnerVoiceLines: [EnglishLessonChunk] {
        CoachTutorPrompts.beginnerVoiceLines(for: coach.activeLesson)
    }
    var hasRequiredBeginnerVoiceLines: Bool {
        !usesBeginnerVoiceLesson || !beginnerVoiceLines.isEmpty
    }
    var activeLanguage: String { freeSession?.profile.language ?? "en" }
    var activeSpeechLocale: String {
        isDailyLesson ? coach.profile.accent.localeIdentifier : CoachSpeechRuntime.speechLocaleIdentifier(for: activeLanguage)
    }
    var sharedTurns: [EnglishRoleplayTurn] {
        (isDailyLesson ? coach.activeLesson?.roleplayTurns : freeSession?.turns) ?? []
    }
    var ledgerSessionID: UUID { (isDailyLesson ? coach.activeLesson?.id : freeSession?.id) ?? UUID() }

    var pendingTurn: EnglishRoleplayTurn? {
        sharedTurns.last.flatMap { $0.awaitingTutorReply == true ? $0 : nil }
    }

    var canSendTurn: Bool {
        !isSending && pendingTurn == nil && !draftInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Lifecycle Handlers

    func handleAppear() {
        if realtimeProviders.isEmpty && mode == .realtime {
            mode = .turnBased
        }
        if realtimeProviderID == nil {
            realtimeProviderID = freeSession?.preferredProviderID ?? realtimeProviders.first?.id
        }
        ensureTurnBasedOpeningGreetingIfNeeded()
        if mode == .turnBased, sharedTurns.count == 1 {
            speakOpeningTutorTurnIfPresent()
        }
    }

    private func stopLocalSpeech() { speech.stopSpeaking(); speech.stopRecording() }
    private func speakOpeningTutorTurnIfPresent() {
        if let first = sharedTurns.first, first.speaker == .tutor { speakText(first.text, automatic: true) }
    }

    private func finishVoiceIfRunning() async {
        guard voice.state.isRunning else { return }
        await voice.finishWithTranscript()
        flushVoiceLines(ending: true)
    }

    private func cancelReply() {
        replyEpoch = UUID()
        replyTask?.cancel()
        replyTask = nil
        isSending = false
    }

    func switchMode(to nextMode: CoachPracticeMode) {
        modeTask?.cancel()
        modeTask = nil
        guard nextMode != mode, !isReviewingOrArchiving else { return }
        cancelReply()
        consent.pending = nil
        startCallTask?.cancel()
        startCallTask = nil
        stopLocalSpeech()
        if voice.state.isRunning {
            modeTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.finishVoiceIfRunning()
                guard !Task.isCancelled else { return }
                self.mode = nextMode
                self.modeTask = nil
            }
        } else {
            mode = nextMode
        }
    }

    func resolvePendingTurn(edit: Bool) {
        guard let turn = pendingTurn, !isSending else { return }
        cancelReply()
        consent.pending = nil
        do {
            try coach.abandonPendingReply(sessionID: ledgerSessionID, turnID: turn.id)
            if edit { draftInput = turn.text }
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    func handleModeChange(to nextMode: CoachPracticeMode) {
        guard nextMode == .turnBased else { return }
        let wasEmpty = sharedTurns.isEmpty
        ensureTurnBasedOpeningGreetingIfNeeded()
        if wasEmpty { speakOpeningTutorTurnIfPresent() }
    }

    func handleVoiceRunningChange(_ running: Bool) {
        if running {
            oldIdleTimer = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        } else {
            restoreIdleTimer()
            flushVoiceLines(ending: true)
            if let failure = voice.state.lastFailure {
                errorMessage = failure
            }
        }
    }

    func handleDisappear() {
        tearDownActiveAudio()
    }

    func cancelAndDismiss(onDismiss: () -> Void) {
        handleDisappear()
        onDismiss()
    }

    // MARK: - Speech & Turn-Based Actions

    func speakText(_ text: String, automatic: Bool = false) {
        if automatic {
            speech.speak(text, localeIdentifier: activeSpeechLocale, slow: slowPlayback)
            return
        }
        speech.speakWithPreferences(
            text,
            localeIdentifier: activeSpeechLocale,
            slow: slowPlayback,
            providers: providers,
            gate: consent
        )
    }

    func ensureTurnBasedOpeningGreetingIfNeeded() {
        guard mode == .turnBased, !isDailyLesson, let session = freeSession, session.turns.isEmpty else { return }
        let greeting = CoachTutorPrompts.defaultOpeningGreeting(for: session.profile)
        coach.ensureOpeningGreetingForFreeSession(sessionID: session.id, greeting: greeting)
    }

    func toggleTurnRecording() {
        if speech.isRecording {
            speech.stopRecording()
            return
        }
        dictationPrefix = draftInput.trimmingCharacters(in: .whitespacesAndNewlines)
        speech.startLanguageRecording(localeIdentifier: activeSpeechLocale) { [weak self] transcript, _, _ in
            guard let self else { return }
            let spoken = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spoken.isEmpty else { return }
            if self.dictationPrefix.isEmpty {
                self.draftInput = spoken
            } else {
                self.draftInput = "\(self.dictationPrefix) \(spoken)"
            }
        }
    }

    func sendTurnBasedUtterance(in modelContext: ModelContext) {
        guard mode == .turnBased, !isSending, !isReviewingOrArchiving else { return }
        let epoch = replyEpoch
        if speech.isRecording {
            speech.stopRecording()
        }
        let sessionID = ledgerSessionID
        let retry = pendingTurn
        let utterance = retry?.text ?? draftInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !utterance.isEmpty else { return }
        guard let resolved = resolvedTutorTarget() else {
            errorMessage = CoachTutorError.noReadyModel.localizedDescription
            return
        }
        let recipient = AppCompliance.recipient(
            provider: resolved.provider.name,
            model: resolved.target.modelDisplayName,
            baseURL: resolved.provider.baseURL
        )
        let validate = resolved.provider.transmissionCheck(for: resolved.target.modelID)

        consent.perform(recipients: [recipient], search: false, tools: false, isCurrent: { (try? validate()) != nil }) { [weak self] in
            guard let self, self.replyEpoch == epoch, self.mode == .turnBased, self.ledgerSessionID == sessionID,
                  self.pendingTurn?.id == retry?.id, !self.isSending else { return }
            let turn: EnglishRoleplayTurn
            do {
                try validate()
                turn = try self.coach.beginTurnBasedReply(sessionID: sessionID, text: utterance)
            } catch {
                self.errorMessage = error.localizedDescription
                return
            }
            if retry == nil { self.draftInput = "" }
            self.isSending = true
            self.replyTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.replyEpoch == epoch {
                        self.isSending = false
                        self.replyTask = nil
                    }
                }
                do {
                    try Task.checkCancellation()
                    guard self.pendingTurn?.id == turn.id else { throw AppCompliance.RequestChanged() }
                    try validate()
                    let exchange: RoleplayExchangeResponse
                    if self.isDailyLesson, let lesson = self.coach.activeLesson, lesson.id == sessionID {
                        exchange = try await CoachTutorClient.replyInRoleplay(
                            lesson: lesson,
                            profile: self.coach.profile,
                            memory: self.coach.memory,
                            target: resolved.target,
                            provider: resolved.provider,
                            spec: resolved.spec,
                            context: modelContext
                        )
                    } else if let session = self.freeSession, session.id == sessionID {
                        exchange = try await CoachTutorClient.replyInFreePractice(
                            session: session,
                            target: resolved.target,
                            provider: resolved.provider,
                            spec: resolved.spec,
                            context: modelContext
                        )
                    } else {
                        throw AppCompliance.RequestChanged()
                    }
                    try Task.checkCancellation()
                    try self.coach.finishTurnBasedReply(sessionID: sessionID, turnID: turn.id, exchange: exchange)
                    self.speakText(exchange.tutorReply, automatic: true)
                    self.preferences.triggerLightHaptic()
                } catch is CancellationError {
                } catch {
                    guard !Task.isCancelled, self.replyEpoch == epoch else { return }
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Realtime Voice Wiring & Review/Archive Pipeline

    func buildRealtimeInstructionsAndHistory() -> (instructions: String, history: [RealtimeHistoryTurn], tapToTalk: Bool) {
        CoachTutorPrompts.realtimeRoleplayInstructions(
            isDailyLesson: isDailyLesson,
            activeLesson: coach.activeLesson,
            freeSession: freeSession,
            profile: coach.profile,
            memory: coach.memory,
            sharedTurns: sharedTurns
        )
    }

    func startRealtimeCall(provider: ProviderConfig) {
        let modelID = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
        guard !modelID.isEmpty, !voice.state.isRunning, hasRequiredBeginnerVoiceLines else { return }
        let voiceConnection = AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider)
        let microphone = LiveVoicePolicy.microphoneApproval(provider: provider, model: modelID, coaching: true)
        let voiceTransmissionCheck = provider.transmissionCheck()
        let voiceIsCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.selectedRealtimeProvider?.id == provider.id &&
                LiveVoicePolicy.supports(provider) &&
                RealtimeModelDiscoveryPicker.resolvedModelID(for: provider) == modelID &&
                AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider) == voiceConnection &&
                (try? voiceTransmissionCheck()) != nil
        }
        let destination = includesAIReview ? reviewDestination : nil
        let reviewScope = destination?.entry(.practiceReview).scope
        let plannedReview = includesAIReview
        let dailyLesson = isDailyLesson
        let practiceStore = coach

        CoachReviewDestination.authorizeCall(
            gate: consent,
            provider: provider,
            modelID: modelID,
            review: destination,
            includesJournal: dailyLesson,
            forceConfirmation: (activeMicrophoneScope.map { $0 != microphone.scope } ?? false)
                || (callStartedOnce && plannedReview && approvedReviewScope != reviewScope),
            isCurrent: { [weak self] in
                guard let self else { return false }
                return voiceIsCurrent() && plannedReview == self.includesAIReview &&
                    (!plannedReview || self.reviewDestination?.entry(.practiceReview).scope == reviewScope)
            }
        ) { [weak self, weak practiceStore] in
            guard let self else { return }
            self.approvedReviewScope = reviewScope
            self.stopLocalSpeech()
            SpeechService.shared.stopSpeaking()
            SpeechService.shared.stopDictationIfActive()

            self.activeProviderName = provider.name
            self.activeRealtimeModelID = modelID
            self.activeMicrophoneScope = microphone.scope
            self.realtimeBaselineSeconds = self.freeSession?.callSeconds ?? 0
            self.callStartedOnce = true
            self.voice.transcript.reset()

            let payload = self.buildRealtimeInstructionsAndHistory()
            let convID = self.ledgerSessionID
            let lang = self.activeLanguage

            self.voice.checkpoint = { [weak practiceStore] lines in
                practiceStore?.checkpointVoiceLines(lines, sessionID: convID, dailyLesson: dailyLesson)
            }

            self.startCallTask?.cancel()
            self.startCallTask = Task { [weak self] in
                guard let self, !Task.isCancelled, self.mode == .realtime else { return }
                await self.voice.start(
                    provider: provider,
                    model: modelID,
                    approval: microphone,
                    practiceInstructions: payload.instructions,
                    practiceLanguage: lang,
                    practiceHistory: payload.history,
                    tapToTalk: payload.tapToTalk,
                    preferences: .load(LiveVoicePreferences.key(subject: "practice", backend: LiveVoicePolicy.backend(for: provider) ?? .openAI)),
                    ledgerConversationID: convID,
                    isCurrent: voiceIsCurrent
                )
            }
        }
    }

    func flushVoiceLines(ending: Bool) {
        defer { if ending { coach.flushVoiceCheckpoint() } }
        guard !voice.transcript.lines.isEmpty else { return }
        let elapsed = voice.state.elapsedCallSeconds
        if isDailyLesson {
            coach.syncRealtimeLinesToActiveLesson(voice.transcript.lines, ending: ending)
        } else if let session = freeSession {
            coach.syncRealtimeLinesToFreeSession(
                sessionID: session.id,
                lines: voice.transcript.lines,
                addedCallSeconds: realtimeBaselineSeconds + elapsed,
                incomplete: voice.transcript.incompleteTranscript,
                tapToTalk: voice.state.speakerRequiresTapTurns ? nil : voice.state.usesTapTurns,
                ending: ending
            )
        }
    }

    private func annotateUnreviewedTurns(
        using destination: CoachReviewDestination,
        sessionID: UUID,
        in modelContext: ModelContext
    ) async throws {
        let sceneName = isDailyLesson
            ? (coach.activeLesson?.title ?? "Daily English")
            : (freeSession?.displayTitle ?? "Language Practice")
        let level = isDailyLesson ? coach.profile.level : (freeSession?.profile.level ?? .b1)

        let batch = try await CoachTutorClient.reviewRealtimeTurns(
            language: activeLanguage,
            level: level,
            sceneTitle: sceneName,
            turns: sharedTurns,
            destination: destination,
            context: modelContext,
            sessionID: sessionID
        )
        guard ledgerSessionID == sessionID else { return }
        if isDailyLesson {
            coach.applyTurnAnnotationsToActiveLesson(batch.annotations)
            for card in batch.cards {
                coach.upsertReviewCard(card, scheduleImmediately: false)
            }
        } else if let session = freeSession {
            coach.applyReviewAndFinishFreeSession(
                sessionID: session.id,
                annotations: batch.annotations,
                newCards: batch.cards,
                summary: batch.summary,
                markCompleted: false
            )
        }
    }

    func finishPractice(archive: Bool, in modelContext: ModelContext, onDismiss: @escaping () -> Void) {
        guard !isReviewingOrArchiving else { return }
        isReviewingOrArchiving = true
        let sessionID = ledgerSessionID
        finishTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.finishVoiceIfRunning()
            self.stopLocalSpeech()
            self.isReviewingOrArchiving = false
            guard !Task.isCancelled, self.ledgerSessionID == sessionID else { return }

            let annotate = !CoachTutorParsers.turnsAwaitingReview(in: self.sharedTurns).isEmpty
            let summarize = archive && self.isDailyLesson &&
                self.coach.activeLesson.map { $0.completedDrillCount > 0 || $0.learnerTurnCount > 0 } == true
            guard self.includesAIReview, annotate || summarize, let destination = self.reviewDestination else {
                if archive { self.archivePractice(onDismiss: onDismiss) }
                return
            }
            var entries: [AutomaticAIRecipientPlan.Entry] = []
            if annotate { entries.append(destination.entry(.practiceReview)) }
            if summarize { entries.append(destination.entry(.lessonJournal)) }
            let reviewScope = destination.entry(.practiceReview).scope
            self.consent.perform(
                recipients: [destination.recipient],
                automaticRecipients: entries.map(\.disclosure),
                automaticScopes: Set(entries.map(\.scope)),
                forceConfirmation: self.callStartedOnce && self.approvedReviewScope != reviewScope,
                isCurrent: { [weak self] in
                    guard let self else { return false }
                    return self.ledgerSessionID == sessionID && self.includesAIReview && destination.isCurrent
                }
            ) { [weak self] in
                guard let self else { return }
                self.approvedReviewScope = reviewScope
                self.isReviewingOrArchiving = true
                self.finishTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.isReviewingOrArchiving = false }
                    do {
                        if annotate {
                            try await self.annotateUnreviewedTurns(
                                using: destination,
                                sessionID: sessionID,
                                in: modelContext
                            )
                        }
                        guard !Task.isCancelled, archive, self.ledgerSessionID == sessionID else { return }
                        var summary: String?
                        var updatedNotes: String?
                        if summarize, let lesson = self.coach.activeLesson {
                            let noteStamp = self.coach.memory.tutorNotesUpdatedAt
                            let result = try await CoachTutorClient.summarizeLessonForJournal(
                                lesson: lesson,
                                profile: self.coach.profile,
                                memory: self.coach.memory,
                                destination: destination,
                                context: modelContext
                            )
                            summary = result.tutorSummary
                            if noteStamp == self.coach.memory.tutorNotesUpdatedAt {
                                updatedNotes = result.updatedTutorNotes
                            }
                        }
                        guard !Task.isCancelled, self.ledgerSessionID == sessionID else { return }
                        self.archivePractice(summary: summary, updatedNotes: updatedNotes, onDismiss: onDismiss)
                    } catch is CancellationError {
                    } catch {
                        guard self.ledgerSessionID == sessionID else { return }
                        self.reviewFailurePrompt = ReviewFailureState(
                            message: error.localizedDescription,
                            archiveAfterReview: archive
                        )
                    }
                }
            }
        }
    }

    func archivePractice(summary: String? = nil, updatedNotes: String? = nil, onDismiss: () -> Void) {
        do {
            if isDailyLesson, let lesson = coach.activeLesson {
                try coach.finalizeLessonToJournal(
                    tutorSummary: summary ?? lesson.journalSummary,
                    updatedTutorNotes: updatedNotes
                )
            } else if let session = freeSession {
                coach.finishPausedFreeSession(sessionID: session.id)
            }
            onDismiss()
            onFinishAndArchive()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func restoreIdleTimer() {
        if let oldIdleTimer {
            UIApplication.shared.isIdleTimerDisabled = oldIdleTimer
            self.oldIdleTimer = nil
        }
    }

    func tearDownActiveAudio() {
        modeTask?.cancel()
        modeTask = nil
        cancelReply()
        finishTask?.cancel()
        finishTask = nil
        consent.pending = nil
        isReviewingOrArchiving = false
        startCallTask?.cancel()
        startCallTask = nil
        if voice.state.isRunning {
            voice.stop()
        }
        flushVoiceLines(ending: true)
        restoreIdleTimer()
        stopLocalSpeech()
    }
}
