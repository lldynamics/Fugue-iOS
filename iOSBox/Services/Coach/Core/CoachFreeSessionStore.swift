import Foundation

@MainActor
@Observable
final class CoachFreeSessionStore {
    var freePracticeSessions: [CoachPracticeSession] = []
    var deletedFreeSessionIDs: [String: Date]? = nil

    func install(from state: CoachPersistedState) {
        freePracticeSessions = state.freePracticeSessions
        deletedFreeSessionIDs = state.deletedFreeSessionIDs
    }

    var resumableFreeSession: CoachPracticeSession? {
        freePracticeSessions
            .filter { $0.isResumable && ($0.learnerTurnCount > 0 || !$0.turns.isEmpty) }
            .max { $0.updatedAt < $1.updatedAt }
    }

    func session(id: UUID) -> CoachPracticeSession? {
        freePracticeSessions.first { $0.id == id }
    }

    static func matchedTargets(in text: String, targets: [String]) -> [String] {
        var results = EnglishLessonPractice.phrases(in: text, from: targets)
        var seenLower = Set(results.map { $0.lowercased() })
        var lazyLowerText: String?
        // Support CJK languages that lack ASCII whitespace word boundaries.
        for target in targets where !target.isEmpty && target.unicodeScalars.contains(where: { $0.value > 0x2E80 }) {
            let lowerText = lazyLowerText ?? { let s = text.lowercased(); lazyLowerText = s; return s }()
            let lowerTarget = target.lowercased()
            if lowerText.contains(lowerTarget), seenLower.insert(lowerTarget).inserted {
                results.append(target)
            }
        }
        return EnglishLessonPractice.uniquePhrases(results)
    }

    func createSession(
        profile: PracticeProfile, mode: CoachPracticeMode, dueCards: [CoachReviewCard],
        preferredProviderID: UUID? = nil, preferredRealtimeModelID: String? = nil,
        initialTutorGreeting: String? = nil, now: Date = Date()
    ) -> CoachPracticeSession {
        let outcomes = dueCards.map { CoachPracticeTargetOutcome(id: $0.id, expression: $0.expression, recalled: nil) }
        var initialTurns: [EnglishRoleplayTurn] = []
        if let greeting = initialTutorGreeting?.trimmingCharacters(in: .whitespacesAndNewlines), !greeting.isEmpty {
            initialTurns.append(EnglishRoleplayTurn(speaker: .tutor, text: greeting, createdAt: now))
        }
        let session = CoachPracticeSession(
            profile: profile, lastMode: mode, turns: initialTurns, targets: outcomes, isResumable: true,
            preferredProviderID: preferredProviderID, preferredRealtimeModelID: preferredRealtimeModelID,
            createdAt: now, updatedAt: now
        )
        freePracticeSessions.insert(session, at: 0)
        sortSessions()
        return session
    }

    @discardableResult
    func syncRealtimeLines(
        sessionID: UUID, lines: [LiveVoiceLine], addedCallSeconds: Double = 0,
        incomplete: Bool = false, tapToTalk: Bool? = nil, ending: Bool = false, now: Date = Date()
    ) -> Bool {
        guard let sIdx = freePracticeSessions.firstIndex(where: { $0.id == sessionID }) else { return false }
        var session = freePracticeSessions[sIdx]
        session.lastMode = .realtime
        if let tapToTalk { session.profile.tapToTalk = tapToTalk }
        if incomplete { session.incompleteTranscript = true }
        if addedCallSeconds > 0 { session.callSeconds = max(session.callSeconds, addedCallSeconds) }

        let targetStrings = session.targets.map(\.expression)
        var byID = Dictionary(session.turns.indices.map { (session.turns[$0].id, $0) }, uniquingKeysWith: min)
        for line in lines where line.isFinal || line.interrupted || ending {
            let clean = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let speaker: EnglishRoleplayTurn.Speaker = line.role == .user ? .learner : .tutor
            let matched = speaker == .learner && line.isConfirmed ? Self.matchedTargets(in: clean, targets: targetStrings) : []
            if !line.isFinal { session.incompleteTranscript = true }
            let interrupted = line.isConfirmed ? nil : true
            if let idx = byID[line.id] {
                session.turns[idx].text = clean
                session.turns[idx].usedTargetPhrases = matched
                session.turns[idx].interrupted = interrupted
            } else {
                byID[line.id] = session.turns.count
                session.turns.append(EnglishRoleplayTurn(
                    id: line.id, speaker: speaker, text: clean, usedTargetPhrases: matched,
                    interrupted: interrupted, createdAt: line.startedAt
                ))
            }
        }
        if session.turns.count > 1 {
            session.turns = session.turns.enumerated()
                .sorted { $0.element.createdAt != $1.element.createdAt ? $0.element.createdAt < $1.element.createdAt : $0.offset < $1.offset }
                .map(\.element)
        }
        guard session != freePracticeSessions[sIdx] else { return false }
        session.updatedAt = now
        freePracticeSessions[sIdx] = session
        return true
    }

    @discardableResult
    func ensureOpeningGreeting(sessionID: UUID, greeting: String, now: Date = Date()) -> Bool {
        guard let sIdx = freePracticeSessions.firstIndex(where: { $0.id == sessionID }) else { return false }
        var session = freePracticeSessions[sIdx]
        guard session.turns.isEmpty else { return false }
        let trimmed = greeting.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        session.lastMode = .turnBased
        session.turns.append(EnglishRoleplayTurn(speaker: .tutor, text: trimmed, createdAt: now))
        session.updatedAt = now
        freePracticeSessions[sIdx] = session
        return true
    }

    @discardableResult
    func applyReview(
        sessionID: UUID,
        annotations: [RoleplayTurnAnnotation],
        newCards: [CoachReviewCard],
        summary: String?,
        markCompleted: Bool = true,
        now: Date = Date(),
        recordBlindspot: (_ pattern: String, _ userExample: String, _ nativeFix: String) -> Void,
        upsertCard: (_ card: CoachReviewCard) -> Void
    ) -> Bool {
        guard let sIdx = freePracticeSessions.firstIndex(where: { $0.id == sessionID }) else { return false }
        var session = freePracticeSessions[sIdx]
        let map = Dictionary(annotations.map { ($0.turnID, $0) }, uniquingKeysWith: { first, _ in first })
        for idx in session.turns.indices where session.turns[idx].speaker == .learner && session.turns[idx].interrupted != true {
            guard let note = map[session.turns[idx].id] else { continue }
            if let corr = note.grammarCorrection, !corr.isEmpty { session.turns[idx].grammarCorrection = corr }
            if let recast = note.nativeRecast, !recast.isEmpty { session.turns[idx].nativeRecast = recast }
            if let pattern = note.blindspotPattern, !pattern.isEmpty {
                session.turns[idx].blindspotPattern = pattern
                if session.profile.language == "en", let recast = note.nativeRecast, !recast.isEmpty {
                    recordBlindspot(pattern, session.turns[idx].text, recast)
                }
            }
        }
        if !annotations.isEmpty || !newCards.isEmpty { session.reviewed = true }
        if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty { session.tutorSummary = summary }
        if markCompleted { session.isResumable = false }
        session.updatedAt = now
        freePracticeSessions[sIdx] = session

        for var card in newCards {
            card.sourceSessionID = sessionID
            upsertCard(card)
        }
        return true
    }

    @discardableResult
    func finishPaused(sessionID: UUID, now: Date = Date()) -> Bool {
        guard let sIdx = freePracticeSessions.firstIndex(where: { $0.id == sessionID }) else { return false }
        freePracticeSessions[sIdx].isResumable = false
        freePracticeSessions[sIdx].updatedAt = now
        return true
    }

    func deleteSession(id: UUID, now: Date = Date()) {
        if deletedFreeSessionIDs == nil { deletedFreeSessionIDs = [:] }
        deletedFreeSessionIDs?[id.uuidString] = now
        freePracticeSessions.removeAll { $0.id == id }
    }

    func sortSessions() {
        freePracticeSessions.sort { ($0.updatedAt, $0.id.uuidString) > ($1.updatedAt, $1.id.uuidString) }
    }
}
