import Foundation

@MainActor
@Observable
final class CoachReviewCardStore {
    var reviewCards: [CoachReviewCard] = []
    var removedReviewCards: [String: Date]? = nil

    func install(from state: CoachPersistedState) {
        reviewCards = state.reviewCards
        removedReviewCards = state.removedReviewCards
    }

    func dueCards(forLanguage language: String? = nil, limit: Int = 2, now: Date = .now) -> [CoachReviewCard] {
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

    @discardableResult
    func upsert(_ card: CoachReviewCard, scheduleImmediately: Bool = false, now: Date = .now) -> Bool {
        let key = card.dedupeKey
        guard !card.expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        removedReviewCards?.removeValue(forKey: key)
        if let idx = reviewCards.firstIndex(where: { $0.dedupeKey == key }) {
            if (!card.note.isEmpty && card.note != reviewCards[idx].note)
                || (!card.quote.isEmpty && card.quote != reviewCards[idx].quote) {
                reviewCards[idx].updatedAt = max(reviewCards[idx].updatedAt, now)
            }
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
        return true
    }

    @discardableResult
    func promoteChunk(_ chunk: EnglishLessonChunk, sourceSessionID: UUID?, now: Date = .now) -> Bool {
        let card = CoachReviewCard(
            id: chunk.id,
            language: "en",
            expression: chunk.phrase,
            quote: chunk.nativeExample,
            note: [chunk.meaningZh, chunk.usageTip].filter { !$0.isEmpty }.joined(separator: " · "),
            sourceSessionID: sourceSessionID,
            due: now,
            successes: 0,
            updatedAt: now
        )
        return upsert(card, scheduleImmediately: true, now: now)
    }

    @discardableResult
    func setScheduled(_ scheduled: Bool, cardID: UUID, now: Date = .now) -> Bool {
        guard let idx = reviewCards.firstIndex(where: { $0.id == cardID }) else { return false }
        reviewCards[idx].setScheduled(scheduled, now: now)
        return true
    }

    @discardableResult
    func rate(
        cardID: UUID,
        recalled: Bool,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Bool {
        guard let idx = reviewCards.firstIndex(where: { $0.id == cardID }) else { return false }
        reviewCards[idx].rate(recalled: recalled, now: now, calendar: calendar)
        return true
    }

    @discardableResult
    func remove(id: UUID, now: Date = .now) -> Bool {
        guard let card = reviewCards.first(where: { $0.id == id }) else { return false }
        if removedReviewCards == nil { removedReviewCards = [:] }
        removedReviewCards?[card.dedupeKey] = now
        reviewCards.removeAll { $0.id == id }
        return true
    }
}
