import Foundation
import FugueCore

/// One self-assessment history per exercise. The answer draft and tutor conversation remain separate.
struct StudyReview: Codable, Equatable, Identifiable {
    enum Result: String, Codable, CaseIterable {
        case independent, withHint, missed
    }

    struct Attempt: Codable, Equatable, Identifiable {
        var id = UUID()
        let result: Result
        let recordedAt: TimeInterval
        let dueAt: TimeInterval
        var answer: String?
        var explanation: String?
    }

    let question: String
    /// Language-independent key for default exercises so cross-locale sync merges one card.
    var stableKey: String? = nil
    private(set) var attempts: [Attempt] = []
    var mergeKey: String { stableKey ?? question }
    var id: String { mergeKey }
    var due: Date { attempts.last.map { Date(timeIntervalSince1970: $0.dueAt) } ?? .distantFuture }

    private enum CodingKeys: String, CodingKey { case question, stableKey, attempts }

    private struct LossyAttemptArray: Decodable {
        let elements: [Attempt]
        private struct Ignored: Decodable {}
        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            var items: [Attempt] = []
            while !container.isAtEnd {
                if let attempt = try? container.decode(Attempt.self),
                   attempt.recordedAt.isFinite, attempt.dueAt.isFinite {
                    items.append(attempt)
                } else {
                    _ = try? container.decode(Ignored.self)
                }
            }
            elements = items
        }
    }

    init(question: String, stableKey: String? = nil) {
        self.question = question
        self.stableKey = (stableKey == question) ? nil : stableKey
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decode(String.self, forKey: .question)
        let decodedKey = try? c.decodeIfPresent(String.self, forKey: .stableKey)
        stableKey = (decodedKey?.isEmpty == false && decodedKey != question) ? decodedKey : nil
        attempts = (try? c.decodeIfPresent(LossyAttemptArray.self, forKey: .attempts))?.elements ?? []
    }

    func count(_ result: Result) -> Int {
        attempts.count { $0.result == result }
    }

    mutating func record(_ result: Result, at date: Date, calendar: Calendar, answer: String? = nil, explanation: String? = nil) {
        let intervals = CoachReviewCard.intervalDays
        let streak = attempts.reversed().prefix { $0.result == .independent }.count
        let days = result == .independent ? intervals[min(streak, intervals.count - 1)] : 1
        let due = calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: date)) ?? date
        let lastRecorded = attempts.last?.recordedAt
        let floor = (lastRecorded?.isFinite == true ? lastRecorded!.nextUp : -Double.infinity)
        let candidate = max(date.timeIntervalSince1970, floor)
        let time = candidate.isFinite ? candidate : date.timeIntervalSince1970
        let dueTime = due.timeIntervalSince1970
        guard time.isFinite, dueTime.isFinite else { return }
        attempts.append(Attempt(result: result, recordedAt: time, dueAt: dueTime,
                                answer: answer.map { String($0.prefix(2000)) },
                                explanation: explanation.map { String($0.prefix(2000)) }))
    }

    var sanitized: Self? {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= StudyCheckpoint.maximumFieldLength else { return nil }
        let cleanKey = stableKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanKey, cleanKey.count > StudyCheckpoint.maximumFieldLength + 64 { return nil }
        var copy = Self(question: trimmed, stableKey: cleanKey?.isEmpty == false ? cleanKey : nil)
        copy.attempts = attempts.filter { $0.recordedAt.isFinite && $0.dueAt.isFinite }
        return copy
    }

    /// Two devices may rate the same exercise offline. A newer title or status must not discard either rating.
    static func merge(_ lhs: [Self], _ rhs: [Self]) -> [Self] {
        var cards = [String: Self]()
        for raw in lhs + rhs {
            guard let card = raw.sanitized else { continue }
            if var saved = cards[card.mergeKey] {
                var seen = Set(saved.attempts.map(\.id))
                saved.attempts.append(contentsOf: card.attempts.filter { seen.insert($0.id).inserted })
                saved.attempts.sort { ($0.recordedAt, $0.id.uuidString) < ($1.recordedAt, $1.id.uuidString) }
                cards[card.mergeKey] = saved
            } else {
                cards[card.mergeKey] = card
            }
        }
        return cards.values.sorted { $0.mergeKey < $1.mergeKey }
    }
}
