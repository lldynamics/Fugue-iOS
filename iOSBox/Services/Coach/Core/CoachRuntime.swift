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
    var removedReviewCards: [String: Date]? { reviewCardsStore.removedReviewCards }
    var freePracticeSessions: [CoachPracticeSession] { freeSessions.freePracticeSessions }
    var deletedFreeSessionIDs: [String: Date]? { freeSessions.deletedFreeSessionIDs }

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

    func reload() {
        guard let fileURL else { return }
        memoryStore.suppressAutosave = true
        defer { memoryStore.suppressAutosave = false }
        do {
            var state = try CoachHistoryWriter.readHistory(from: fileURL)
            CoachStateMerger.reconcileLearningFacts(in: &state)
            install(state)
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

    internal func install(_ state: CoachPersistedState) {
        let wasSuppressed = memoryStore.suppressAutosave
        memoryStore.suppressAutosave = true
        defer { memoryStore.suppressAutosave = wasSuppressed }
        memoryStore.install(from: state)
        lessons.install(from: state)
        reviewCardsStore.install(from: state)
        freeSessions.install(from: state)
    }

    func save() {
        try? persist(snapshotState)
    }

    private func persist(_ state: CoachPersistedState) throws {
        if let loadFailure { throw loadFailure }
        do {
            guard let fileURL else { return }
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try CoachHistoryWriter.writeHistory(state, to: fileURL)
            storageError = nil
            if fileURL == Self.defaultFileURL() {
                cloudSync.markLocalDataChanged()
            }
        } catch {
            storageError = error.localizedDescription
            throw error
        }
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
        memoryStore.suppressAutosave = true
        memoryStore.profile = updatedProfile
        memoryStore.hasCompletedOnboarding = true
        memoryStore.suppressAutosave = false
        save()
    }

    func setActiveLesson(_ lesson: EnglishDailyLesson) throws {
        var state = snapshotState
        CoachLessonStore.applyActiveLesson(lesson, to: &state)
        try persist(state)
        install(state)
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
        if lessons.recordShadowingEvaluation(drillID: drillID, evaluation: evaluation, memoryStore: memoryStore) {
            save()
        }
    }

    func setShadowingCoachFeedback(drillID: UUID, feedback: String) {
        if lessons.setShadowingCoachFeedback(drillID: drillID, feedback: feedback) {
            save()
        }
    }

    func recordWeakWord(_ word: String, heardAs: String? = nil) {
        memoryStore.recordWeakWord(word, heardAs: heardAs)
    }

    func removeWeakWord(id: UUID) {
        if memoryStore.removeWeakWord(id: id) {
            save()
        }
    }

    func removeGrammarBlindspot(id: UUID) {
        if memoryStore.removeGrammarBlindspot(id: id) {
            save()
        }
    }

    func recordGrammarBlindspot(pattern: String, userExample: String, nativeFix: String) {
        memoryStore.recordGrammarBlindspot(pattern: pattern, userExample: userExample, nativeFix: nativeFix)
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
        try persist(state)
        install(state)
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
        if lessons.syncRealtimeLines(lines, ending: ending, memoryStore: memoryStore) {
            save()
        }
    }

    func applyTurnAnnotationsToActiveLesson(_ annotations: [RoleplayTurnAnnotation]) {
        if lessons.applyTurnAnnotations(annotations, memoryStore: memoryStore) {
            save()
        }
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
        if freeSessions.syncRealtimeLines(
            sessionID: sessionID,
            lines: lines,
            addedCallSeconds: addedCallSeconds,
            incomplete: incomplete,
            tapToTalk: tapToTalk,
            ending: ending,
            now: now
        ) {
            save()
        }
    }

    func ensureOpeningGreetingForFreeSession(sessionID: UUID, greeting: String, now: Date = Date()) {
        if freeSessions.ensureOpeningGreeting(sessionID: sessionID, greeting: greeting, now: now) {
            save()
        }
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
        let changed = freeSessions.applyReview(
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
        )
        if changed {
            save()
        }
    }

    func finishPausedFreeSession(sessionID: UUID, now: Date = Date()) {
        if freeSessions.finishPaused(sessionID: sessionID, now: now) {
            save()
        }
    }

    func deleteFreePracticeSession(id: UUID, now: Date = Date()) {
        freeSessions.deleteSession(id: id, now: now)
        save()
    }

    // MARK: - Cross-Provider Language-Scoped SRS Review Pool

    func dueReviewCards(forLanguage language: String? = nil, limit: Int = 2, now: Date = .now) -> [CoachReviewCard] {
        reviewCardsStore.dueCards(forLanguage: language, limit: limit, now: now)
    }

    func upsertReviewCard(_ card: CoachReviewCard, scheduleImmediately: Bool = false, now: Date = .now) {
        if reviewCardsStore.upsert(card, scheduleImmediately: scheduleImmediately, now: now) {
            save()
        }
    }

    func promoteChunkToReviewCard(_ chunk: EnglishLessonChunk, now: Date = .now) {
        if reviewCardsStore.promoteChunk(chunk, sourceSessionID: activeLesson?.id, now: now) {
            save()
        }
    }

    func setReviewCardScheduled(_ scheduled: Bool, cardID: UUID, now: Date = .now) {
        if reviewCardsStore.setScheduled(scheduled, cardID: cardID, now: now) {
            save()
        }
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
        if reviewCardsStore.remove(id: id, now: now) {
            save()
        }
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
        try persist(state)
        install(state)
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
        try persist(merged)
        install(merged)
    }
}
