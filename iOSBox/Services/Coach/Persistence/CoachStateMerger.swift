import Foundation
import FugueCore

enum CoachStateMerger {
    static func merge(local: CoachPersistedState, incoming: CoachPersistedState) -> CoachPersistedState {
        var result = local

        if incoming.hasCompletedOnboarding && !result.hasCompletedOnboarding {
            result.profile = CoachPersistedState.normalizedProfile(incoming.profile)
            result.hasCompletedOnboarding = true
        }
        if let lesson = incoming.activeLesson {
            if result.activeLesson == nil {
                result.activeLesson = lesson
            } else if result.activeLesson?.id == lesson.id {
                result.activeLesson?.mergeLesson(lesson)
            }
        }

        // 1. Weak words & blindspots with tombstones
        let wordDeletes = (result.memory.removedWeakWords ?? [:]).merging(
            incoming.memory.removedWeakWords ?? [:],
            uniquingKeysWith: max
        )
        let patternDeletes = (result.memory.removedPatterns ?? [:]).merging(
            incoming.memory.removedPatterns ?? [:],
            uniquingKeysWith: max
        )
        result.memory.removedWeakWords = wordDeletes.isEmpty ? nil : wordDeletes
        result.memory.removedPatterns = patternDeletes.isEmpty ? nil : patternDeletes
        result.memory.weakWords.removeAll { (wordDeletes[$0.word.lowercased()] ?? .distantPast) >= $0.lastMissedAt }
        result.memory.grammarBlindspots.removeAll { (patternDeletes[$0.pattern.lowercased()] ?? .distantPast) >= $0.updatedAt }

        var wordIndex = Dictionary(
            result.memory.weakWords.indices.map { (result.memory.weakWords[$0].word.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for w in incoming.memory.weakWords where (wordDeletes[w.word.lowercased()] ?? .distantPast) < w.lastMissedAt {
            if let idx = wordIndex[w.word.lowercased()] {
                result.memory.weakWords[idx].missCount = max(result.memory.weakWords[idx].missCount, w.missCount)
                if w.lastMissedAt > result.memory.weakWords[idx].lastMissedAt {
                    result.memory.weakWords[idx].lastMissedAt = w.lastMissedAt
                }
            } else {
                wordIndex[w.word.lowercased()] = result.memory.weakWords.count
                result.memory.weakWords.append(w)
            }
        }
        result.memory.weakWords.sort { $0.lastMissedAt > $1.lastMissedAt }
        if result.memory.weakWords.count > 50 {
            result.memory.weakWords = Array(result.memory.weakWords.prefix(50))
        }

        var patternIndex = Dictionary(
            result.memory.grammarBlindspots.indices.map { (result.memory.grammarBlindspots[$0].pattern.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for g in incoming.memory.grammarBlindspots where (patternDeletes[g.pattern.lowercased()] ?? .distantPast) < g.updatedAt {
            if let idx = patternIndex[g.pattern.lowercased()] {
                result.memory.grammarBlindspots[idx].occurrences = max(
                    result.memory.grammarBlindspots[idx].occurrences,
                    g.occurrences
                )
                if g.updatedAt > result.memory.grammarBlindspots[idx].updatedAt {
                    result.memory.grammarBlindspots[idx].updatedAt = g.updatedAt
                    result.memory.grammarBlindspots[idx].userExample = g.userExample
                    result.memory.grammarBlindspots[idx].nativeFix = g.nativeFix
                }
            } else {
                patternIndex[g.pattern.lowercased()] = result.memory.grammarBlindspots.count
                result.memory.grammarBlindspots.append(g)
            }
        }
        result.memory.grammarBlindspots.sort { $0.updatedAt > $1.updatedAt }
        if result.memory.grammarBlindspots.count > 40 {
            result.memory.grammarBlindspots = Array(result.memory.grammarBlindspots.prefix(40))
        }

        result.memory.mergeVocabulary(incoming.memory.seenChunks)
        if incoming.memory.tutorNotesUpdatedAt.map({ $0 > (result.memory.tutorNotesUpdatedAt ?? .distantPast) }) ??
            (result.memory.tutorNotesUpdatedAt == nil && result.memory.tutorNotes.isEmpty && !incoming.memory.tutorNotes.isEmpty) {
            result.memory.tutorNotesUpdatedAt = incoming.memory.tutorNotesUpdatedAt
            result.memory.tutorNotes = String(incoming.memory.tutorNotes.prefix(600))
        }

        // 2. Journal entries & paused lessons
        var byLesson = Dictionary(
            result.journalEntries.indices.map { (result.journalEntries[$0].lessonID, $0) },
            uniquingKeysWith: min
        )
        for log in incoming.journalEntries {
            if let index = byLesson[log.lessonID] {
                result.journalEntries[index].merge(log)
            } else {
                byLesson[log.lessonID] = result.journalEntries.count
                result.journalEntries.append(log)
            }
        }
        var alternatives = result.pausedLessons + incoming.pausedLessons
        if let other = incoming.activeLesson, other.id != result.activeLesson?.id {
            alternatives.append(other)
        }
        var saved: [UUID: EnglishDailyLesson] = [:]
        for var other in alternatives {
            if other.id == result.activeLesson?.id {
                result.activeLesson?.mergeLesson(other)
                continue
            }
            if let existing = saved[other.id] { other.mergeLesson(existing) }
            let index = byLesson[other.id]
            other.reconcile(with: index.map { result.journalEntries[$0] })
            if let index { other.update(&result.journalEntries[index]) }
            result.memory.mergeVocabulary(other.vocabulary)
            saved[other.id] = other
        }
        result.pausedLessons = saved.values.filter(\.hasUnfinishedPractice)
            .sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
        result.journalEntries.sort { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
        reconcileLearningFacts(in: &result)

        // 3. Cross-provider SRS Review Cards (with tombstones)
        let cardDeletes = (result.removedReviewCards ?? [:]).merging(
            incoming.removedReviewCards ?? [:],
            uniquingKeysWith: max
        )
        result.removedReviewCards = cardDeletes.isEmpty ? nil : cardDeletes
        result.reviewCards.removeAll { (cardDeletes[$0.dedupeKey] ?? .distantPast) >= $0.updatedAt }
        var cardIndex = Dictionary(
            result.reviewCards.indices.map { (result.reviewCards[$0].dedupeKey, $0) },
            uniquingKeysWith: min
        )
        for incomingCard in incoming.reviewCards where (cardDeletes[incomingCard.dedupeKey] ?? .distantPast) < incomingCard.updatedAt {
            let key = incomingCard.dedupeKey
            if let idx = cardIndex[key] {
                if incomingCard.updatedAt > result.reviewCards[idx].updatedAt {
                    result.reviewCards[idx] = incomingCard
                } else if result.reviewCards[idx].successes < incomingCard.successes &&
                            incomingCard.updatedAt == result.reviewCards[idx].updatedAt {
                    result.reviewCards[idx].successes = incomingCard.successes
                    result.reviewCards[idx].due = incomingCard.due
                }
            } else {
                cardIndex[key] = result.reviewCards.count
                result.reviewCards.append(incomingCard)
            }
        }
        result.reviewCards.sort { ($0.updatedAt, $0.id.uuidString) > ($1.updatedAt, $1.id.uuidString) }

        // 4. Multi-language Free Practice Sessions (with tombstones)
        let sessionDeletes = (result.deletedFreeSessionIDs ?? [:]).merging(
            incoming.deletedFreeSessionIDs ?? [:],
            uniquingKeysWith: max
        )
        result.deletedFreeSessionIDs = sessionDeletes.isEmpty ? nil : sessionDeletes
        result.freePracticeSessions.removeAll { (sessionDeletes[$0.id.uuidString] ?? .distantPast) >= $0.updatedAt }
        var sessionIndex = Dictionary(
            result.freePracticeSessions.indices.map { (result.freePracticeSessions[$0].id, $0) },
            uniquingKeysWith: min
        )
        for incomingSession in incoming.freePracticeSessions where (sessionDeletes[incomingSession.id.uuidString] ?? .distantPast) < incomingSession.updatedAt {
            if let idx = sessionIndex[incomingSession.id] {
                result.freePracticeSessions[idx].mergeSession(incomingSession)
            } else {
                sessionIndex[incomingSession.id] = result.freePracticeSessions.count
                result.freePracticeSessions.append(incomingSession)
            }
        }
        result.freePracticeSessions.sort { ($0.updatedAt, $0.id.uuidString) > ($1.updatedAt, $1.id.uuidString) }

        // 5. Recent topics
        for title in incoming.recentTopicTitles where result.recentTopicTitles.count < 20 && !result.recentTopicTitles.contains(title) {
            result.recentTopicTitles.append(title)
        }
        if result.recentTopicTitles.count > 20 {
            result.recentTopicTitles = Array(result.recentTopicTitles.prefix(20))
        }

        return result
    }

    static func reconcile(
        _ lesson: inout EnglishDailyLesson,
        journal: inout [EnglishStudyLogEntry],
        memory: inout EnglishLearnerMemory
    ) {
        let index = journal.firstIndex { $0.lessonID == lesson.id }
        lesson.reconcile(with: index.map { journal[$0] })
        if let index { lesson.update(&journal[index]) }
        memory.mergeVocabulary(lesson.vocabulary, preferIncoming: true)
    }

    static func reconcileLearningFacts(in state: inout CoachPersistedState) {
        let used = Set(state.journalEntries.flatMap { $0.recordedPractice.usedPhrases }.map { $0.lowercased() })
        var known = Set(state.memory.seenChunks.map { $0.phrase.lowercased() })
        for entry in state.journalEntries {
            for phrase in entry.newChunks where state.memory.seenChunks.count < 120 && known.insert(phrase.lowercased()).inserted {
                state.memory.seenChunks.append(
                    EnglishEncounteredChunk(
                        id: UUID(contentOf: Data(phrase.lowercased().utf8)),
                        phrase: phrase,
                        phonetic: "",
                        meaningZh: "",
                        sampleSentence: ""
                    )
                )
            }
            if state.memory.seenChunks.count >= 120 { break }
        }
        for index in state.memory.seenChunks.indices where used.contains(state.memory.seenChunks[index].phrase.lowercased()) {
            state.memory.seenChunks[index].usedIndependently = true
        }
        if var lesson = state.activeLesson {
            reconcile(&lesson, journal: &state.journalEntries, memory: &state.memory)
            state.activeLesson = lesson
        }
    }
}
