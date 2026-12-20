import Foundation

/// Identifiers let two devices combine distinct attempts without counting a replay twice.
struct EnglishLessonPractice: Codable, Equatable, Sendable {
    var drillScores: [String: Int] = [:]
    var learnerTurnIDs: [UUID] = []
    var usedPhrases: [String] = []

    mutating func record(score: Int, for drillID: UUID) {
        drillScores[drillID.uuidString] = max(drillScores[drillID.uuidString] ?? 0, score)
    }

    mutating func addTurns(_ ids: [UUID], phrases: [String]) {
        learnerTurnIDs = Set(learnerTurnIDs).union(ids).sorted { $0.uuidString < $1.uuidString }
        usedPhrases = Self.uniquePhrases((usedPhrases + phrases).sorted())
    }

    mutating func merge(_ other: Self) {
        drillScores.merge(other.drillScores, uniquingKeysWith: max)
        addTurns(other.learnerTurnIDs, phrases: other.usedPhrases)
    }

    func average(including legacy: EnglishStudyLogEntry?) -> Int? {
        let scores = drillScores.values.filter { (0...100).contains($0) }
        if let legacy, legacy.shadowingCompletedCount > scores.count { return legacy.averagePronunciationScore }
        guard !scores.isEmpty else { return nil }
        return Int((scores.reduce(0.0) { $0 + Double($1) } / Double(scores.count)).rounded())
    }

    static func uniquePhrases(_ phrases: [String]) -> [String] {
        var keys = Set<String>()
        return phrases.filter { !$0.isEmpty && keys.insert($0.lowercased()).inserted }
    }

    /// Whole words in the learner's own utterance. A tutor's example or recast is never evidence.
    static func phrases(in utterance: String, from targets: [String]) -> [String] {
        func words(_ text: String) -> String {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        }
        let sentence = " " + words(utterance) + " "
        return uniquePhrases(targets.filter {
            let phrase = words($0)
            return !phrase.isEmpty && sentence.contains(" " + phrase + " ")
        })
    }
}

extension EnglishStudyLogEntry {
    var recordedPractice: EnglishLessonPractice {
        if let practice { return practice }
        // Older logs retained totals and a few learner quotes, but no individual drill or turn IDs.
        var recovered = EnglishLessonPractice()
        recovered.addTurns([], phrases: recastPairs.flatMap { EnglishLessonPractice.phrases(in: $0.learnerSaid, from: newChunks) })
        return recovered
    }

    mutating func include(_ evidence: EnglishLessonPractice) {
        averagePronunciationScore = evidence.average(including: self)
        shadowingCompletedCount = max(shadowingCompletedCount, evidence.drillScores.count)
        spokenTurnCount = max(spokenTurnCount, evidence.learnerTurnIDs.count)
        practice = evidence
    }

    mutating func merge(_ other: Self) {
        var facts = recordedPractice
        facts.merge(other.recordedPractice)
        // Keep the original check-in and the most recently edited summary independently.
        let edited = summaryUpdatedAt ?? createdAt
        let otherEdited = other.summaryUpdatedAt ?? other.createdAt
        if (otherEdited, other.tutorSummary) > (edited, tutorSummary) { tutorSummary = other.tutorSummary }
        summaryUpdatedAt = max(edited, otherEdited)
        if (other.createdAt, other.id.uuidString) < (createdAt, id.uuidString) {
            id = other.id
            dateKey = other.dateKey
            createdAt = other.createdAt
        }
        if (other.shadowingCompletedCount, other.averagePronunciationScore ?? -1) >
            (shadowingCompletedCount, averagePronunciationScore ?? -1) {
            shadowingCompletedCount = other.shadowingCompletedCount
            averagePronunciationScore = other.averagePronunciationScore
        }
        spokenTurnCount = max(spokenTurnCount, other.spokenTurnCount)
        newChunks = EnglishLessonPractice.uniquePhrases(newChunks + other.newChunks)
        addRecasts(other.recastPairs)
        include(facts)
    }

    mutating func addRecasts(_ additions: [EnglishRecastPair]) {
        for pair in additions where recastPairs.count < 6 {
            if !recastPairs.contains(where: { $0.learnerSaid == pair.learnerSaid && $0.nativeVersion == pair.nativeVersion }) {
                recastPairs.append(pair)
            }
        }
    }
}

extension EnglishDailyLesson {
    var journalSummary: String {
        if completedDrillCount == 0 && learnerTurnCount == 0 {
            return String(localized: "本课见过 \(chunks.count) 个表达。尚无跟读或实战对话记录。")
        }
        return String(localized: "已完成《\(title)》练习：跟读 \(completedDrillCount) 句，实战开口 \(learnerTurnCount) 轮，独立用过 \(activatedPhrases.count) 个目标表达。")
    }

    mutating func reconcile(with entry: EnglishStudyLogEntry?) {
        archivedEntry = entry
        if let entry {
            isCompleted = true
            let scores = entry.recordedPractice.drillScores
            for index in drills.indices {
                if let score = scores[drills[index].id.uuidString] {
                    drills[index].bestScore = max(score, drills[index].bestScore ?? 0)
                }
            }
        }
        let targets = chunks.map(\.phrase)
        for index in roleplayTurns.indices where roleplayTurns[index].speaker == .learner {
            roleplayTurns[index].usedTargetPhrases = roleplayTurns[index].interrupted == true ? []
                : EnglishLessonPractice.phrases(in: roleplayTurns[index].text, from: targets)
        }
        activatedPhrases = practice.usedPhrases
    }

    mutating func mergeLesson(_ other: Self) {
        let incoming = Dictionary(other.drills.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in drills.indices {
            guard let remote = incoming[drills[index].id] else { continue }
            let local = drills[index]
            let localRank = (local.lastAttemptAt ?? .distantPast, local.bestScore ?? -1, local.lastSpokenTranscript ?? "")
            let remoteRank = (remote.lastAttemptAt ?? .distantPast, remote.bestScore ?? -1, remote.lastSpokenTranscript ?? "")
            if remoteRank > localRank { drills[index] = remote }
            drills[index].bestScore = [local.bestScore, remote.bestScore].compactMap { $0 }.max()
            if local.lastSpokenTranscript == remote.lastSpokenTranscript, drills[index].aiCoachFeedback == nil {
                drills[index].aiCoachFeedback = local.aiCoachFeedback ?? remote.aiCoachFeedback
            }
        }
        roleplayTurns = EnglishRoleplayTurn.mergedTranscript(roleplayTurns, other.roleplayTurns)
        isCompleted = isCompleted || other.isCompleted
    }

    var vocabulary: [EnglishEncounteredChunk] {
        let used = Set(activatedPhrases.map { $0.lowercased() })
        return chunks.map {
            EnglishEncounteredChunk(id: $0.id, phrase: $0.phrase, phonetic: $0.phonetic, meaningZh: $0.meaningZh,
                                    sampleSentence: $0.nativeExample, usedIndependently: used.contains($0.phrase.lowercased()))
        }
    }

    func update(_ entry: inout EnglishStudyLogEntry) {
        let facts = practice
        entry.include(facts)
        entry.newChunks = EnglishLessonPractice.uniquePhrases(entry.newChunks + chunks.map(\.phrase))
        let recasts: [EnglishRecastPair] = roleplayTurns.compactMap { turn in
            guard turn.speaker == .learner, turn.interrupted != true, let recast = turn.nativeRecast, !recast.isEmpty,
                  recast.lowercased() != turn.text.lowercased() else { return nil }
            return EnglishRecastPair(id: turn.id, learnerSaid: turn.text, nativeVersion: recast, note: turn.grammarCorrection ?? "")
        }
        entry.addRecasts(recasts)
    }
}

extension EnglishRoleplayTurn {
    // Keep each exchange in its recorded order even when archive timestamps have only second precision.
    static func mergedTranscript(_ local: [Self], _ remote: [Self]) -> [Self] {
        let localIDs = local.map(\.id)
        let remoteIDs = remote.map(\.id)
        let remoteFirst = remoteIDs.count != localIDs.count ? remoteIDs.count > localIDs.count :
            remoteIDs.lexicographicallyPrecedes(localIDs) { $0.uuidString < $1.uuidString }
        let primary = remoteFirst ? remote : local
        let secondary = remoteFirst ? local : remote
        let secondaryMap = Dictionary(secondary.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<UUID>()
        return (primary + secondary).compactMap { item -> Self? in
            guard seen.insert(item.id).inserted else { return nil }
            var merged = item
            if let peer = secondaryMap[item.id] {
                if (merged.grammarCorrection?.isEmpty != false), let c = peer.grammarCorrection, !c.isEmpty {
                    merged.grammarCorrection = c
                }
                if (merged.nativeRecast?.isEmpty != false), let r = peer.nativeRecast, !r.isEmpty {
                    merged.nativeRecast = r
                }
                if (merged.blindspotPattern?.isEmpty != false), let b = peer.blindspotPattern, !b.isEmpty {
                    merged.blindspotPattern = b
                }
                merged.usedTargetPhrases = EnglishLessonPractice.uniquePhrases(merged.usedTargetPhrases + peer.usedTargetPhrases)
                // Older archives omit this flag. An explicit completed reply wins over a pending copy.
                if peer.awaitingTutorReply == false || merged.awaitingTutorReply == nil {
                    merged.awaitingTutorReply = peer.awaitingTutorReply
                }
                if peer.interrupted == true { merged.interrupted = true }
            }
            return merged
        }.sorted { $0.createdAt < $1.createdAt }
    }
}

extension EnglishLearnerMemory {
    mutating func mergeVocabulary(_ incoming: [EnglishEncounteredChunk], preferIncoming: Bool = false) {
        var known = Dictionary(seenChunks.indices.map { (seenChunks[$0].phrase.lowercased(), $0) }, uniquingKeysWith: min)
        for item in incoming {
            let key = item.phrase.lowercased()
            if let index = known[key] {
                if item.usedIndependently == true { seenChunks[index].usedIndependently = true }
            } else if preferIncoming || seenChunks.count < 120 {
                known[key] = seenChunks.count
                seenChunks.append(item)
            }
        }
        if preferIncoming {
            let recent = Set(incoming.map { $0.phrase.lowercased() })
            seenChunks = seenChunks.filter { recent.contains($0.phrase.lowercased()) } +
                seenChunks.filter { !recent.contains($0.phrase.lowercased()) }
        }
        seenChunks = Array(seenChunks.prefix(120))
    }
}
