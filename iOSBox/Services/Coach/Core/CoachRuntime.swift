import Foundation
import FugueCore
import FugueLLM

@MainActor
@Observable
final class CoachRuntime {
    static let shared: CoachRuntime = {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-ui-test-learning-journal")
            || ProcessInfo.processInfo.arguments.contains("-ui-test-voice-practice") {
            let fixture = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            if ProcessInfo.processInfo.arguments.contains("-ui-test-unreadable-journal") {
                try? Data("incomplete".utf8).write(to: fixture)
            }
            return CoachRuntime(fileURL: fixture)
        }
        #endif
        return CoachRuntime()
    }()

    let lessons = CoachLessonStore()
    let memoryStore = CoachMemoryStore()
    let freeSessions = CoachFreeSessionStore()
    let reviewCardsStore = CoachReviewCardStore()

    private(set) var storageError: String?
    private(set) var loadFailure: Error?
    var unreadableFileURL: URL? { loadFailure == nil ? nil : fileURL }

    @ObservationIgnored private let historyStorage = CoachHistoryStorage()
    @ObservationIgnored private var durableState = CoachPersistedState()
    @ObservationIgnored private var checkpointState: CoachPersistedState?
    @ObservationIgnored private var pendingCheckpoint: DispatchWorkItem?
    @ObservationIgnored private var checkpointGeneration = 0
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let cloudSync: CloudSyncRuntime
    @ObservationIgnored internal var didAbsorbLegacySessions = false

    init(
        fileURL: URL? = CoachRuntime.defaultFileURL(),
        cloudSync: CloudSyncRuntime = .shared
    ) {
        self.fileURL = fileURL
        self.cloudSync = cloudSync
        memoryStore.onProfileChanged = { [weak self] in
            self?.save()
        }
        reload()
    }

    nonisolated static func defaultFileURL() -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("english-coach-store.json")
    }

    nonisolated static func todayDateKey(now: Date = Date()) -> String {
        CoachPersistedState.todayDateKey(now: now)
    }

    // MARK: - Forwarding State Facade

    var hasCompletedOnboarding: Bool { memoryStore.hasCompletedOnboarding }

    var profile: EnglishLearnerProfile {
        get { memoryStore.profile }
        set { memoryStore.profile = newValue }
    }

    var memory: EnglishLearnerMemory { memoryStore.memory }
    var activeLesson: EnglishDailyLesson? { lessons.activeLesson }
    var pausedLessons: [EnglishDailyLesson] { lessons.pausedLessons }
    var recentTopicTitles: [String] { lessons.recentTopicTitles }
    var journalEntries: [EnglishStudyLogEntry] { lessons.journalEntries }
    var reviewCards: [CoachReviewCard] { reviewCardsStore.reviewCards }
    var freePracticeSessions: [CoachPracticeSession] { freeSessions.freePracticeSessions }

    var currentStreakDays: Int {
        lessons.currentStreakDays(freePracticeSessions: freeSessions.freePracticeSessions)
    }

    var nextDayNumber: Int { lessons.nextDayNumber }
    var nextLessonPracticeContext: String? { lessons.nextLessonPracticeContext }

    var independentlyUsedPhraseCount: Int {
        lessons.independentlyUsedPhraseCount(memory: memoryStore.memory)
    }

    var resumableFreeSession: CoachPracticeSession? {
        freeSessions.resumableFreeSession
    }

    internal var snapshotState: CoachPersistedState {
        CoachPersistedState(
            hasCompletedOnboarding: memoryStore.hasCompletedOnboarding,
            profile: memoryStore.profile,
            memory: memoryStore.memory,
            activeLesson: lessons.activeLesson,
            pausedLessons: lessons.pausedLessons,
            recentTopicTitles: lessons.recentTopicTitles,
            journalEntries: lessons.journalEntries,
            reviewCards: reviewCardsStore.reviewCards,
            removedReviewCards: reviewCardsStore.removedReviewCards,
            freePracticeSessions: freeSessions.freePracticeSessions,
            deletedFreeSessionIDs: freeSessions.deletedFreeSessionIDs
        )
    }

    // MARK: - Persistence & Recovery

    private func withoutAutosave(_ work: () throws -> Void) rethrows {
        let wasSuppressed = memoryStore.suppressAutosave
        memoryStore.suppressAutosave = true
        defer { memoryStore.suppressAutosave = wasSuppressed }
        try work()
    }

    func reportLegacyImportFailure(_ error: Error) {
        storageError = error.localizedDescription
    }

    func commit(_ state: CoachPersistedState) throws {
        try persist(state)
        install(state)
    }

    private func saveIfChanged(_ changed: Bool) {
        if changed { save() }
    }

    func reload() {
        flushVoiceCheckpoint()
        guard let fileURL else { return }
        withoutAutosave {
            do {
                var state = try CoachHistoryWriter.readHistory(from: fileURL)
                CoachStateMerger.reconcileLearningFacts(in: &state)
                install(state)
                durableState = state
                loadFailure = nil
                storageError = nil
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                loadFailure = nil
                storageError = nil
            } catch {
                loadFailure = error
                storageError = error.localizedDescription
            }
        }
    }

    internal func install(_ state: CoachPersistedState) {
        withoutAutosave {
            memoryStore.install(from: state)
            lessons.install(from: state)
            reviewCardsStore.install(from: state)
            freeSessions.install(from: state)
        }
    }

    func save() {
        saveCurrentState(edit: nil)
    }

    private func saveCurrentState(edit: CoachHistoryStorage.SessionEdit?) {
        do { try persist(snapshotState, editedSession: edit) }
        catch {
            install(durableState)
            storageError = error.localizedDescription
        }
    }

    private func persist(_ state: CoachPersistedState,
                         editedSession: (previous: [CoachPracticeSession], id: UUID)? = nil) throws {
        if let loadFailure { throw loadFailure }
        do {
            guard let fileURL else { durableState = state; return }
            flushVoiceCheckpoint()
            try historyStorage.save(state, to: fileURL, edit: editedSession)
            durableState = state
            storageError = nil
            if fileURL == Self.defaultFileURL() {
                cloudSync.markLocalDataChanged()
            }
        } catch {
            storageError = error.localizedDescription
            throw error
        }
    }

    /// Streaming callbacks only enqueue immutable state. A later snapshot includes
    /// the earlier transcript, so queued writes that haven't started can be dropped.
    func checkpointVoiceLines(_ lines: [LiveVoiceLine], sessionID: UUID, dailyLesson: Bool) {
        guard loadFailure == nil else { return }
        var edit: CoachHistoryStorage.SessionEdit?
        if dailyLesson {
            guard activeLesson?.id == sessionID,
                  lessons.syncRealtimeLines(lines, memoryStore: memoryStore) else { return }
        } else {
            let previous = freeSessions.freePracticeSessions
            guard freeSessions.syncRealtimeLines(sessionID: sessionID, lines: lines) else { return }
            edit = (previous, sessionID)
        }
        guard let fileURL else { return }
        pendingCheckpoint?.cancel()
        checkpointGeneration &+= 1
        let generation = checkpointGeneration
        let state = snapshotState
        checkpointState = state
        pendingCheckpoint = historyStorage.checkpoint(state, to: fileURL, edit: edit) { [weak self] error in
            guard let self, generation == self.checkpointGeneration else { return }
            self.finishCheckpoint(error)
        }
    }

    private func finishCheckpoint(_ error: String?) {
        if error == nil, let checkpointState { durableState = checkpointState }
        checkpointState = nil
        pendingCheckpoint = nil
        storageError = error
        if error == nil, fileURL == Self.defaultFileURL() { cloudSync.markLocalDataChanged() }
    }

    func flushVoiceCheckpoint() {
        guard pendingCheckpoint != nil else { return }
        checkpointGeneration &+= 1
        finishCheckpoint(historyStorage.flush())
    }

    func resetAfterExport(of original: Data) throws {
        guard let failure = loadFailure, let fileURL else { return }
        guard try Data(contentsOf: fileURL) == original else { throw CocoaError(.fileWriteFileExists) }
        loadFailure = nil
        do {
            try persist(CoachPersistedState())
        } catch {
            loadFailure = failure
            throw error
        }
        reload()
    }

    // MARK: - Onboarding & Lessons

    func completeOnboarding(with updatedProfile: EnglishLearnerProfile) {
        guard loadFailure == nil else { return }
        withoutAutosave {
            memoryStore.profile = updatedProfile
            memoryStore.hasCompletedOnboarding = true
        }
        save()
    }

    func setActiveLesson(_ lesson: EnglishDailyLesson) throws {
        var state = snapshotState
        CoachLessonStore.applyActiveLesson(lesson, to: &state)
        try commit(state)
    }

    @discardableResult
    func loadSampleStarterLesson() -> Bool {
        let sample = CoachLessonStore.makeSampleStarterLesson(dayNumber: nextDayNumber)
        do {
            try setActiveLesson(sample)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Shadowing Updates & Weak Word Memory

    func recordShadowingEvaluation(drillID: UUID, evaluation: ShadowingEvaluationSummary) {
        saveIfChanged(lessons.recordShadowingEvaluation(drillID: drillID, evaluation: evaluation, memoryStore: memoryStore))
    }

    func setShadowingCoachFeedback(drillID: UUID, feedback: String) {
        saveIfChanged(lessons.setShadowingCoachFeedback(drillID: drillID, feedback: feedback))
    }

    func recordWeakWord(_ word: String, heardAs: String? = nil) {
        memoryStore.recordWeakWord(word, heardAs: heardAs)
    }

    func removeWeakWord(id: UUID) {
        saveIfChanged(memoryStore.removeWeakWord(id: id))
    }

    func removeGrammarBlindspot(id: UUID) {
        saveIfChanged(memoryStore.removeGrammarBlindspot(id: id))
    }

    // MARK: - Roleplay Turn & Dual-Mode Sync

    /// Commit the learner's turn before sending the network request. A retry reuses its ID.
    func beginTurnBasedReply(sessionID: UUID, text: String, now: Date = Date()) throws -> EnglishRoleplayTurn {
        let turns = activeLesson?.id == sessionID ? activeLesson?.roleplayTurns : freeSession(id: sessionID)?.turns
        if let last = turns?.last,
           last.awaitingTutorReply == true {
            guard last.text == text else { throw AppCompliance.RequestChanged() }
            return last
        }
        var turn = EnglishRoleplayTurn(speaker: .learner, text: text, awaitingTutorReply: true, createdAt: now)
        try updateTurnBasedSession(sessionID, now: now) { turns, targets in
            turn.usedTargetPhrases = CoachFreeSessionStore.matchedTargets(in: text, targets: targets)
            turns.append(turn)
        }
        return turn
    }

    func abandonPendingReply(sessionID: UUID, turnID: UUID, now: Date = .now) throws {
        try updateTurnBasedSession(sessionID, now: now) { turns, _ in
            guard let i = turns.indices.last, turns[i].id == turnID, turns[i].speaker == .learner,
                  turns[i].awaitingTutorReply == true else { throw AppCompliance.RequestChanged() }
            // Preserve an explicit terminal state when an offline peer still holds a pending copy.
            turns[i].awaitingTutorReply = false
            turns[i].interrupted = true
            turns[i].usedTargetPhrases = []
        }
    }

    func finishTurnBasedReply(
        sessionID: UUID,
        turnID: UUID,
        exchange: RoleplayExchangeResponse,
        now: Date = Date()
    ) throws {
        try updateTurnBasedSession(sessionID, now: now, exchange: exchange) { turns, _ in
            guard let i = turns.indices.last, turns[i].id == turnID, turns[i].awaitingTutorReply == true else {
                throw AppCompliance.RequestChanged()
            }
            turns[i].awaitingTutorReply = false
            turns[i].grammarCorrection = exchange.grammarCorrection.flatMap { $0.isEmpty ? nil : $0 }
            turns[i].nativeRecast = exchange.nativeRecast.flatMap { $0.isEmpty ? nil : $0 }
            turns[i].blindspotPattern = exchange.blindspotPattern.flatMap { $0.isEmpty ? nil : $0 }
            turns.append(
                EnglishRoleplayTurn(
                    speaker: .tutor,
                    text: exchange.tutorReply,
                    hintZh: exchange.tutorHintZh.flatMap { $0.isEmpty ? nil : $0 },
                    createdAt: max(now, turns[i].createdAt.addingTimeInterval(0.01))
                )
            )
        }
    }

    private func updateTurnBasedSession(
        _ id: UUID,
        now: Date,
        exchange: RoleplayExchangeResponse? = nil,
        update: (inout [EnglishRoleplayTurn], [String]) throws -> Void
    ) throws {
        var state = snapshotState
        let learnerText: String?
        let english: Bool
        if var lesson = state.activeLesson, lesson.id == id {
            learnerText = lesson.roleplayTurns.last?.text
            english = true
            try update(&lesson.roleplayTurns, lesson.chunks.map(\.phrase))
            CoachStateMerger.reconcile(&lesson, journal: &state.journalEntries, memory: &state.memory)
            state.activeLesson = lesson
        } else if let i = state.freePracticeSessions.firstIndex(where: { $0.id == id && $0.isResumable }) {
            var session = state.freePracticeSessions[i]
            learnerText = session.turns.last?.text
            english = session.profile.language == "en"
            try update(&session.turns, session.targets.map(\.expression))
            session.lastMode = .turnBased
            session.updatedAt = now
            state.freePracticeSessions[i] = session
        } else {
            throw AppCompliance.RequestChanged()
        }
        if english, let learnerText,
           let pattern = exchange?.blindspotPattern?.trimmingCharacters(in: .whitespacesAndNewlines), !pattern.isEmpty,
           let recast = exchange?.nativeRecast?.trimmingCharacters(in: .whitespacesAndNewlines), !recast.isEmpty {
            CoachMemoryStore.recordGrammarBlindspot(
                pattern: pattern,
                userExample: learnerText,
                nativeFix: recast,
                in: &state.memory
            )
        }
        try commit(state)
    }

    func appendRoleplayExchange(
        learnerText: String,
        grammarCorrection: String?,
        nativeRecast: String?,
        blindspotPattern: String?,
        tutorReply: String,
        tutorHintZh: String?
    ) {
        guard let id = activeLesson?.id else { return }
        appendTurnBasedExchangeToFreeSession(
            sessionID: id,
            learnerText: learnerText,
            grammarCorrection: grammarCorrection,
            nativeRecast: nativeRecast,
            blindspotPattern: blindspotPattern,
            tutorReply: tutorReply,
            tutorHintZh: tutorHintZh
        )
    }

    func syncRealtimeLinesToActiveLesson(_ lines: [LiveVoiceLine], ending: Bool = false) {
        saveIfChanged(lessons.syncRealtimeLines(lines, ending: ending, memoryStore: memoryStore))
    }

    func applyTurnAnnotationsToActiveLesson(_ annotations: [RoleplayTurnAnnotation]) {
        saveIfChanged(lessons.applyTurnAnnotations(annotations, memoryStore: memoryStore))
    }

    // MARK: - Multi-Language Free Scenario Practice Sessions

    @discardableResult
    func createFreePracticeSession(
        profile: PracticeProfile,
        mode: CoachPracticeMode,
        preferredProviderID: UUID? = nil,
        preferredRealtimeModelID: String? = nil,
        initialTutorGreeting: String? = nil,
        now: Date = Date()
    ) -> CoachPracticeSession {
        let due = dueReviewCards(forLanguage: profile.language, limit: 2, now: now)
        let session = freeSessions.createSession(
            profile: profile,
            mode: mode,
            dueCards: due,
            preferredProviderID: preferredProviderID,
            preferredRealtimeModelID: preferredRealtimeModelID,
            initialTutorGreeting: initialTutorGreeting,
            now: now
        )
        save()
        return session
    }

    func freeSession(id: UUID) -> CoachPracticeSession? {
        freeSessions.session(id: id)
    }

    func syncRealtimeLinesToFreeSession(
        sessionID: UUID,
        lines: [LiveVoiceLine],
        addedCallSeconds: Double = 0,
        incomplete: Bool = false,
        tapToTalk: Bool? = nil,
        ending: Bool = false,
        now: Date = Date()
    ) {
        let previous = freeSessions.freePracticeSessions
        if freeSessions.syncRealtimeLines(
            sessionID: sessionID,
            lines: lines,
            addedCallSeconds: addedCallSeconds,
            incomplete: incomplete,
            tapToTalk: tapToTalk,
            ending: ending,
            now: now
        ) {
            saveCurrentState(edit: (previous, sessionID))
        }
    }

    func ensureOpeningGreetingForFreeSession(sessionID: UUID, greeting: String, now: Date = Date()) {
        saveIfChanged(freeSessions.ensureOpeningGreeting(sessionID: sessionID, greeting: greeting, now: now))
    }

    func appendTurnBasedExchangeToFreeSession(
        sessionID: UUID,
        learnerText: String,
        grammarCorrection: String?,
        nativeRecast: String?,
        blindspotPattern: String?,
        tutorReply: String,
        tutorHintZh: String?,
        now: Date = Date()
    ) {
        guard let turn = try? beginTurnBasedReply(sessionID: sessionID, text: learnerText, now: now) else { return }
        try? finishTurnBasedReply(
            sessionID: sessionID,
            turnID: turn.id,
            exchange: .init(
                tutorReply: tutorReply,
                tutorHintZh: tutorHintZh,
                grammarCorrection: grammarCorrection,
                nativeRecast: nativeRecast,
                blindspotPattern: blindspotPattern
            ),
            now: now
        )
    }

    func applyReviewAndFinishFreeSession(
        sessionID: UUID,
        annotations: [RoleplayTurnAnnotation],
        newCards: [CoachReviewCard],
        summary: String?,
        markCompleted: Bool = true,
        now: Date = Date()
    ) {
        saveIfChanged(freeSessions.applyReview(
            sessionID: sessionID,
            annotations: annotations,
            newCards: newCards,
            summary: summary,
            markCompleted: markCompleted,
            now: now,
            recordBlindspot: { [memoryStore] pattern, example, fix in
                memoryStore.recordGrammarBlindspot(pattern: pattern, userExample: example, nativeFix: fix)
            },
            upsertCard: { [reviewCardsStore] card in
                reviewCardsStore.upsert(card, scheduleImmediately: false)
            }
        ))
    }

    func finishPausedFreeSession(sessionID: UUID, now: Date = Date()) {
        saveIfChanged(freeSessions.finishPaused(sessionID: sessionID, now: now))
    }

    func deleteFreePracticeSession(id: UUID, now: Date = Date()) {
        freeSessions.deleteSession(id: id, now: now)
        save()
    }

    // MARK: - Cross-Provider Language-Scoped SRS Review Pool

    /// Import only the reviewed sentence. A new roleplay targets this card even if older cards are due.
    /// Commit both records at once so a storage failure cannot leave a phantom lesson or reset a rating.
    @discardableResult
    func practiceEnglishMaterial(_ sentence: String, scene: String? = nil, now: Date = .now) throws -> CoachPracticeSession? {
        let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= Self.materialLimit else { throw CocoaError(.coderInvalidValue) }
        var state = snapshotState
        let cards = CoachReviewCardStore()
        cards.install(from: state)
        let card = CoachReviewCard(expression: text, quote: "", note: "", updatedAt: now)
        cards.upsert(card, scheduleImmediately: true, now: now)
        state.reviewCards = cards.reviewCards
        state.removedReviewCards = cards.removedReviewCards
        var session: CoachPracticeSession?
        if let scene {
            let cleanScene = scene.trimmingCharacters(in: .whitespacesAndNewlines)
            let practice = PracticeProfile(language: "en", level: profile.level, scene: cleanScene)
            guard !cleanScene.isEmpty, cleanScene == practice.trimmedScene,
                  let target = cards.reviewCards.first(where: { $0.dedupeKey == card.dedupeKey }) else {
                throw CocoaError(.coderInvalidValue)
            }
            let sessions = CoachFreeSessionStore()
            sessions.install(from: state)
            session = sessions.createSession(profile: practice, mode: .turnBased, dueCards: [target],
                initialTutorGreeting: CoachTutorPrompts.defaultOpeningGreeting(for: practice), now: now)
            state.freePracticeSessions = sessions.freePracticeSessions
        }
        try commit(state)
        return session
    }

    // Realtime practice accepts the first 200 characters of each target expression.
    static let materialLimit = 200

    func dueReviewCards(forLanguage language: String? = nil, limit: Int = 2, now: Date = .now) -> [CoachReviewCard] {
        reviewCardsStore.dueCards(forLanguage: language, limit: limit, now: now)
    }

    func upsertReviewCard(_ card: CoachReviewCard, scheduleImmediately: Bool = false, now: Date = .now) {
        saveIfChanged(reviewCardsStore.upsert(card, scheduleImmediately: scheduleImmediately, now: now))
    }

    func promoteChunkToReviewCard(_ chunk: EnglishLessonChunk, now: Date = .now) {
        saveIfChanged(reviewCardsStore.promoteChunk(chunk, sourceSessionID: activeLesson?.id, now: now))
    }

    func setReviewCardScheduled(_ scheduled: Bool, cardID: UUID, now: Date = .now) {
        saveIfChanged(reviewCardsStore.setScheduled(scheduled, cardID: cardID, now: now))
    }

    func rateReviewCard(
        cardID: UUID,
        recalled: Bool,
        inSessionID sessionID: UUID? = nil,
        now: Date = .now,
        calendar: Calendar = .current
    ) {
        guard reviewCardsStore.reviewCards.contains(where: { $0.id == cardID }) else { return }
        if let sessionID,
           let sIdx = freeSessions.freePracticeSessions.firstIndex(where: { $0.id == sessionID }),
           let tIdx = freeSessions.freePracticeSessions[sIdx].targets.firstIndex(where: { $0.id == cardID }) {
            guard freeSessions.freePracticeSessions[sIdx].targets[tIdx].recalled == nil else { return }
            freeSessions.freePracticeSessions[sIdx].targets[tIdx].recalled = recalled
            freeSessions.freePracticeSessions[sIdx].updatedAt = now
        }
        _ = reviewCardsStore.rate(cardID: cardID, recalled: recalled, now: now, calendar: calendar)
        save()
    }

    func removeReviewCard(id: UUID, now: Date = .now) {
        saveIfChanged(reviewCardsStore.remove(id: id, now: now))
    }

    // MARK: - Journal Finalization & Backup Integration

    func finalizeLessonToJournal(tutorSummary: String, updatedTutorNotes: String?, now: Date = Date()) throws {
        var state = snapshotState
        guard CoachLessonStore.applyFinalizeLessonToJournal(
            tutorSummary: tutorSummary,
            updatedTutorNotes: updatedTutorNotes,
            now: now,
            to: &state
        ) else {
            return
        }
        try commit(state)
    }

    func updateTutorNotes(_ notes: String) {
        memoryStore.updateTutorNotes(notes)
        save()
    }

    func snapshotForBackup() throws -> CoachPersistedState? {
        if let loadFailure { throw loadFailure }
        let state = snapshotState
        return state.hasBackupContent ? state : nil
    }

    func mergeImported(_ incoming: CoachPersistedState) throws {
        if let loadFailure { throw loadFailure }
        let previous = snapshotState
        let merged = CoachStateMerger.merge(local: previous, incoming: incoming)
        try commit(merged)
    }
}
