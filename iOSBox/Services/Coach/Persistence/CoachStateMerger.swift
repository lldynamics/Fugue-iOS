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
        mergeTombstoned(
            &result.memory.weakWords, incoming: incoming.memory.weakWords,
            deletes: &result.memory.removedWeakWords, incomingDeletes: incoming.memory.removedWeakWords,
            key: { $0.word.lowercased() }, updatedAt: \.lastMissedAt
        ) { existing, item in
            existing.missCount = max(existing.missCount, item.missCount)
            if item.lastMissedAt > existing.lastMissedAt { existing.lastMissedAt = item.lastMissedAt }
        }
        result.memory.weakWords.sort { $0.lastMissedAt > $1.lastMissedAt }
        if result.memory.weakWords.count > 50 { result.memory.weakWords.removeSubrange(50...) }

        mergeTombstoned(
            &result.memory.grammarBlindspots, incoming: incoming.memory.grammarBlindspots,
            deletes: &result.memory.removedPatterns, incomingDeletes: incoming.memory.removedPatterns,
            key: { $0.pattern.lowercased() }, updatedAt: \.updatedAt
        ) { existing, item in
            existing.occurrences = max(existing.occurrences, item.occurrences)
            if item.updatedAt > existing.updatedAt {
                existing.updatedAt = item.updatedAt
                existing.userExample = item.userExample
                existing.nativeFix = item.nativeFix
            }
        }
        result.memory.grammarBlindspots.sort { $0.updatedAt > $1.updatedAt }
        if result.memory.grammarBlindspots.count > 40 { result.memory.grammarBlindspots.removeSubrange(40...) }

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
        mergeTombstoned(
            &result.reviewCards, incoming: incoming.reviewCards,
            deletes: &result.removedReviewCards, incomingDeletes: incoming.removedReviewCards,
            key: \.dedupeKey, updatedAt: \.updatedAt
        ) { existing, item in
            if item.updatedAt > existing.updatedAt {
                existing = item
            } else if existing.successes < item.successes && item.updatedAt == existing.updatedAt {
                existing.successes = item.successes
                existing.due = item.due
            }
        }
        result.reviewCards.sort { ($0.updatedAt, $0.id.uuidString) > ($1.updatedAt, $1.id.uuidString) }

        // 4. Multi-language Free Practice Sessions (with tombstones)
        mergeTombstoned(
            &result.freePracticeSessions, incoming: incoming.freePracticeSessions,
            deletes: &result.deletedFreeSessionIDs, incomingDeletes: incoming.deletedFreeSessionIDs,
            key: { $0.id.uuidString }, updatedAt: \.updatedAt
        ) { existing, item in
            existing.mergeSession(item)
        }
        result.freePracticeSessions.sort { ($0.updatedAt, $0.id.uuidString) > ($1.updatedAt, $1.id.uuidString) }

        // 5. Recent topics
        var seenTopics = Set(result.recentTopicTitles)
        for title in incoming.recentTopicTitles where result.recentTopicTitles.count < 20 && seenTopics.insert(title).inserted {
            result.recentTopicTitles.append(title)
        }
        if result.recentTopicTitles.count > 20 { result.recentTopicTitles.removeSubrange(20...) }

        return result
    }

    private static func mergeTombstoned<Item>(
        _ local: inout [Item],
        incoming: [Item],
        deletes: inout [String: Date]?,
        incomingDeletes: [String: Date]?,
        key: (Item) -> String,
        updatedAt: (Item) -> Date,
        merge: (inout Item, Item) -> Void
    ) {
        let mergedDeletes = (deletes ?? [:]).merging(incomingDeletes ?? [:], uniquingKeysWith: max)
        deletes = mergedDeletes.isEmpty ? nil : mergedDeletes
        local.removeAll { (mergedDeletes[key($0)] ?? .distantPast) >= updatedAt($0) }
        var indexByKey = Dictionary(local.indices.map { (key(local[$0]), $0) }, uniquingKeysWith: min)
        for item in incoming {
            let itemKey = key(item)
            guard (mergedDeletes[itemKey] ?? .distantPast) < updatedAt(item) else { continue }
            if let idx = indexByKey[itemKey] {
                merge(&local[idx], item)
            } else {
                indexByKey[itemKey] = local.count
                local.append(item)
            }
        }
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
        outer: for entry in state.journalEntries {
            for phrase in entry.newChunks {
                if state.memory.seenChunks.count >= 120 { break outer }
                let lowered = phrase.lowercased()
                guard known.insert(lowered).inserted else { continue }
                state.memory.seenChunks.append(
                    EnglishEncounteredChunk(
                        id: UUID(contentOf: Data(lowered.utf8)),
                        phrase: phrase, phonetic: "", meaningZh: "", sampleSentence: ""
                    )
                )
            }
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
