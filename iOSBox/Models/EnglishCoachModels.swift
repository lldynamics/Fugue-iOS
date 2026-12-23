import Foundation

// MARK: - Learner Profile & Preferences

enum EnglishProficiencyLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case a1, a2, b1, b2, c1
    var id: String { rawValue }

    var title: String {
        switch self {
        case .a1: String(localized: "A1 · 从零开始")
        case .a2: String(localized: "A2 · 基础开口")
        case .b1: String(localized: "B1 · 日常交流")
        case .b2: String(localized: "B2 · 职场进阶")
        case .c1: String(localized: "C1 · 母语地道")
        }
    }

    var subtitle: String {
        switch self {
        case .a1: String(localized: "从最短的日常表达开始，先看中英文，再开口跟练")
        case .a2: String(localized: "能说简单短句，希望克服开口紧张、积累高频生活表达")
        case .b1: String(localized: "能应付日常话题，但连贯度不足、时态与介词容易出错")
        case .b2: String(localized: "能阅读英文资料与开会，希望告别中式英语、表达更自然得体")
        case .c1: String(localized: "追求母语级词汇张力、微妙语气拿捏与高阶演讲思辨")
        }
    }

    var promptDescriptor: String {
        switch self {
        case .a1: "CEFR A1 absolute beginner: assume only expressions already introduced; model one short, concrete phrase before asking the learner to use it"
        case .a2: "CEFR A2 (Elementary: use clear, high-frequency everyday vocabulary and short natural sentences)"
        case .b1: "CEFR B1 (Intermediate: everyday & workplace fluency, phrasal verbs, natural linking)"
        case .b2: "CEFR B2 (Upper-Intermediate: nuanced professional & social idioms, eliminating Chinglish)"
        case .c1: "CEFR C1 (Advanced: idiomatic precision, subtle register control, executive/native articulation)"
        }
    }
}

enum EnglishLearningGoal: String, Codable, CaseIterable, Identifiable, Sendable {
    case dailyLife, techAndWork, jobInterview, travelAbroad, speakingExam
    var id: String { rawValue }

    var title: String {
        switch self {
        case .dailyLife: String(localized: "日常闲聊与社交")
        case .techAndWork: String(localized: "外企协作与技术沟通")
        case .jobInterview: String(localized: "英文面试与职业发展")
        case .travelAbroad: String(localized: "海外差旅与生活实景")
        case .speakingExam: String(localized: "雅思 / 托福口语思辨")
        }
    }

    var icon: String {
        switch self {
        case .dailyLife: "cup.and.saucer.fill"
        case .techAndWork: "laptopcomputer"
        case .jobInterview: "person.text.rectangle.fill"
        case .travelAbroad: "airplane"
        case .speakingExam: "graduationcap.fill"
        }
    }

    var promptDescriptor: String {
        switch self {
        case .dailyLife: "Casual social conversation, small talk, expressing opinions and feelings naturally"
        case .techAndWork: "Global software/product team collaboration, standups, code/design reviews, async updates"
        case .jobInterview: "Behavioral (STAR) and technical interviews, salary negotiation, career storytelling"
        case .travelAbroad: "Airports, hotels, dining, medical/emergency situations, local cultural chatting"
        case .speakingExam: "IELTS/TOEFL speaking parts 1-3, structured impromptu reasoning, rich lexical resource"
        }
    }
}

enum EnglishAccentPreference: String, Codable, CaseIterable, Identifiable, Sendable {
    case us = "en-US"
    case uk = "en-GB"

    var id: String { rawValue }
    var localeIdentifier: String { rawValue }

    var title: String {
        switch self {
        case .us: String(localized: "美式发音 (US)")
        case .uk: String(localized: "英式发音 (UK)")
        }
    }
}

struct EnglishLearnerProfile: Codable, Equatable, Sendable {
    var level: EnglishProficiencyLevel = .b1
    var goal: EnglishLearningGoal = .techAndWork
    var accent: EnglishAccentPreference = .us
    var dailyMinutes: Int = 15
    var customInterest: String = ""
    var preferredTargetID: String? = nil
    var difficultyAdjustment: Int = 0
}

// MARK: - Persistent Learner Memory

struct EnglishWeakWordItem: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var word: String
    var heardAs: [String] = []
    var missCount: Int = 1
    var lastMissedAt: Date = Date()
}

struct EnglishGrammarBlindspot: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var pattern: String
    var userExample: String
    var nativeFix: String
    var occurrences: Int = 1
    var updatedAt: Date = Date()
}

struct EnglishEncounteredChunk: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var phrase: String
    var phonetic: String
    var meaningZh: String
    var sampleSentence: String
    var usedIndependently: Bool?
}

struct EnglishLearnerMemory: Codable, Equatable, Sendable {
    var weakWords: [EnglishWeakWordItem] = []
    var grammarBlindspots: [EnglishGrammarBlindspot] = []
    var seenChunks: [EnglishEncounteredChunk] = []
    // Older versions stored every presented expression under this key.
    enum CodingKeys: String, CodingKey {
        case weakWords, grammarBlindspots, tutorNotes, tutorNotesUpdatedAt, removedWeakWords, removedPatterns
        case seenChunks = "masteredChunks"
    }
    var tutorNotes: String = ""
    var tutorNotesUpdatedAt: Date?
    var removedWeakWords: [String: Date]?
    var removedPatterns: [String: Date]?

    func promptContextSummary() -> String {
        var sections: [String] = []
        if !weakWords.isEmpty {
            let topWords = weakWords
                .sorted { ($0.missCount, $0.lastMissedAt) > ($1.missCount, $1.lastMissedAt) }
                .prefix(8)
                .map { item in
                    let heard = item.heardAs.isEmpty ? "" : " (misheard as: \(item.heardAs.prefix(2).joined(separator: "/")))"
                    return "\(item.word) [x\(item.missCount)]\(heard)"
                }
            sections.append("Pronunciation weak words to recycle: " + topWords.joined(separator: ", "))
        }
        if !grammarBlindspots.isEmpty {
            let topSpots = grammarBlindspots
                .sorted { ($0.occurrences, $0.updatedAt) > ($1.occurrences, $1.updatedAt) }
                .prefix(6)
                .map { "\($0.pattern) (e.g. \"\($0.userExample)\" -> \"\($0.nativeFix)\")" }
            sections.append("Recurring grammar/Chinglish blindspots: " + topSpots.joined(separator: "; "))
        }
        var used: [String] = [], seenOnly: [String] = []
        for chunk in seenChunks {
            if chunk.usedIndependently == true {
                if used.count < 10 { used.append(chunk.phrase) }
            } else if seenOnly.count < 10 {
                seenOnly.append(chunk.phrase)
            }
            if used.count == 10 && seenOnly.count == 10 { break }
        }
        if !seenOnly.isEmpty { sections.append("Previously presented expressions to practice in roleplay: " + seenOnly.joined(separator: ", ")) }
        if !used.isEmpty { sections.append("Expressions the learner independently used in roleplay: " + used.joined(separator: ", ")) }
        if !tutorNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("Long-term tutor observations: " + tutorNotes)
        }
        return sections.isEmpty
            ? "New learner (no prior mistakes recorded yet). Establish an encouraging baseline."
            : sections.joined(separator: "\n")
    }
}

// MARK: - Autonomous Daily Lesson & Drills

struct EnglishLessonChunk: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var phrase: String
    var phonetic: String
    var meaningZh: String
    var usageTip: String
    var chinglishTrap: String
    var nativeExample: String
    var exampleZh: String
}

struct EnglishShadowingDrill: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var sentence: String
    var translationZh: String
    var focusTip: String
    var bestScore: Int? = nil
    var lastScore: Int? = nil
    var lastSpokenTranscript: String? = nil
    var lastEvaluationTokens: [ShadowingWordResult]? = nil
    var aiCoachFeedback: String? = nil
    var lastAttemptAt: Date?
}

enum ShadowingWordState: String, Codable, Equatable, Sendable {
    case accurate, fuzzy, missed
}

struct ShadowingWordResult: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var expectedWord: String
    var state: ShadowingWordState
    var heardWord: String? = nil
}

struct EnglishRoleplayTurn: Codable, Identifiable, Equatable, Sendable {
    enum Speaker: String, Codable, Sendable {
        case tutor, learner
    }

    var id: UUID = UUID()
    var speaker: Speaker
    var text: String
    var hintZh: String? = nil
    var grammarCorrection: String? = nil
    var nativeRecast: String? = nil
    var blindspotPattern: String? = nil
    var usedTargetPhrases: [String] = []
    var interrupted: Bool? = nil
    var awaitingTutorReply: Bool? = nil
    var createdAt: Date = Date()
}

struct EnglishDailyLesson: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var dateKey: String
    var dayNumber: Int
    var title: String
    var scenarioBrief: String
    var tutorGreeting: String
    var roleplayMission: String
    var chunks: [EnglishLessonChunk]
    var drills: [EnglishShadowingDrill]
    var roleplayTurns: [EnglishRoleplayTurn] = []
    var activatedPhrases: [String] = []
    var isCompleted: Bool = false
    var createdAt: Date = Date()

    // Rebuilt from the journal after decoding. The archive stores a single copy of this baseline.
    var archivedEntry: EnglishStudyLogEntry?
    enum CodingKeys: String, CodingKey {
        case id, dateKey, dayNumber, title, scenarioBrief, tutorGreeting, roleplayMission, chunks, drills
        case roleplayTurns, activatedPhrases, isCompleted, createdAt
    }

    var practice: EnglishLessonPractice {
        var result = archivedEntry?.recordedPractice ?? EnglishLessonPractice()
        for drill in drills {
            if let score = drill.bestScore, (0...100).contains(score) {
                result.record(score: score, for: drill.id)
            }
        }
        var turnIDs: [UUID] = [], phrases: [String] = []
        for turn in roleplayTurns where turn.speaker == .learner && turn.interrupted != true {
            turnIDs.append(turn.id)
            phrases.append(contentsOf: turn.usedTargetPhrases)
        }
        result.addTurns(turnIDs, phrases: phrases)
        return result
    }

    var completedDrillCount: Int { max(practice.drillScores.count, archivedEntry?.shadowingCompletedCount ?? 0) }
    var averageDrillScore: Int? { practice.average(including: archivedEntry) }
    var learnerTurnCount: Int { max(practice.learnerTurnIDs.count, archivedEntry?.spokenTurnCount ?? 0) }

    var hasUnfinishedPractice: Bool {
        !isCompleted && (drills.contains { $0.lastAttemptAt != nil || $0.bestScore != nil }
            || roleplayTurns.contains { $0.speaker == .learner })
    }
}

// MARK: - Study Journal Log

struct EnglishRecastPair: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var learnerSaid: String
    var nativeVersion: String
    var note: String
}

struct EnglishStudyLogEntry: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var lessonID: UUID
    var dateKey: String
    var createdAt: Date = Date()
    var lessonTitle: String
    var shadowingCompletedCount: Int
    var averagePronunciationScore: Int?
    var spokenTurnCount: Int
    var recastPairs: [EnglishRecastPair]
    var newChunks: [String]
    var tutorSummary: String
    // The shared ISO-8601 encoder truncates Dates to seconds. Preserve edit ordering across a backup round trip.
    var summaryEditTimestamp: TimeInterval?
    var summaryUpdatedAt: Date? {
        get { summaryEditTimestamp.map { Date(timeIntervalSince1970: $0) } }
        set { summaryEditTimestamp = newValue?.timeIntervalSince1970 }
    }
    var practice: EnglishLessonPractice?
}

// MARK: - Unified Multi-Language Free Practice & Cross-Provider SRS Review Pool

enum CoachPracticeMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case realtime, turnBased
    var id: String { rawValue }

    var title: String {
        switch self {
        case .realtime: String(localized: "实时通话")
        case .turnBased: String(localized: "回合精练")
        }
    }
}

struct CoachReviewCard: Codable, Identifiable, Equatable, Sendable {
    static let intervalDays = [1, 3, 7, 14, 30]

    var id: UUID = UUID()
    var language: String = "en"
    var expression: String
    var quote: String
    var note: String
    var sourceSessionID: UUID? = nil
    var due: Date? = nil
    var successes: Int = 0
    var updatedAt: Date = Date()

    var dedupeKey: String {
        "\(language.lowercased())|\(expression.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    func isScheduledEnglishPhrase(_ phrase: String) -> Bool {
        due != nil && dedupeKey == "en|" + phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var isDueNow: Bool {
        due.map { $0 <= Date() } ?? false
    }

    mutating func setScheduled(_ scheduled: Bool, now: Date = .now) {
        due = scheduled ? now : nil
        successes = 0
        updatedAt = now
    }

    mutating func rate(recalled: Bool, now: Date = .now, calendar: Calendar = .current) {
        let days = Self.intervalDays
        successes = recalled ? min(max(0, successes), days.count - 1) + 1 : 0
        due = recalled
            ? calendar.date(byAdding: .day, value: days[successes - 1], to: calendar.startOfDay(for: now))
            : now
        updatedAt = now
    }
}

struct CoachPracticeTargetOutcome: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var expression: String
    var recalled: Bool? = nil
}

struct RoleplayTurnAnnotation: Codable, Equatable, Sendable {
    var turnID: UUID
    var grammarCorrection: String?
    var nativeRecast: String?
    var blindspotPattern: String?
}

struct CoachPracticeSession: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var profile: PracticeProfile
    var lastMode: CoachPracticeMode = .realtime
    var turns: [EnglishRoleplayTurn] = []
    var targets: [CoachPracticeTargetOutcome] = []
    var callSeconds: Double = 0
    var isResumable: Bool = true
    var reviewed: Bool = false
    var incompleteTranscript: Bool = false
    var tutorSummary: String? = nil
    var preferredProviderID: UUID? = nil
    var preferredRealtimeModelID: String? = nil
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    var learnerTurnCount: Int {
        turns.filter { $0.speaker == .learner && $0.interrupted != true }.count
    }

    var displayTitle: String {
        let scene = profile.trimmedScene
        return scene.isEmpty ? String(localized: "自由口语练习") : scene
    }

    mutating func mergeSession(_ other: Self) {
        guard id == other.id else { return }
        if other.updatedAt > updatedAt {
            profile = other.profile
            lastMode = other.lastMode
            if let summary = other.tutorSummary, !summary.isEmpty {
                tutorSummary = summary
            }
            preferredProviderID = other.preferredProviderID ?? preferredProviderID
            preferredRealtimeModelID = other.preferredRealtimeModelID ?? preferredRealtimeModelID
            updatedAt = other.updatedAt
        } else if tutorSummary == nil {
            tutorSummary = other.tutorSummary
        }

        callSeconds = max(callSeconds, other.callSeconds)
        reviewed = reviewed || other.reviewed
        incompleteTranscript = incompleteTranscript || other.incompleteTranscript
        if !other.isResumable {
            isResumable = false
        }

        turns = EnglishRoleplayTurn.mergedTranscript(turns, other.turns)

        var targetIndices = Dictionary(targets.indices.map { (targets[$0].id, $0) }, uniquingKeysWith: min)
        for incomingTarget in other.targets {
            if let index = targetIndices[incomingTarget.id] {
                if targets[index].recalled == nil { targets[index].recalled = incomingTarget.recalled }
            } else {
                targetIndices[incomingTarget.id] = targets.count
                targets.append(incomingTarget)
            }
        }
    }
}
