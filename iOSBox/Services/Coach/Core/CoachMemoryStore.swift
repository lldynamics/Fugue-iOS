import Foundation

@MainActor
@Observable
final class CoachMemoryStore {
    var hasCompletedOnboarding: Bool = false
    var profile: EnglishLearnerProfile = EnglishLearnerProfile() {
        didSet {
            if !suppressAutosave {
                onProfileChanged?()
            }
        }
    }
    var memory: EnglishLearnerMemory = EnglishLearnerMemory()

    @ObservationIgnored var suppressAutosave = false
    @ObservationIgnored var onProfileChanged: (() -> Void)?

    func install(from state: CoachPersistedState) {
        hasCompletedOnboarding = state.hasCompletedOnboarding
        profile = CoachPersistedState.normalizedProfile(state.profile)
        memory = state.memory
    }

    func recordWeakWord(_ word: String, heardAs: String? = nil, now: Date = Date()) {
        let lower = word.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return }
        let cleanHeard = heardAs?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let idx = memory.weakWords.firstIndex(where: { $0.word.lowercased() == lower }) {
            memory.weakWords[idx].missCount = min(Int.max - 1, max(0, memory.weakWords[idx].missCount)) + 1
            memory.weakWords[idx].lastMissedAt = now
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
                    lastMissedAt: now
                ),
                at: 0
            )
            if memory.weakWords.count > 50 {
                memory.weakWords = Array(memory.weakWords.prefix(50))
            }
        }
    }

    @discardableResult
    func removeWeakWord(id: UUID, now: Date = Date()) -> Bool {
        guard let word = memory.weakWords.first(where: { $0.id == id })?.word.lowercased() else { return false }
        if memory.removedWeakWords == nil { memory.removedWeakWords = [:] }
        memory.removedWeakWords?[word] = now
        memory.weakWords.removeAll { $0.id == id }
        return true
    }

    func recordGrammarBlindspot(pattern: String, userExample: String, nativeFix: String, now: Date = Date()) {
        Self.recordGrammarBlindspot(pattern: pattern, userExample: userExample, nativeFix: nativeFix, in: &memory, now: now)
    }

    static func recordGrammarBlindspot(
        pattern: String,
        userExample: String,
        nativeFix: String,
        in memory: inout EnglishLearnerMemory,
        now: Date = Date()
    ) {
        let normalized = pattern.lowercased()
        if let idx = memory.grammarBlindspots.firstIndex(where: { $0.pattern.lowercased() == normalized }) {
            memory.grammarBlindspots[idx].occurrences = min(Int.max - 1, max(0, memory.grammarBlindspots[idx].occurrences)) + 1
            memory.grammarBlindspots[idx].userExample = String(userExample.prefix(200))
            memory.grammarBlindspots[idx].nativeFix = String(nativeFix.prefix(200))
            memory.grammarBlindspots[idx].updatedAt = now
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

    @discardableResult
    func removeGrammarBlindspot(id: UUID, now: Date = Date()) -> Bool {
        guard let pattern = memory.grammarBlindspots.first(where: { $0.id == id })?.pattern.lowercased() else { return false }
        if memory.removedPatterns == nil { memory.removedPatterns = [:] }
        memory.removedPatterns?[pattern] = now
        memory.grammarBlindspots.removeAll { $0.id == id }
        return true
    }

    func updateTutorNotes(_ notes: String, now: Date = Date()) {
        memory.tutorNotesUpdatedAt = now
        memory.tutorNotes = String(notes.prefix(600))
    }
}
