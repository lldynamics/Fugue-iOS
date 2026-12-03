import Foundation

@MainActor
@Observable
final class CoachLessonStore {
    var activeLesson: EnglishDailyLesson? = nil
    var pausedLessons: [EnglishDailyLesson] = []
    var recentTopicTitles: [String] = []
    var journalEntries: [EnglishStudyLogEntry] = []

    func install(from state: CoachPersistedState) {
        activeLesson = state.activeLesson
        pausedLessons = state.pausedLessons
        recentTopicTitles = state.recentTopicTitles
        journalEntries = state.journalEntries
    }

    var nextDayNumber: Int {
        max(1, journalEntries.count + 1)
    }

    func currentStreakDays(freePracticeSessions: [CoachPracticeSession], now: Date = Date()) -> Int {
        var uniqueDates = Set(journalEntries.map(\.dateKey))
        for session in freePracticeSessions where !session.isResumable && session.learnerTurnCount > 0 {
            uniqueDates.insert(CoachPersistedState.todayDateKey(now: session.createdAt))
        }
        guard !uniqueDates.isEmpty else { return 0 }
        let cal = Calendar(identifier: .gregorian)
        let formatter = DateFormatter()
        formatter.calendar = cal
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"

        var cursor = now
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
        } else {
            return nil
        }
        return "Last lesson. Shadowing drills: \(drills). Learner roleplay turns: \(turns). Independently used: \(used.isEmpty ? "none recorded" : used.joined(separator: ", "))."
    }

    func independentlyUsedPhraseCount(memory: EnglishLearnerMemory) -> Int {
        let history = journalEntries.flatMap { $0.recordedPractice.usedPhrases }
        let remembered = memory.seenChunks.filter { $0.usedIndependently == true }.map(\.phrase)
        return Set((history + remembered).map { $0.lowercased() }).count
    }

    static func applyActiveLesson(_ lesson: EnglishDailyLesson, to state: inout CoachPersistedState) {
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
        CoachStateMerger.reconcile(&seeded, journal: &state.journalEntries, memory: &state.memory)
        state.activeLesson = seeded
        if !state.recentTopicTitles.contains(seeded.title) {
            state.recentTopicTitles.insert(seeded.title, at: 0)
            state.recentTopicTitles = Array(state.recentTopicTitles.prefix(20))
        }
    }

    static func applyFinalizeLessonToJournal(
        tutorSummary: String,
        updatedTutorNotes: String?,
        now: Date = Date(),
        to state: inout CoachPersistedState
    ) -> Bool {
        guard var lesson = state.activeLesson else { return false }
        let index = state.journalEntries.firstIndex { $0.lessonID == lesson.id }
        var entry = index.map { state.journalEntries[$0] } ?? EnglishStudyLogEntry(
            lessonID: lesson.id,
            dateKey: CoachPersistedState.todayDateKey(now: now),
            createdAt: now,
            lessonTitle: lesson.title,
            shadowingCompletedCount: 0,
            spokenTurnCount: 0,
            recastPairs: [],
            newChunks: [],
            tutorSummary: tutorSummary
        )
        entry.tutorSummary = tutorSummary
        entry.summaryUpdatedAt = now
        lesson.update(&entry)
        if let index {
            state.journalEntries[index] = entry
        } else {
            state.journalEntries.insert(entry, at: 0)
        }
        lesson.reconcile(with: entry)
        state.activeLesson = lesson
        state.memory.mergeVocabulary(lesson.vocabulary, preferIncoming: true)
        if let notes = updatedTutorNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            state.memory.tutorNotes = String(notes.prefix(600))
            state.memory.tutorNotesUpdatedAt = now
        }
        return true
    }

    static func makeSampleStarterLesson(dayNumber: Int, now: Date = Date()) -> EnglishDailyLesson {
        EnglishDailyLesson(
            dateKey: CoachPersistedState.todayDateKey(now: now),
            dayNumber: dayNumber,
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
    }

    @discardableResult
    func recordShadowingEvaluation(
        drillID: UUID,
        evaluation: ShadowingEvaluationSummary,
        memoryStore: CoachMemoryStore
    ) -> Bool {
        guard var lesson = activeLesson,
              let idx = lesson.drills.firstIndex(where: { $0.id == drillID }) else { return false }
        let previousBest = lesson.drills[idx].bestScore ?? 0
        lesson.drills[idx].bestScore = max(previousBest, evaluation.score)
        lesson.drills[idx].lastScore = evaluation.score
        lesson.drills[idx].lastAttemptAt = Date()
        lesson.drills[idx].lastSpokenTranscript = evaluation.spokenTranscript
        lesson.drills[idx].lastEvaluationTokens = evaluation.tokens
        CoachStateMerger.reconcile(&lesson, journal: &journalEntries, memory: &memoryStore.memory)
        activeLesson = lesson

        if !evaluation.spokenTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            for token in evaluation.tokens where token.state == .missed {
                let cleaned = ShadowingEvaluator.cleanToken(token.expectedWord)
                guard cleaned.count >= 2 else { continue }
                memoryStore.recordWeakWord(cleaned, heardAs: token.heardWord)
            }
        }
        return true
    }

    @discardableResult
    func setShadowingCoachFeedback(drillID: UUID, feedback: String) -> Bool {
        guard var lesson = activeLesson,
              let idx = lesson.drills.firstIndex(where: { $0.id == drillID }) else { return false }
        lesson.drills[idx].aiCoachFeedback = feedback
        activeLesson = lesson
        return true
    }

    /// Synchronizes finalized or interrupted lines from a Realtime call directly into the active English daily lesson.
    @discardableResult
    func syncRealtimeLines(
        _ lines: [LiveVoiceLine],
        ending: Bool = false,
        memoryStore: CoachMemoryStore
    ) -> Bool {
        guard var lesson = activeLesson else { return false }
        let targets = lesson.chunks.map(\.phrase)
        let eligible = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ($0.isFinal || $0.interrupted || ending) }
        guard !eligible.isEmpty else { return false }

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
        guard lesson != activeLesson else { return false }
        CoachStateMerger.reconcile(&lesson, journal: &journalEntries, memory: &memoryStore.memory)
        activeLesson = lesson
        return true
    }

    @discardableResult
    func applyTurnAnnotations(_ annotations: [RoleplayTurnAnnotation], memoryStore: CoachMemoryStore) -> Bool {
        guard var lesson = activeLesson, !annotations.isEmpty else { return false }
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
                    memoryStore.recordGrammarBlindspot(
                        pattern: pattern,
                        userExample: lesson.roleplayTurns[idx].text,
                        nativeFix: recast
                    )
                }
            }
        }
        CoachStateMerger.reconcile(&lesson, journal: &journalEntries, memory: &memoryStore.memory)
        activeLesson = lesson
        return true
    }
}
