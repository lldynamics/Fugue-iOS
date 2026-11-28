import Foundation
import Observation

@MainActor
@Observable
final class EnglishCoachStore {
    static let shared: EnglishCoachStore = {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-ui-test-learning-journal") {
            return EnglishCoachStore(fileURL: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        }
        #endif
        return EnglishCoachStore()
    }()

    struct PersistedState: Codable {
        var hasCompletedOnboarding: Bool = false
        var profile: EnglishLearnerProfile = EnglishLearnerProfile()
        var memory: EnglishLearnerMemory = EnglishLearnerMemory()
        var activeLesson: EnglishDailyLesson? = nil
        var recentTopicTitles: [String] = []
        var journalEntries: [EnglishStudyLogEntry] = []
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
    private(set) var recentTopicTitles: [String] = []
    private(set) var journalEntries: [EnglishStudyLogEntry] = []
    var storageError: String?

    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private var suppressAutosave = false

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
        let uniqueDates = Set(journalEntries.map(\.dateKey))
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
            self.hasCompletedOnboarding = state.hasCompletedOnboarding
            self.profile = Self.normalized(state.profile)
            self.memory = state.memory
            self.activeLesson = state.activeLesson
            self.recentTopicTitles = state.recentTopicTitles
            self.journalEntries = state.journalEntries
            self.storageError = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            self.storageError = nil
        } catch {
            self.storageError = error.localizedDescription
        }
    }

    func save() {
        guard let fileURL else { return }
        do {
            let state = PersistedState(
                hasCompletedOnboarding: hasCompletedOnboarding,
                profile: profile,
                memory: memory,
                activeLesson: activeLesson,
                recentTopicTitles: recentTopicTitles,
                journalEntries: journalEntries
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(state)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            storageError = nil
            if fileURL == Self.defaultFileURL() {
                WebDAVAutoSyncCoordinator.shared.markLocalDataChanged()
            }
        } catch {
            storageError = error.localizedDescription
        }
    }

    func completeOnboarding(with updatedProfile: EnglishLearnerProfile) {
        suppressAutosave = true
        self.profile = updatedProfile
        self.hasCompletedOnboarding = true
        suppressAutosave = false
        save()
    }

    func setActiveLesson(_ lesson: EnglishDailyLesson) {
        var seeded = lesson
        if seeded.roleplayTurns.isEmpty && !seeded.tutorGreeting.isEmpty {
            seeded.roleplayTurns = [
                EnglishRoleplayTurn(
                    speaker: .tutor,
                    text: seeded.tutorGreeting,
                    hintZh: seeded.roleplayMission
                )
            ]
        }
        self.activeLesson = seeded
        if !recentTopicTitles.contains(seeded.title) {
            recentTopicTitles.insert(seeded.title, at: 0)
            if recentTopicTitles.count > 20 {
                recentTopicTitles = Array(recentTopicTitles.prefix(20))
            }
        }
        save()
    }

    func loadSampleStarterLesson() {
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
        setActiveLesson(sample)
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
        lesson.drills[idx].lastSpokenTranscript = evaluation.spokenTranscript
        lesson.drills[idx].lastEvaluationTokens = evaluation.tokens
        activeLesson = lesson

        for token in evaluation.tokens where token.state == .missed {
            let cleaned = EnglishShadowingEvaluator.cleanToken(token.expectedWord)
            guard cleaned.count >= 2 else { continue }
            recordWeakWord(cleaned, heardAs: token.heardWord)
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

    // MARK: - Roleplay Turn & Memory Updates

    func appendRoleplayExchange(
        learnerText: String,
        grammarCorrection: String?,
        nativeRecast: String?,
        blindspotPattern: String?,
        usedPhrases: [String],
        tutorReply: String,
        tutorHintZh: String?
    ) {
        guard var lesson = activeLesson else { return }

        let detectedPhrases = detectUsedTargetPhrases(in: learnerText, lessonChunks: lesson.chunks, modelReported: usedPhrases)
        for p in detectedPhrases where !lesson.activatedPhrases.contains(p) {
            lesson.activatedPhrases.append(p)
        }

        let learnerTurn = EnglishRoleplayTurn(
            speaker: .learner,
            text: learnerText,
            grammarCorrection: (grammarCorrection?.isEmpty == false) ? grammarCorrection : nil,
            nativeRecast: (nativeRecast?.isEmpty == false) ? nativeRecast : nil,
            blindspotPattern: (blindspotPattern?.isEmpty == false) ? blindspotPattern : nil,
            usedTargetPhrases: detectedPhrases
        )
        let tutorTurn = EnglishRoleplayTurn(
            speaker: .tutor,
            text: tutorReply,
            hintZh: (tutorHintZh?.isEmpty == false) ? tutorHintZh : nil
        )
        lesson.roleplayTurns.append(learnerTurn)
        lesson.roleplayTurns.append(tutorTurn)
        activeLesson = lesson

        if let pattern = blindspotPattern?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pattern.isEmpty,
           let recast = nativeRecast?.trimmingCharacters(in: .whitespacesAndNewlines),
           !recast.isEmpty {
            recordGrammarBlindspot(pattern: pattern, userExample: learnerText, nativeFix: recast)
        }
        save()
    }

    private func detectUsedTargetPhrases(
        in text: String,
        lessonChunks: [EnglishLessonChunk],
        modelReported: [String]
    ) -> [String] {
        let lowerText = text.lowercased()
        var matchedLower = Set(modelReported.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) })
        for chunk in lessonChunks {
            let cleanPhrase = chunk.phrase.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanPhrase.isEmpty && lowerText.contains(cleanPhrase) {
                matchedLower.insert(cleanPhrase)
            }
        }
        return lessonChunks.map(\.phrase).filter {
            matchedLower.contains($0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func recordGrammarBlindspot(pattern: String, userExample: String, nativeFix: String) {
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

    // MARK: - Complete Lesson & Archive to Study Journal

    func finalizeLessonToJournal(tutorSummary: String, updatedTutorNotes: String?) {
        guard var lesson = activeLesson else { return }
        lesson.isCompleted = true
        activeLesson = lesson

        for chunk in lesson.chunks {
            if !memory.masteredChunks.contains(where: { $0.phrase.lowercased() == chunk.phrase.lowercased() }) {
                memory.masteredChunks.insert(
                    EnglishMasteredChunk(
                        phrase: chunk.phrase,
                        phonetic: chunk.phonetic,
                        meaningZh: chunk.meaningZh,
                        sampleSentence: chunk.nativeExample
                    ),
                    at: 0
                )
            }
        }
        if memory.masteredChunks.count > 120 {
            memory.masteredChunks = Array(memory.masteredChunks.prefix(120))
        }
        if let notes = updatedTutorNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            memory.tutorNotes = String(notes.prefix(600))
            memory.tutorNotesUpdatedAt = Date()
        }

        let recasts: [EnglishRecastPair] = lesson.roleplayTurns.compactMap { turn in
            guard turn.speaker == .learner,
                  let recast = turn.nativeRecast, !recast.isEmpty,
                  recast.lowercased() != turn.text.lowercased() else { return nil }
            return EnglishRecastPair(
                learnerSaid: turn.text,
                nativeVersion: recast,
                note: turn.grammarCorrection ?? ""
            )
        }

        let entry = EnglishStudyLogEntry(
            lessonID: lesson.id,
            dateKey: Self.todayDateKey(),
            lessonTitle: lesson.title,
            shadowingCompletedCount: lesson.completedDrillCount,
            averagePronunciationScore: lesson.averageDrillScore,
            spokenTurnCount: lesson.learnerTurnCount,
            recastPairs: Array(recasts.prefix(6)),
            newChunks: lesson.chunks.map(\.phrase),
            tutorSummary: tutorSummary
        )

        if let existingIdx = journalEntries.firstIndex(where: { $0.lessonID == lesson.id }) {
            journalEntries[existingIdx] = entry
        } else {
            journalEntries.insert(entry, at: 0)
        }
        save()
    }

    func updateTutorNotes(_ notes: String) {
        memory.tutorNotesUpdatedAt = Date()
        memory.tutorNotes = String(notes.prefix(600))
        save()
    }

    func snapshotForBackup() -> PersistedState? {
        guard hasCompletedOnboarding || activeLesson != nil || !journalEntries.isEmpty || memory != EnglishLearnerMemory() else {
            return nil
        }
        return PersistedState(
            hasCompletedOnboarding: hasCompletedOnboarding,
            profile: profile,
            memory: memory,
            activeLesson: activeLesson,
            recentTopicTitles: recentTopicTitles,
            journalEntries: journalEntries
        )
    }

    func mergeImported(_ incoming: PersistedState) {
        suppressAutosave = true
        if incoming.hasCompletedOnboarding && !hasCompletedOnboarding {
            profile = Self.normalized(incoming.profile)
            hasCompletedOnboarding = true
        }
        if activeLesson == nil, let lesson = incoming.activeLesson {
            activeLesson = lesson
        }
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
        var phrases = Set(memory.masteredChunks.map { $0.phrase.lowercased() })
        for c in incoming.memory.masteredChunks where memory.masteredChunks.count < 120 && phrases.insert(c.phrase.lowercased()).inserted {
            memory.masteredChunks.append(c)
        }
        if memory.masteredChunks.count > 120 {
            memory.masteredChunks = Array(memory.masteredChunks.prefix(120))
        }
        if incoming.memory.tutorNotesUpdatedAt.map({ $0 > (memory.tutorNotesUpdatedAt ?? .distantPast) }) ??
            (memory.tutorNotesUpdatedAt == nil && memory.tutorNotes.isEmpty && !incoming.memory.tutorNotes.isEmpty) {
            memory.tutorNotesUpdatedAt = incoming.memory.tutorNotesUpdatedAt
            memory.tutorNotes = String(incoming.memory.tutorNotes.prefix(600))
        }
        var existingIDs = Set(journalEntries.map(\.id))
        var existingLessons = Set(journalEntries.map(\.lessonID))
        for log in incoming.journalEntries where !existingIDs.contains(log.id) && !existingLessons.contains(log.lessonID) {
            existingIDs.insert(log.id)
            existingLessons.insert(log.lessonID)
            journalEntries.append(log)
        }
        journalEntries.sort { $0.createdAt > $1.createdAt }
        for title in incoming.recentTopicTitles where recentTopicTitles.count < 20 && !recentTopicTitles.contains(title) {
            recentTopicTitles.append(title)
        }
        if recentTopicTitles.count > 20 {
            recentTopicTitles = Array(recentTopicTitles.prefix(20))
        }
        suppressAutosave = false
        save()
    }
}
