import Foundation
import FugueCore
import FugueLLM
import Observation
import SwiftData

@MainActor
@Observable
final class EnglishCoachStore {
    static let shared: EnglishCoachStore = {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-ui-test-learning-journal")
            || ProcessInfo.processInfo.arguments.contains("-ui-test-voice-practice") {
            let fixture = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            if ProcessInfo.processInfo.arguments.contains("-ui-test-unreadable-journal") {
                try? Data("incomplete".utf8).write(to: fixture)
            }
            return EnglishCoachStore(fileURL: fixture)
        }
        #endif
        return EnglishCoachStore()
    }()

    struct PersistedState: Codable {
        var hasCompletedOnboarding: Bool = false
        var profile: EnglishLearnerProfile = EnglishLearnerProfile()
        var memory: EnglishLearnerMemory = EnglishLearnerMemory()
        var activeLesson: EnglishDailyLesson? = nil
        var pausedLessons: [EnglishDailyLesson] = []
        var recentTopicTitles: [String] = []
        var journalEntries: [EnglishStudyLogEntry] = []
        var reviewCards: [CoachReviewCard] = []
        var removedReviewCards: [String: Date]? = nil
        var freePracticeSessions: [CoachPracticeSession] = []
        var deletedFreeSessionIDs: [String: Date]? = nil

        enum CodingKeys: String, CodingKey {
            case hasCompletedOnboarding, profile, memory, activeLesson, pausedLessons, recentTopicTitles, journalEntries
            case reviewCards, removedReviewCards, freePracticeSessions, deletedFreeSessionIDs, syncDates
        }

        // Keep the original ISO-8601 fields readable by earlier clients. The extra values retain
        // subsecond ordering between an update and a deletion after saving or syncing.
        private struct SyncDates: Codable {
            var cardUpdates: [TimeInterval]
            var sessionUpdates: [TimeInterval]
            var cardDeletions: [String: TimeInterval]?
            var sessionDeletions: [String: TimeInterval]?

            init(_ state: PersistedState) {
                cardUpdates = state.reviewCards.map(\.updatedAt.timeIntervalSinceReferenceDate)
                sessionUpdates = state.freePracticeSessions.map(\.updatedAt.timeIntervalSinceReferenceDate)
                cardDeletions = state.removedReviewCards?.mapValues(\.timeIntervalSinceReferenceDate)
                sessionDeletions = state.deletedFreeSessionIDs?.mapValues(\.timeIntervalSinceReferenceDate)
            }

            private func restored(_ original: Date, _ timestamp: TimeInterval) -> Date {
                guard timestamp.isFinite, abs(timestamp - original.timeIntervalSinceReferenceDate) < 1 else { return original }
                return Date(timeIntervalSinceReferenceDate: timestamp)
            }

            private func restore(_ markers: inout [String: Date]?, from timestamps: [String: TimeInterval]?) {
                for (key, timestamp) in timestamps ?? [:] {
                    if let original = markers?[key] { markers?[key] = restored(original, timestamp) }
                }
            }

            func restore(in state: inout PersistedState) {
                if state.reviewCards.count == cardUpdates.count {
                    for index in cardUpdates.indices {
                        state.reviewCards[index].updatedAt = restored(state.reviewCards[index].updatedAt, cardUpdates[index])
                    }
                }
                if state.freePracticeSessions.count == sessionUpdates.count {
                    for index in sessionUpdates.indices {
                        state.freePracticeSessions[index].updatedAt = restored(state.freePracticeSessions[index].updatedAt, sessionUpdates[index])
                    }
                }
                restore(&state.removedReviewCards, from: cardDeletions)
                restore(&state.deletedFreeSessionIDs, from: sessionDeletions)
            }
        }

        init(
            hasCompletedOnboarding: Bool = false,
            profile: EnglishLearnerProfile = EnglishLearnerProfile(),
            memory: EnglishLearnerMemory = EnglishLearnerMemory(),
            activeLesson: EnglishDailyLesson? = nil,
            pausedLessons: [EnglishDailyLesson] = [],
            recentTopicTitles: [String] = [],
            journalEntries: [EnglishStudyLogEntry] = [],
            reviewCards: [CoachReviewCard] = [],
            removedReviewCards: [String: Date]? = nil,
            freePracticeSessions: [CoachPracticeSession] = [],
            deletedFreeSessionIDs: [String: Date]? = nil
        ) {
            self.hasCompletedOnboarding = hasCompletedOnboarding
            self.profile = profile
            self.memory = memory
            self.activeLesson = activeLesson
            self.pausedLessons = pausedLessons
            self.recentTopicTitles = recentTopicTitles
            self.journalEntries = journalEntries
            self.reviewCards = reviewCards
            self.removedReviewCards = removedReviewCards
            self.freePracticeSessions = freePracticeSessions
            self.deletedFreeSessionIDs = deletedFreeSessionIDs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false
            profile = try c.decodeIfPresent(EnglishLearnerProfile.self, forKey: .profile) ?? EnglishLearnerProfile()
            memory = try c.decodeIfPresent(EnglishLearnerMemory.self, forKey: .memory) ?? EnglishLearnerMemory()
            activeLesson = try c.decodeIfPresent(EnglishDailyLesson.self, forKey: .activeLesson)
            pausedLessons = try c.decodeIfPresent([EnglishDailyLesson].self, forKey: .pausedLessons) ?? []
            recentTopicTitles = try c.decodeIfPresent([String].self, forKey: .recentTopicTitles) ?? []
            journalEntries = try c.decodeIfPresent([EnglishStudyLogEntry].self, forKey: .journalEntries) ?? []
            reviewCards = try c.decodeIfPresent([CoachReviewCard].self, forKey: .reviewCards) ?? []
            removedReviewCards = try c.decodeIfPresent([String: Date].self, forKey: .removedReviewCards)
            freePracticeSessions = try c.decodeIfPresent([CoachPracticeSession].self, forKey: .freePracticeSessions) ?? []
            deletedFreeSessionIDs = try c.decodeIfPresent([String: Date].self, forKey: .deletedFreeSessionIDs)
            try c.decodeIfPresent(SyncDates.self, forKey: .syncDates)?.restore(in: &self)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try encodeMetadata(into: &c)
            try c.encode(pausedLessons, forKey: .pausedLessons)
            try c.encode(journalEntries, forKey: .journalEntries)
            try c.encode(reviewCards, forKey: .reviewCards)
            try c.encode(freePracticeSessions, forKey: .freePracticeSessions)
        }

        func encodeMetadata(into c: inout KeyedEncodingContainer<CodingKeys>) throws {
            try c.encode(hasCompletedOnboarding, forKey: .hasCompletedOnboarding)
            try c.encode(profile, forKey: .profile)
            try c.encode(memory, forKey: .memory)
            try c.encodeIfPresent(activeLesson, forKey: .activeLesson)
            try c.encode(recentTopicTitles, forKey: .recentTopicTitles)
            try c.encodeIfPresent(removedReviewCards, forKey: .removedReviewCards)
            try c.encodeIfPresent(deletedFreeSessionIDs, forKey: .deletedFreeSessionIDs)
            if !reviewCards.isEmpty || !freePracticeSessions.isEmpty || removedReviewCards?.isEmpty == false || deletedFreeSessionIDs?.isEmpty == false {
                try c.encode(SyncDates(self), forKey: .syncDates)
            }
        }
    }

    private(set) var hasCompletedOnboarding: Bool = false
    var profile: EnglishLearnerProfile = EnglishLearnerProfile() {
        didSet {
            if !suppressAutosave {
                save()
            }
        }
    }
    private(set) var memory: EnglishLearnerMemory = EnglishLearnerMemory()
    private(set) var activeLesson: EnglishDailyLesson? = nil
    private(set) var pausedLessons: [EnglishDailyLesson] = []
    private(set) var recentTopicTitles: [String] = []
    private(set) var journalEntries: [EnglishStudyLogEntry] = []
    private(set) var reviewCards: [CoachReviewCard] = []
    private(set) var removedReviewCards: [String: Date]? = nil
    private(set) var freePracticeSessions: [CoachPracticeSession] = []
    private(set) var deletedFreeSessionIDs: [String: Date]? = nil
    private(set) var storageError: String?
    private(set) var loadFailure: Error?
    var unreadableFileURL: URL? { loadFailure == nil ? nil : fileURL }

    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private var suppressAutosave = false
    @ObservationIgnored private var didAbsorbLegacySessions = false

    init(fileURL: URL? = EnglishCoachStore.defaultFileURL()) {
        self.fileURL = fileURL
        reload()
    }

    nonisolated static func defaultFileURL() -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("english-coach-store.json")
    }

    nonisolated static func todayDateKey(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: now)
    }

    var currentStreakDays: Int {
        var uniqueDates = Set(journalEntries.map(\.dateKey))
        for session in freePracticeSessions where !session.isResumable && session.learnerTurnCount > 0 {
            uniqueDates.insert(Self.todayDateKey(now: session.createdAt))
        }
        guard !uniqueDates.isEmpty else { return 0 }
        let cal = Calendar(identifier: .gregorian)
        let formatter = DateFormatter()
        formatter.calendar = cal
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"

        var cursor = Date()
        let todayKey = formatter.string(from: cursor)
        if !uniqueDates.contains(todayKey) {
            guard let yesterday = cal.date(byAdding: .day, value: -1, to: cursor),
                  uniqueDates.contains(formatter.string(from: yesterday)) else {
                return 0
            }
            cursor = yesterday
        }

        var streak = 0
        while uniqueDates.contains(formatter.string(from: cursor)) {
            streak += 1
            guard let prev = cal.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = prev
        }
        return streak
    }

    var nextDayNumber: Int {
        max(1, journalEntries.count + 1)
    }

    private static func normalized(_ profile: EnglishLearnerProfile) -> EnglishLearnerProfile {
        var result = profile
        result.difficultyAdjustment = min(2, max(-2, profile.difficultyAdjustment))
        return result
    }

    func reload() {
        guard let fileURL else { return }
        suppressAutosave = true
        defer { suppressAutosave = false }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let state = try decoder.decode(PersistedState.self, from: data)
            install(state)
            reconcileLearningFacts()
            self.loadFailure = nil
            self.storageError = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            self.loadFailure = nil
            self.storageError = nil
        } catch {
            self.loadFailure = error
            self.storageError = error.localizedDescription
        }
    }

    private func install(_ state: PersistedState) {
        hasCompletedOnboarding = state.hasCompletedOnboarding
        profile = Self.normalized(state.profile)
        memory = state.memory
        activeLesson = state.activeLesson
        pausedLessons = state.pausedLessons
        recentTopicTitles = state.recentTopicTitles
        journalEntries = state.journalEntries
        reviewCards = state.reviewCards
        removedReviewCards = state.removedReviewCards
        freePracticeSessions = state.freePracticeSessions
        deletedFreeSessionIDs = state.deletedFreeSessionIDs
    }

    private var persistedState: PersistedState {
        PersistedState(
            hasCompletedOnboarding: hasCompletedOnboarding,
            profile: profile,
            memory: memory,
            activeLesson: activeLesson,
            pausedLessons: pausedLessons,
            recentTopicTitles: recentTopicTitles,
            journalEntries: journalEntries,
            reviewCards: reviewCards,
            removedReviewCards: removedReviewCards,
            freePracticeSessions: freePracticeSessions,
            deletedFreeSessionIDs: deletedFreeSessionIDs
        )
    }

    func save() {
        try? persist(persistedState)
    }

    private func persist(_ state: PersistedState) throws {
        if let loadFailure { throw loadFailure }
        do {
            guard let fileURL else { return }
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try state.writeHistory(to: fileURL)
            storageError = nil
            if fileURL == Self.defaultFileURL() {
                WebDAVAutoSyncCoordinator.shared.markLocalDataChanged()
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
            try persist(PersistedState())
        } catch {
            loadFailure = failure
            throw error
        }
        reload()
    }

    func completeOnboarding(with updatedProfile: EnglishLearnerProfile) {
        guard loadFailure == nil else { return }
        suppressAutosave = true
        self.profile = updatedProfile
        self.hasCompletedOnboarding = true
        suppressAutosave = false
        save()
    }

    func setActiveLesson(_ lesson: EnglishDailyLesson) throws {
        var state = persistedState
        var seeded = lesson
        if let index = state.pausedLessons.firstIndex(where: { $0.id == seeded.id }) {
            seeded.mergeLesson(state.pausedLessons.remove(at: index))
        }
        if let previous = state.activeLesson {
            if previous.id == seeded.id {
                seeded.mergeLesson(previous)
            } else if previous.hasUnfinishedPractice {
                state.pausedLessons.insert(previous, at: 0)
            }
        }
        if seeded.roleplayTurns.isEmpty && !seeded.tutorGreeting.isEmpty {
            seeded.roleplayTurns = [
                EnglishRoleplayTurn(
                    speaker: .tutor,
                    text: seeded.tutorGreeting,
                    hintZh: seeded.roleplayMission
                )
            ]
        }
        Self.reconcile(&seeded, journal: &state.journalEntries, memory: &state.memory)
        state.activeLesson = seeded
        if !state.recentTopicTitles.contains(seeded.title) {
            state.recentTopicTitles.insert(seeded.title, at: 0)
            state.recentTopicTitles = Array(state.recentTopicTitles.prefix(20))
        }
        try persist(state)
        activeLesson = seeded
        pausedLessons = state.pausedLessons
        memory = state.memory
        journalEntries = state.journalEntries
        recentTopicTitles = state.recentTopicTitles
    }

    @discardableResult
    func loadSampleStarterLesson() -> Bool {
        let sample = EnglishDailyLesson(
            dateKey: Self.todayDateKey(),
            dayNumber: nextDayNumber,
            title: "Syncing Project Delays Gracefully",
            scenarioBrief: String(localized: "在跨国团队站会中，礼貌且专业地同步一项接口联调延期，并给出明确的兜底时间表。"),
            tutorGreeting: "Hey! Quick standup check-in — how is the API integration coming along for Friday's release?",
            roleplayMission: String(localized: "向 PM 说明联调遇到了一点阻碍，自然用出至少 2 个今日地道短语，并承诺明晚前跟进结果。"),
            chunks: [
                EnglishLessonChunk(
                    phrase: "hit a slight snag",
                    phonetic: "/hɪt ə slaɪt snæɡ/",
                    meaningZh: String(localized: "遇到一点小波折 / 卡壳"),
                    usageTip: String(localized: "比 problem / trouble 更轻松得体，适合职场汇报可控的小阻碍。"),
                    chinglishTrap: String(localized: "避免生硬直译成 meet a small trouble"),
                    nativeExample: "We hit a slight snag with the auth token refresh.",
                    exampleZh: String(localized: "我们在鉴权令牌刷新上遇到了一点小波折。")
                ),
                EnglishLessonChunk(
                    phrase: "follow up on",
                    phonetic: "/ˈfɑːloʊ ʌp ɑːn/",
                    meaningZh: String(localized: "继续跟进落实某事"),
                    usageTip: String(localized: "后接具体事项，不要漏掉介词 on。"),
                    chinglishTrap: String(localized: "切忌说成 follow this thing"),
                    nativeExample: "I'll follow up on the edge cases by tomorrow evening.",
                    exampleZh: String(localized: "明晚前我会把边界情况跟进到位。")
                ),
                EnglishLessonChunk(
                    phrase: "keep you posted",
                    phonetic: "/kiːp ju ˈpoʊstɪd/",
                    meaningZh: String(localized: "随时向你同步最新进展"),
                    usageTip: String(localized: "高频地道收尾句，比 tell you news 自然得多。"),
                    chinglishTrap: String(localized: "不要说成 let you know new information"),
                    nativeExample: "Let me run one more test and keep you posted.",
                    exampleZh: String(localized: "我再跑一轮测试，随时跟你同步进展。")
                )
            ],
            drills: [
                EnglishShadowingDrill(
                    sentence: "We hit a slight snag with the payment gateway.",
                    translationZh: String(localized: "我们在支付网关上遇到了一点小波折。"),
                    focusTip: String(localized: "注意 hit a (/hɪt‿ə/) 连读，slight 尾音 /t/ 轻触不重读。")
                ),
                EnglishShadowingDrill(
                    sentence: "Nothing major, just an unexpected timeout issue.",
                    translationZh: String(localized: "不是大问题，只是一个意外的超时异常。"),
                    focusTip: String(localized: "just an (/dʒʌst‿ən/) 顺滑连读，重音落在 unexpected。")
                ),
                EnglishShadowingDrill(
                    sentence: "I'll follow up on the fix and keep you posted.",
                    translationZh: String(localized: "我会跟进修复进展，并随时向你同步。"),
                    focusTip: String(localized: "follow up on 三词连贯过渡，keep you 中 /p/ 与 /j/ 自然衔接。")
                )
            ]
        )
        do {
            try setActiveLesson(sample)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Shadowing Updates & Weak Word Memory

    func recordShadowingEvaluation(
        drillID: UUID,
        evaluation: ShadowingEvaluationSummary
    ) {
        guard var lesson = activeLesson,
              let idx = lesson.drills.firstIndex(where: { $0.id == drillID }) else { return }
        let previousBest = lesson.drills[idx].bestScore ?? 0
        lesson.drills[idx].bestScore = max(previousBest, evaluation.score)
        lesson.drills[idx].lastScore = evaluation.score
        lesson.drills[idx].lastAttemptAt = Date()
        lesson.drills[idx].lastSpokenTranscript = evaluation.spokenTranscript
        lesson.drills[idx].lastEvaluationTokens = evaluation.tokens
        activeLesson = lesson
        reconcileActiveLesson()

        if !evaluation.spokenTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            for token in evaluation.tokens where token.state == .missed {
                let cleaned = EnglishShadowingEvaluator.cleanToken(token.expectedWord)
                guard cleaned.count >= 2 else { continue }
                recordWeakWord(cleaned, heardAs: token.heardWord)
            }
        }
        save()
    }

    func setShadowingCoachFeedback(drillID: UUID, feedback: String) {
        guard var lesson = activeLesson,
              let idx = lesson.drills.firstIndex(where: { $0.id == drillID }) else { return }
        lesson.drills[idx].aiCoachFeedback = feedback
        activeLesson = lesson
        save()
    }

    func recordWeakWord(_ word: String, heardAs: String? = nil) {
        let lower = word.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return }
        let cleanHeard = heardAs?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let idx = memory.weakWords.firstIndex(where: { $0.word.lowercased() == lower }) {
            memory.weakWords[idx].missCount = min(Int.max - 1, max(0, memory.weakWords[idx].missCount)) + 1
            memory.weakWords[idx].lastMissedAt = Date()
            if let cleanHeard, !cleanHeard.isEmpty, !memory.weakWords[idx].heardAs.contains(cleanHeard) {
                memory.weakWords[idx].heardAs.insert(cleanHeard, at: 0)
                memory.weakWords[idx].heardAs = Array(memory.weakWords[idx].heardAs.prefix(4))
            }
        } else {
            memory.weakWords.insert(
                EnglishWeakWordItem(
                    word: lower,
                    heardAs: (cleanHeard?.isEmpty == false) ? [cleanHeard!] : [],
                    missCount: 1,
                    lastMissedAt: Date()
                ),
                at: 0
            )
            if memory.weakWords.count > 50 {
                memory.weakWords = Array(memory.weakWords.prefix(50))
            }
        }
    }

    func removeWeakWord(id: UUID) {
        guard let word = memory.weakWords.first(where: { $0.id == id })?.word.lowercased() else { return }
        if memory.removedWeakWords == nil { memory.removedWeakWords = [:] }
        memory.removedWeakWords?[word] = Date()
        memory.weakWords.removeAll { $0.id == id }
        save()
    }

    func removeGrammarBlindspot(id: UUID) {
        guard let pattern = memory.grammarBlindspots.first(where: { $0.id == id })?.pattern.lowercased() else { return }
        if memory.removedPatterns == nil { memory.removedPatterns = [:] }
        memory.removedPatterns?[pattern] = Date()
        memory.grammarBlindspots.removeAll { $0.id == id }
        save()
    }

    // MARK: - Roleplay Turn & Dual-Mode Sync (Active English Lesson)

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
            turn.usedTargetPhrases = Self.matchedTargets(in: text, targets: targets)
            turns.append(turn)
        }
        return turn
    }

    func finishTurnBasedReply(sessionID: UUID, turnID: UUID, exchange: RoleplayExchangeResponse, now: Date = Date()) throws {
        try updateTurnBasedSession(sessionID, now: now, exchange: exchange) { turns, _ in
            guard let i = turns.indices.last, turns[i].id == turnID, turns[i].awaitingTutorReply == true else {
                throw AppCompliance.RequestChanged()
            }
            turns[i].awaitingTutorReply = false
            turns[i].grammarCorrection = exchange.grammarCorrection.flatMap { $0.isEmpty ? nil : $0 }
            turns[i].nativeRecast = exchange.nativeRecast.flatMap { $0.isEmpty ? nil : $0 }
            turns[i].blindspotPattern = exchange.blindspotPattern.flatMap { $0.isEmpty ? nil : $0 }
            turns.append(EnglishRoleplayTurn(speaker: .tutor, text: exchange.tutorReply,
                                             hintZh: exchange.tutorHintZh.flatMap { $0.isEmpty ? nil : $0 },
                                             createdAt: max(now, turns[i].createdAt.addingTimeInterval(0.01))))
        }
    }

    private func updateTurnBasedSession(_ id: UUID, now: Date, exchange: RoleplayExchangeResponse? = nil,
                                        update: (inout [EnglishRoleplayTurn], [String]) throws -> Void) throws {
        var state = persistedState
        let learnerText: String?
        let english: Bool
        if var lesson = state.activeLesson, lesson.id == id {
            learnerText = lesson.roleplayTurns.last?.text
            english = true
            try update(&lesson.roleplayTurns, lesson.chunks.map(\.phrase))
            Self.reconcile(&lesson, journal: &state.journalEntries, memory: &state.memory)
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
            Self.recordGrammarBlindspot(pattern: pattern, userExample: learnerText, nativeFix: recast, in: &state.memory)
        }
        try persist(state)
        activeLesson = state.activeLesson
        journalEntries = state.journalEntries
        memory = state.memory
        freePracticeSessions = state.freePracticeSessions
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
        appendTurnBasedExchangeToFreeSession(sessionID: id, learnerText: learnerText, grammarCorrection: grammarCorrection,
            nativeRecast: nativeRecast, blindspotPattern: blindspotPattern, tutorReply: tutorReply, tutorHintZh: tutorHintZh)
    }

    /// Synchronizes finalized or interrupted lines from a Realtime call directly into the active English daily lesson.
    func syncRealtimeLinesToActiveLesson(_ lines: [LiveVoiceSession.Line], ending: Bool = false) {
        guard var lesson = activeLesson else { return }
        let targets = lesson.chunks.map(\.phrase)
        let eligible = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ($0.isFinal || $0.interrupted || ending) }
        guard !eligible.isEmpty else { return }

        var byID = Dictionary(lesson.roleplayTurns.indices.map { (lesson.roleplayTurns[$0].id, $0) }, uniquingKeysWith: min)
        for line in eligible {
            let cleanText = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let speaker: EnglishRoleplayTurn.Speaker = line.role == .user ? .learner : .tutor
            let detected = speaker == .learner ? EnglishLessonPractice.phrases(in: cleanText, from: targets) : []
            if let idx = byID[line.id] {
                lesson.roleplayTurns[idx].text = cleanText
                lesson.roleplayTurns[idx].usedTargetPhrases = detected
                lesson.roleplayTurns[idx].interrupted = line.interrupted ? true : nil
            } else {
                byID[line.id] = lesson.roleplayTurns.count
                lesson.roleplayTurns.append(
                    EnglishRoleplayTurn(
                        id: line.id,
                        speaker: speaker,
                        text: cleanText,
                        usedTargetPhrases: detected,
                        interrupted: line.interrupted ? true : nil,
                        createdAt: line.startedAt
                    )
                )
            }
        }
        // Keep turns stably ordered chronologically so late-arriving user Whisper transcriptions
        // never appear below the tutor's reply to them.
        lesson.roleplayTurns = lesson.roleplayTurns.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.createdAt != rhs.element.createdAt {
                    return lhs.element.createdAt < rhs.element.createdAt
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        guard lesson != activeLesson else { return }
        activeLesson = lesson
        reconcileActiveLesson()
        save()
    }

    func applyTurnAnnotationsToActiveLesson(_ annotations: [RoleplayTurnAnnotation]) {
        guard var lesson = activeLesson, !annotations.isEmpty else { return }
        let map = Dictionary(annotations.map { ($0.turnID, $0) }, uniquingKeysWith: { first, _ in first })
        for idx in lesson.roleplayTurns.indices where lesson.roleplayTurns[idx].speaker == .learner {
            guard let note = map[lesson.roleplayTurns[idx].id] else { continue }
            if let corr = note.grammarCorrection, !corr.isEmpty {
                lesson.roleplayTurns[idx].grammarCorrection = corr
            }
            if let recast = note.nativeRecast, !recast.isEmpty {
                lesson.roleplayTurns[idx].nativeRecast = recast
            }
            if let pattern = note.blindspotPattern, !pattern.isEmpty {
                lesson.roleplayTurns[idx].blindspotPattern = pattern
                if let recast = note.nativeRecast, !recast.isEmpty {
                    recordGrammarBlindspot(
                        pattern: pattern,
                        userExample: lesson.roleplayTurns[idx].text,
                        nativeFix: recast
                    )
                }
            }
        }
        activeLesson = lesson
        reconcileActiveLesson()
        save()
    }

    func recordGrammarBlindspot(pattern: String, userExample: String, nativeFix: String) {
        Self.recordGrammarBlindspot(pattern: pattern, userExample: userExample, nativeFix: nativeFix, in: &memory)
    }

    private static func recordGrammarBlindspot(pattern: String, userExample: String, nativeFix: String,
                                              in memory: inout EnglishLearnerMemory) {
        let normalized = pattern.lowercased()
        if let idx = memory.grammarBlindspots.firstIndex(where: { $0.pattern.lowercased() == normalized }) {
            memory.grammarBlindspots[idx].occurrences = min(Int.max - 1, max(0, memory.grammarBlindspots[idx].occurrences)) + 1
            memory.grammarBlindspots[idx].userExample = String(userExample.prefix(200))
            memory.grammarBlindspots[idx].nativeFix = String(nativeFix.prefix(200))
            memory.grammarBlindspots[idx].updatedAt = Date()
        } else {
            memory.grammarBlindspots.insert(
                EnglishGrammarBlindspot(
                    pattern: String(pattern.prefix(80)),
                    userExample: String(userExample.prefix(200)),
                    nativeFix: String(nativeFix.prefix(200))
                ),
                at: 0
            )
            if memory.grammarBlindspots.count > 40 {
                memory.grammarBlindspots = Array(memory.grammarBlindspots.prefix(40))
            }
        }
    }

    // MARK: - Multi-Language Free Scenario Practice Sessions

    var resumableFreeSession: CoachPracticeSession? {
        freePracticeSessions
            .filter { $0.isResumable && ($0.learnerTurnCount > 0 || !$0.turns.isEmpty) }
            .max { $0.updatedAt < $1.updatedAt }
    }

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
        let outcomes = due.map { CoachPracticeTargetOutcome(id: $0.id, expression: $0.expression, recalled: nil) }
        var initialTurns: [EnglishRoleplayTurn] = []
        if let greeting = initialTutorGreeting?.trimmingCharacters(in: .whitespacesAndNewlines), !greeting.isEmpty {
            initialTurns.append(EnglishRoleplayTurn(speaker: .tutor, text: greeting, createdAt: now))
        }
        let session = CoachPracticeSession(
            profile: profile,
            lastMode: mode,
            turns: initialTurns,
            targets: outcomes,
            isResumable: true,
            preferredProviderID: preferredProviderID,
            preferredRealtimeModelID: preferredRealtimeModelID,
            createdAt: now,
            updatedAt: now
        )
        freePracticeSessions.insert(session, at: 0)
        sortFreeSessions()
        save()
        return session
    }

    func freeSession(id: UUID) -> CoachPracticeSession? {
        freePracticeSessions.first { $0.id == id }
    }

    func syncRealtimeLinesToFreeSession(
        sessionID: UUID,
        lines: [LiveVoiceSession.Line],
        addedCallSeconds: Double = 0,
        incomplete: Bool = false,
        tapToTalk: Bool? = nil,
        ending: Bool = false,
        now: Date = Date()
    ) {
        guard let sIdx = freePracticeSessions.firstIndex(where: { $0.id == sessionID }) else { return }
        var session = freePracticeSessions[sIdx]
        session.lastMode = .realtime
        if let tapToTalk { session.profile.tapToTalk = tapToTalk }
        if incomplete { session.incompleteTranscript = true }
        if addedCallSeconds > 0 {
            session.callSeconds = max(session.callSeconds, addedCallSeconds)
        }

        let targetStrings = session.targets.map(\.expression)
        let eligible = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ($0.isFinal || $0.interrupted || ending) }
        var byID = Dictionary(session.turns.indices.map { (session.turns[$0].id, $0) }, uniquingKeysWith: min)

        for line in eligible {
            let clean = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let speaker: EnglishRoleplayTurn.Speaker = line.role == .user ? .learner : .tutor
            let matched = speaker == .learner ? Self.matchedTargets(in: clean, targets: targetStrings) : []
            if let idx = byID[line.id] {
                session.turns[idx].text = clean
                session.turns[idx].usedTargetPhrases = matched
                session.turns[idx].interrupted = line.interrupted ? true : nil
            } else {
                byID[line.id] = session.turns.count
                session.turns.append(
                    EnglishRoleplayTurn(
                        id: line.id,
                        speaker: speaker,
                        text: clean,
                        usedTargetPhrases: matched,
                        interrupted: line.interrupted ? true : nil,
                        createdAt: line.startedAt
                    )
                )
            }
        }
        session.turns = session.turns.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.createdAt != rhs.element.createdAt {
                    return lhs.element.createdAt < rhs.element.createdAt
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        guard session != freePracticeSessions[sIdx] else { return }
        session.updatedAt = now
        freePracticeSessions[sIdx] = session
        save()
    }

    func ensureOpeningGreetingForFreeSession(sessionID: UUID, greeting: String, now: Date = Date()) {
        guard let sIdx = freePracticeSessions.firstIndex(where: { $0.id == sessionID }) else { return }
        var session = freePracticeSessions[sIdx]
        guard session.turns.isEmpty else { return }
        let trimmed = greeting.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.lastMode = .turnBased
        session.turns.append(EnglishRoleplayTurn(speaker: .tutor, text: trimmed, createdAt: now))
        session.updatedAt = now
        freePracticeSessions[sIdx] = session
        save()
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
        try? finishTurnBasedReply(sessionID: sessionID, turnID: turn.id, exchange: .init(
            tutorReply: tutorReply, tutorHintZh: tutorHintZh, grammarCorrection: grammarCorrection,
            nativeRecast: nativeRecast, blindspotPattern: blindspotPattern
        ), now: now)
    }

    func applyReviewAndFinishFreeSession(
        sessionID: UUID,
        annotations: [RoleplayTurnAnnotation],
        newCards: [CoachReviewCard],
        summary: String?,
        markCompleted: Bool = true,
        now: Date = Date()
    ) {
        guard let sIdx = freePracticeSessions.firstIndex(where: { $0.id == sessionID }) else { return }
        var session = freePracticeSessions[sIdx]
        let map = Dictionary(annotations.map { ($0.turnID, $0) }, uniquingKeysWith: { first, _ in first })
        for idx in session.turns.indices where session.turns[idx].speaker == .learner {
            guard let note = map[session.turns[idx].id] else { continue }
            if let corr = note.grammarCorrection, !corr.isEmpty {
                session.turns[idx].grammarCorrection = corr
            }
            if let recast = note.nativeRecast, !recast.isEmpty {
                session.turns[idx].nativeRecast = recast
            }
            if let pattern = note.blindspotPattern, !pattern.isEmpty {
                session.turns[idx].blindspotPattern = pattern
                if session.profile.language == "en", let recast = note.nativeRecast, !recast.isEmpty {
                    recordGrammarBlindspot(
                        pattern: pattern,
                        userExample: session.turns[idx].text,
                        nativeFix: recast
                    )
                }
            }
        }
        if !annotations.isEmpty || !newCards.isEmpty {
            session.reviewed = true
        }
        if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            session.tutorSummary = summary
        }
        if markCompleted {
            session.isResumable = false
        }
        session.updatedAt = now
        freePracticeSessions[sIdx] = session

        for var card in newCards {
            card.sourceSessionID = sessionID
            upsertReviewCard(card, scheduleImmediately: false)
        }
        save()
    }

    func finishPausedFreeSession(sessionID: UUID, now: Date = Date()) {
        guard let sIdx = freePracticeSessions.firstIndex(where: { $0.id == sessionID }) else { return }
        freePracticeSessions[sIdx].isResumable = false
        freePracticeSessions[sIdx].updatedAt = now
        save()
    }

    func deleteFreePracticeSession(id: UUID, now: Date = Date()) {
        if deletedFreeSessionIDs == nil { deletedFreeSessionIDs = [:] }
        deletedFreeSessionIDs?[id.uuidString] = now
        freePracticeSessions.removeAll { $0.id == id }
        save()
    }

    /// Explicitly exports a practice session into a regular Chat `Conversation` only when requested by the user.
    func exportFreeSessionToConversation(
        _ session: CoachPracticeSession,
        target: ResolvedModelTarget? = nil,
        in context: ModelContext
    ) throws -> Conversation {
        let title = String(localized: "口语陪练 · \(session.displayTitle)")
        let chat = Conversation(title: title, primaryTarget: target)
        context.insert(chat)
        var parent = ConversationTree.virtualRootID
        for (idx, turn) in session.turns.enumerated() where turn.interrupted != true {
            let role: MessageRole = turn.speaker == .learner ? .user : .assistant
            var content = turn.text
            if role == .user, let recast = turn.nativeRecast, !recast.isEmpty {
                content += "\n\n> " + String(localized: "地道改写：\(recast)")
            }
            let msg = ChatMessage(
                role: role,
                content: content,
                target: role == .assistant ? target : nil,
                sortIndex: idx,
                createdAt: turn.createdAt
            )
            msg.parentMessageID = parent
            msg.conversation = chat
            context.insert(msg)
            parent = msg.id
        }
        if parent != ConversationTree.virtualRootID {
            chat.activeLeafMessageID = parent
        }
        try context.save()
        return chat
    }

    private static func matchedTargets(in text: String, targets: [String]) -> [String] {
        let lowerText = text.lowercased()
        let englishMatches = EnglishLessonPractice.phrases(in: text, from: targets)
        var results = englishMatches
        for target in targets where !target.isEmpty {
            let lowerTarget = target.lowercased()
            // Support CJK languages that lack ASCII whitespace word boundaries.
            if target.unicodeScalars.contains(where: { $0.value > 0x2E80 }),
               lowerText.contains(lowerTarget),
               !results.contains(where: { $0.caseInsensitiveCompare(target) == .orderedSame }) {
                results.append(target)
            }
        }
        return EnglishLessonPractice.uniquePhrases(results)
    }

    private func sortFreeSessions() {
        freePracticeSessions.sort { ($0.updatedAt, $0.id.uuidString) > ($1.updatedAt, $1.id.uuidString) }
    }

    // MARK: - Cross-Provider Language-Scoped SRS Review Pool

    func dueReviewCards(forLanguage language: String? = nil, limit: Int = 2, now: Date = .now) -> [CoachReviewCard] {
        let filtered = reviewCards.filter { card in
            guard let due = card.due, due <= now else { return false }
            if let language, !language.isEmpty {
                return card.language.caseInsensitiveCompare(language) == .orderedSame
            }
            return true
        }
        let sorted = filtered.sorted { ($0.due ?? .distantPast, $0.id.uuidString) < ($1.due ?? .distantPast, $1.id.uuidString) }
        var seen = Set<String>()
        var out: [CoachReviewCard] = []
        for card in sorted where seen.insert(card.dedupeKey).inserted {
            out.append(card)
            if out.count >= limit { break }
        }
        return out
    }

    func upsertReviewCard(_ card: CoachReviewCard, scheduleImmediately: Bool = false, now: Date = .now) {
        let key = card.dedupeKey
        guard !card.expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        removedReviewCards?.removeValue(forKey: key)
        if let idx = reviewCards.firstIndex(where: { $0.dedupeKey == key }) {
            if !card.note.isEmpty { reviewCards[idx].note = card.note }
            if !card.quote.isEmpty { reviewCards[idx].quote = card.quote }
            if scheduleImmediately && reviewCards[idx].due == nil {
                reviewCards[idx].setScheduled(true, now: now)
            }
        } else {
            var inserted = card
            if scheduleImmediately && inserted.due == nil {
                inserted.setScheduled(true, now: now)
            }
            reviewCards.insert(inserted, at: 0)
        }
        save()
    }

    func promoteChunkToReviewCard(_ chunk: EnglishLessonChunk, now: Date = .now) {
        let card = CoachReviewCard(
            id: chunk.id,
            language: "en",
            expression: chunk.phrase,
            quote: chunk.nativeExample,
            note: [chunk.meaningZh, chunk.usageTip].filter { !$0.isEmpty }.joined(separator: " · "),
            sourceSessionID: activeLesson?.id,
            due: now,
            successes: 0,
            updatedAt: now
        )
        upsertReviewCard(card, scheduleImmediately: true, now: now)
    }

    func setReviewCardScheduled(_ scheduled: Bool, cardID: UUID, now: Date = .now) {
        guard let idx = reviewCards.firstIndex(where: { $0.id == cardID }) else { return }
        reviewCards[idx].setScheduled(scheduled, now: now)
        save()
    }

    func rateReviewCard(
        cardID: UUID,
        recalled: Bool,
        inSessionID sessionID: UUID? = nil,
        now: Date = .now,
        calendar: Calendar = .current
    ) {
        guard let idx = reviewCards.firstIndex(where: { $0.id == cardID }) else { return }
        if let sessionID,
           let sIdx = freePracticeSessions.firstIndex(where: { $0.id == sessionID }),
           let tIdx = freePracticeSessions[sIdx].targets.firstIndex(where: { $0.id == cardID }) {
            guard freePracticeSessions[sIdx].targets[tIdx].recalled == nil else { return }
            freePracticeSessions[sIdx].targets[tIdx].recalled = recalled
            freePracticeSessions[sIdx].updatedAt = now
        }
        reviewCards[idx].rate(recalled: recalled, now: now, calendar: calendar)
        save()
    }

    func removeReviewCard(id: UUID, now: Date = .now) {
        guard let card = reviewCards.first(where: { $0.id == id }) else { return }
        if removedReviewCards == nil { removedReviewCards = [:] }
        removedReviewCards?[card.dedupeKey] = now
        reviewCards.removeAll { $0.id == id }
        save()
    }

    // MARK: - Non-Destructive Legacy `voicePractice` Absorption

    func absorbLegacyVoicePracticeIfNeeded(in context: ModelContext, force: Bool = false) {
        guard loadFailure == nil, force || !didAbsorbLegacySessions else { return }
        didAbsorbLegacySessions = true
        let descriptor = FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.assistanceSettingsData != nil },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        guard let legacyChats = try? context.fetch(descriptor), !legacyChats.isEmpty else { return }

        var changed = false
        let existingSessionIDs = Set(freePracticeSessions.map(\.id))
        let deletedSessionIDs = deletedFreeSessionIDs ?? [:]
        let removedCardKeys = removedReviewCards ?? [:]

        suppressAutosave = true
        defer {
            suppressAutosave = false
            if changed { save() }
        }

        for chat in legacyChats {
            guard let legacy = chat.assistanceSettings.voicePractice else { continue }
            let language = legacy.profile.language

            // 1. Absorb legacy SRS PracticeCards into cross-provider reviewCards
            for card in LanguagePractice.cards(in: chat) {
                let imported = CoachReviewCard(
                    id: card.messageID,
                    language: language,
                    expression: card.expression,
                    quote: card.quote,
                    note: card.note,
                    sourceSessionID: chat.id,
                    due: card.due,
                    successes: card.successes,
                    updatedAt: card.updatedAt
                )
                let key = imported.dedupeKey
                guard (removedCardKeys[key] ?? .distantPast) < imported.updatedAt else { continue }
                if let existingIdx = reviewCards.firstIndex(where: { $0.dedupeKey == key }) {
                    if imported.updatedAt > reviewCards[existingIdx].updatedAt {
                        reviewCards[existingIdx].due = imported.due
                        reviewCards[existingIdx].successes = imported.successes
                        reviewCards[existingIdx].updatedAt = imported.updatedAt
                        changed = true
                    }
                } else {
                    reviewCards.append(imported)
                    changed = true
                }
            }

            // 2. Absorb legacy session history if not already migrated or deleted
            guard !existingSessionIDs.contains(chat.id),
                  deletedSessionIDs[chat.id.uuidString] == nil else {
                continue
            }
            let interruptedSet = legacy.interruptedTutorIDs ?? []
            let turns: [EnglishRoleplayTurn] = chat.sortedMessages.compactMap { msg in
                guard msg.role == .user || msg.role == .assistant else { return nil }
                let text = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let card = msg.assistanceMetadata.practiceCard
                return EnglishRoleplayTurn(
                    id: msg.id,
                    speaker: msg.role == .user ? .learner : .tutor,
                    text: text,
                    grammarCorrection: card?.note,
                    nativeRecast: card?.expression,
                    interrupted: interruptedSet.contains(msg.id) ? true : nil,
                    createdAt: msg.createdAt
                )
            }
            let session = CoachPracticeSession(
                id: chat.id,
                profile: legacy.profile,
                lastMode: .realtime,
                turns: turns,
                targets: legacy.targets.map {
                    CoachPracticeTargetOutcome(id: $0.id, expression: $0.expression, recalled: $0.recalled)
                },
                callSeconds: PracticeMeter.validSeconds(legacy.callSeconds) ?? 0,
                isResumable: legacy.isResumable == true,
                reviewed: legacy.reviewed,
                incompleteTranscript: legacy.incompleteTranscript == true,
                preferredProviderID: legacy.providerID,
                preferredRealtimeModelID: legacy.realtimeModelID,
                createdAt: chat.createdAt,
                updatedAt: chat.updatedAt
            )
            freePracticeSessions.append(session)
            changed = true
        }
        if changed {
            sortFreeSessions()
        }
    }

    // MARK: - Complete Lesson & Archive to Study Journal

    func finalizeLessonToJournal(tutorSummary: String, updatedTutorNotes: String?, now: Date = Date()) throws {
        var state = persistedState
        guard var lesson = state.activeLesson else { return }
        let index = state.journalEntries.firstIndex { $0.lessonID == lesson.id }
        var entry = index.map { state.journalEntries[$0] } ?? EnglishStudyLogEntry(
            lessonID: lesson.id, dateKey: Self.todayDateKey(now: now), createdAt: now, lessonTitle: lesson.title,
            shadowingCompletedCount: 0, spokenTurnCount: 0, recastPairs: [], newChunks: [], tutorSummary: tutorSummary
        )
        entry.tutorSummary = tutorSummary
        entry.summaryUpdatedAt = now
        lesson.update(&entry)
        if let index { state.journalEntries[index] = entry } else { state.journalEntries.insert(entry, at: 0) }
        lesson.reconcile(with: entry)
        state.activeLesson = lesson
        state.memory.mergeVocabulary(lesson.vocabulary, preferIncoming: true)
        if let notes = updatedTutorNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            state.memory.tutorNotes = String(notes.prefix(600))
            state.memory.tutorNotesUpdatedAt = now
        }
        try persist(state)
        activeLesson = state.activeLesson
        memory = state.memory
        journalEntries = state.journalEntries
    }

    private func reconcileActiveLesson() {
        guard var lesson = activeLesson else { return }
        Self.reconcile(&lesson, journal: &journalEntries, memory: &memory)
        activeLesson = lesson
    }

    private static func reconcile(_ lesson: inout EnglishDailyLesson, journal: inout [EnglishStudyLogEntry], memory: inout EnglishLearnerMemory) {
        let index = journal.firstIndex { $0.lessonID == lesson.id }
        lesson.reconcile(with: index.map { journal[$0] })
        if let index { lesson.update(&journal[index]) }
        memory.mergeVocabulary(lesson.vocabulary, preferIncoming: true)
    }

    private func reconcileLearningFacts() {
        let used = Set(journalEntries.flatMap { $0.recordedPractice.usedPhrases }.map { $0.lowercased() })
        var known = Set(memory.seenChunks.map { $0.phrase.lowercased() })
        for entry in journalEntries {
            for phrase in entry.newChunks where memory.seenChunks.count < 120 && known.insert(phrase.lowercased()).inserted {
                memory.seenChunks.append(EnglishEncounteredChunk(id: UUID(contentOf: Data(phrase.lowercased().utf8)),
                    phrase: phrase, phonetic: "", meaningZh: "", sampleSentence: ""))
            }
            if memory.seenChunks.count >= 120 { break }
        }
        for index in memory.seenChunks.indices where used.contains(memory.seenChunks[index].phrase.lowercased()) {
            memory.seenChunks[index].usedIndependently = true
        }
        reconcileActiveLesson()
    }

    var nextLessonPracticeContext: String? {
        let drills: Int, turns: Int, used: [String]
        if let lesson = activeLesson {
            drills = lesson.completedDrillCount
            turns = lesson.learnerTurnCount
            used = lesson.activatedPhrases
        } else if let entry = journalEntries.first {
            drills = entry.shadowingCompletedCount
            turns = entry.spokenTurnCount
            used = entry.recordedPractice.usedPhrases
        } else { return nil }
        return "Last lesson. Shadowing drills: \(drills). Learner roleplay turns: \(turns). Independently used: \(used.isEmpty ? "none recorded" : used.joined(separator: ", "))."
    }

    var independentlyUsedPhraseCount: Int {
        let history = journalEntries.flatMap { $0.recordedPractice.usedPhrases }
        let remembered = memory.seenChunks.filter { $0.usedIndependently == true }.map(\.phrase)
        return Set((history + remembered).map { $0.lowercased() }).count
    }

    func updateTutorNotes(_ notes: String) {
        memory.tutorNotesUpdatedAt = Date()
        memory.tutorNotes = String(notes.prefix(600))
        save()
    }

    func snapshotForBackup() throws -> PersistedState? {
        if let loadFailure { throw loadFailure }
        guard hasCompletedOnboarding
            || activeLesson != nil
            || !pausedLessons.isEmpty
            || !journalEntries.isEmpty
            || memory != EnglishLearnerMemory()
            || !reviewCards.isEmpty
            || removedReviewCards?.isEmpty == false
            || deletedFreeSessionIDs?.isEmpty == false
            || !freePracticeSessions.isEmpty else {
            return nil
        }
        return persistedState
    }

    func mergeImported(_ incoming: PersistedState) throws {
        if let loadFailure { throw loadFailure }
        let previous = persistedState
        suppressAutosave = true
        defer { suppressAutosave = false }

        if incoming.hasCompletedOnboarding && !hasCompletedOnboarding {
            profile = Self.normalized(incoming.profile)
            hasCompletedOnboarding = true
        }
        if let lesson = incoming.activeLesson {
            if activeLesson == nil { activeLesson = lesson }
            else if activeLesson?.id == lesson.id { activeLesson?.mergeLesson(lesson) }
        }

        // 1. Weak words & blindspots with tombstones
        let wordDeletes = (memory.removedWeakWords ?? [:]).merging(incoming.memory.removedWeakWords ?? [:], uniquingKeysWith: max)
        let patternDeletes = (memory.removedPatterns ?? [:]).merging(incoming.memory.removedPatterns ?? [:], uniquingKeysWith: max)
        memory.removedWeakWords = wordDeletes.isEmpty ? nil : wordDeletes
        memory.removedPatterns = patternDeletes.isEmpty ? nil : patternDeletes
        memory.weakWords.removeAll { (wordDeletes[$0.word.lowercased()] ?? .distantPast) >= $0.lastMissedAt }
        memory.grammarBlindspots.removeAll { (patternDeletes[$0.pattern.lowercased()] ?? .distantPast) >= $0.updatedAt }

        var wordIndex = Dictionary(memory.weakWords.indices.map { (memory.weakWords[$0].word.lowercased(), $0) },
                                   uniquingKeysWith: { first, _ in first })
        for w in incoming.memory.weakWords where (wordDeletes[w.word.lowercased()] ?? .distantPast) < w.lastMissedAt {
            if let idx = wordIndex[w.word.lowercased()] {
                memory.weakWords[idx].missCount = max(memory.weakWords[idx].missCount, w.missCount)
                if w.lastMissedAt > memory.weakWords[idx].lastMissedAt {
                    memory.weakWords[idx].lastMissedAt = w.lastMissedAt
                }
            } else {
                wordIndex[w.word.lowercased()] = memory.weakWords.count
                memory.weakWords.append(w)
            }
        }
        memory.weakWords.sort { $0.lastMissedAt > $1.lastMissedAt }
        if memory.weakWords.count > 50 {
            memory.weakWords = Array(memory.weakWords.prefix(50))
        }

        var patternIndex = Dictionary(memory.grammarBlindspots.indices.map { (memory.grammarBlindspots[$0].pattern.lowercased(), $0) },
                                      uniquingKeysWith: { first, _ in first })
        for g in incoming.memory.grammarBlindspots where (patternDeletes[g.pattern.lowercased()] ?? .distantPast) < g.updatedAt {
            if let idx = patternIndex[g.pattern.lowercased()] {
                memory.grammarBlindspots[idx].occurrences = max(memory.grammarBlindspots[idx].occurrences, g.occurrences)
                if g.updatedAt > memory.grammarBlindspots[idx].updatedAt {
                    memory.grammarBlindspots[idx].updatedAt = g.updatedAt
                    memory.grammarBlindspots[idx].userExample = g.userExample
                    memory.grammarBlindspots[idx].nativeFix = g.nativeFix
                }
            } else {
                patternIndex[g.pattern.lowercased()] = memory.grammarBlindspots.count
                memory.grammarBlindspots.append(g)
            }
        }
        memory.grammarBlindspots.sort { $0.updatedAt > $1.updatedAt }
        if memory.grammarBlindspots.count > 40 {
            memory.grammarBlindspots = Array(memory.grammarBlindspots.prefix(40))
        }

        memory.mergeVocabulary(incoming.memory.seenChunks)
        if incoming.memory.tutorNotesUpdatedAt.map({ $0 > (memory.tutorNotesUpdatedAt ?? .distantPast) }) ??
            (memory.tutorNotesUpdatedAt == nil && memory.tutorNotes.isEmpty && !incoming.memory.tutorNotes.isEmpty) {
            memory.tutorNotesUpdatedAt = incoming.memory.tutorNotesUpdatedAt
            memory.tutorNotes = String(incoming.memory.tutorNotes.prefix(600))
        }

        // 2. Journal entries
        var byLesson = Dictionary(journalEntries.indices.map { (journalEntries[$0].lessonID, $0) }, uniquingKeysWith: min)
        for log in incoming.journalEntries {
            if let index = byLesson[log.lessonID] {
                journalEntries[index].merge(log)
            } else {
                byLesson[log.lessonID] = journalEntries.count
                journalEntries.append(log)
            }
        }
        var alternatives = pausedLessons + incoming.pausedLessons
        if let other = incoming.activeLesson, other.id != activeLesson?.id {
            alternatives.append(other)
        }
        var saved: [UUID: EnglishDailyLesson] = [:]
        for var other in alternatives {
            if other.id == activeLesson?.id {
                activeLesson?.mergeLesson(other)
                continue
            }
            if let existing = saved[other.id] { other.mergeLesson(existing) }
            let index = byLesson[other.id]
            other.reconcile(with: index.map { journalEntries[$0] })
            if let index { other.update(&journalEntries[index]) }
            memory.mergeVocabulary(other.vocabulary)
            saved[other.id] = other
        }
        pausedLessons = saved.values.filter(\.hasUnfinishedPractice)
            .sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
        journalEntries.sort { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
        reconcileLearningFacts()

        // 3. Cross-provider SRS Review Cards (with tombstones)
        let cardDeletes = (removedReviewCards ?? [:]).merging(incoming.removedReviewCards ?? [:], uniquingKeysWith: max)
        removedReviewCards = cardDeletes.isEmpty ? nil : cardDeletes
        reviewCards.removeAll { (cardDeletes[$0.dedupeKey] ?? .distantPast) >= $0.updatedAt }
        var cardIndex = Dictionary(reviewCards.indices.map { (reviewCards[$0].dedupeKey, $0) }, uniquingKeysWith: min)
        for incomingCard in incoming.reviewCards where (cardDeletes[incomingCard.dedupeKey] ?? .distantPast) < incomingCard.updatedAt {
            let key = incomingCard.dedupeKey
            if let idx = cardIndex[key] {
                if incomingCard.updatedAt > reviewCards[idx].updatedAt {
                    reviewCards[idx] = incomingCard
                } else if reviewCards[idx].successes < incomingCard.successes && incomingCard.updatedAt == reviewCards[idx].updatedAt {
                    reviewCards[idx].successes = incomingCard.successes
                    reviewCards[idx].due = incomingCard.due
                }
            } else {
                cardIndex[key] = reviewCards.count
                reviewCards.append(incomingCard)
            }
        }
        reviewCards.sort { ($0.updatedAt, $0.id.uuidString) > ($1.updatedAt, $1.id.uuidString) }

        // 4. Multi-language Free Practice Sessions (with tombstones)
        let sessionDeletes = (deletedFreeSessionIDs ?? [:]).merging(incoming.deletedFreeSessionIDs ?? [:], uniquingKeysWith: max)
        deletedFreeSessionIDs = sessionDeletes.isEmpty ? nil : sessionDeletes
        freePracticeSessions.removeAll { (sessionDeletes[$0.id.uuidString] ?? .distantPast) >= $0.updatedAt }
        var sessionIndex = Dictionary(freePracticeSessions.indices.map { (freePracticeSessions[$0].id, $0) }, uniquingKeysWith: min)
        for incomingSession in incoming.freePracticeSessions where (sessionDeletes[incomingSession.id.uuidString] ?? .distantPast) < incomingSession.updatedAt {
            if let idx = sessionIndex[incomingSession.id] {
                freePracticeSessions[idx].mergeSession(incomingSession)
            } else {
                sessionIndex[incomingSession.id] = freePracticeSessions.count
                freePracticeSessions.append(incomingSession)
            }
        }
        sortFreeSessions()

        // 5. Recent topics
        for title in incoming.recentTopicTitles where recentTopicTitles.count < 20 && !recentTopicTitles.contains(title) {
            recentTopicTitles.append(title)
        }
        if recentTopicTitles.count > 20 {
            recentTopicTitles = Array(recentTopicTitles.prefix(20))
        }

        do {
            try persist(persistedState)
        } catch {
            install(previous)
            throw error
        }
    }
}
