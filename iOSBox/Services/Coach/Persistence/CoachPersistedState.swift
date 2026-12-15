import Foundation

struct CoachPersistedState: Codable, Sendable {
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

        init(_ state: CoachPersistedState) {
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

        func restore(in state: inout CoachPersistedState) {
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

    var hasBackupContent: Bool {
        hasCompletedOnboarding
            || activeLesson != nil
            || !pausedLessons.isEmpty
            || !journalEntries.isEmpty
            || memory != EnglishLearnerMemory()
            || !reviewCards.isEmpty
            || removedReviewCards?.isEmpty == false
            || deletedFreeSessionIDs?.isEmpty == false
            || !freePracticeSessions.isEmpty
    }

    static func normalizedProfile(_ profile: EnglishLearnerProfile) -> EnglishLearnerProfile {
        var result = profile
        result.difficultyAdjustment = min(2, max(-2, profile.difficultyAdjustment))
        return result
    }

    nonisolated static func todayDateKey(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: now)
    }
}
