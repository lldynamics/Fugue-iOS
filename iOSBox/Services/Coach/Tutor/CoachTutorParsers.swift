import Foundation
import FugueLLM

enum CoachTutorParsers {
    static func turnsAwaitingReview(in turns: [EnglishRoleplayTurn]) -> [EnglishRoleplayTurn] {
        let unreviewed = turns.filter {
            $0.speaker == .learner &&
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            $0.interrupted != true &&
            $0.nativeRecast?.isEmpty != false &&
            $0.grammarCorrection?.isEmpty != false
        }
        return Array(unreviewed.suffix(24))
    }

    static func parseLessonJSON(_ raw: String, dayNumber: Int) throws -> EnglishDailyLesson {
        let cleaned = extractJSONObject(from: raw)
        guard let data = cleaned.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CoachTutorError.invalidJSON
        }

        let title = ((dict["title"] as? String) ?? "Daily English Practice").trimmingCharacters(in: .whitespacesAndNewlines)
        let brief = ((dict["scenarioBrief"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let greeting = ((dict["tutorGreeting"] as? String) ?? "Hi! Ready to practice today's scenario together?").trimmingCharacters(in: .whitespacesAndNewlines)
        let mission = ((dict["roleplayMission"] as? String) ?? String(localized: "围绕今日场景自然交流，尝试用出今天学到的地道表达。")).trimmingCharacters(in: .whitespacesAndNewlines)

        let rawChunks = (dict["chunks"] as? [[String: Any]]) ?? []
        let chunks: [EnglishLessonChunk] = rawChunks.prefix(5).compactMap { item in
            let phrase = ((item["phrase"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let meaning = ((item["meaningZh"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty, !meaning.isEmpty else { return nil }
            return EnglishLessonChunk(
                phrase: phrase,
                phonetic: ((item["phonetic"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                meaningZh: meaning,
                usageTip: ((item["usageTip"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                chinglishTrap: ((item["chinglishTrap"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                nativeExample: ((item["nativeExample"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                exampleZh: ((item["exampleZh"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        let rawDrills = (dict["drills"] as? [[String: Any]]) ?? []
        let drills: [EnglishShadowingDrill] = rawDrills.prefix(6).compactMap { item in
            let sentence = ((item["sentence"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sentence.isEmpty, sentence.utf8.count <= 2048, sentence.split(whereSeparator: \.isWhitespace).count <= 120 else { return nil }
            return EnglishShadowingDrill(
                sentence: sentence,
                translationZh: ((item["translationZh"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                focusTip: ((item["focusTip"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        guard !chunks.isEmpty || !drills.isEmpty else {
            throw CoachTutorError.invalidJSON
        }

        return EnglishDailyLesson(
            dateKey: CoachPersistedState.todayDateKey(),
            dayNumber: dayNumber,
            title: title,
            scenarioBrief: brief,
            tutorGreeting: greeting,
            roleplayMission: mission,
            chunks: chunks,
            drills: drills
        )
    }

    static func parseRoleplayJSON(_ raw: String) throws -> RoleplayExchangeResponse {
        let cleaned = extractJSONObject(from: raw)
        if let data = cleaned.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let reply = (dict["tutorReply"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !reply.isEmpty {
            let hint = (dict["tutorHintZh"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let corr = (dict["grammarCorrection"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let recast = (dict["nativeRecast"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let pattern = (dict["blindspotPattern"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return RoleplayExchangeResponse(
                tutorReply: reply,
                tutorHintZh: hint,
                grammarCorrection: corr,
                nativeRecast: recast,
                blindspotPattern: pattern
            )
        }
        // Fallback if a model replies in plain English without JSON
        let fallbackReply = PlainTextFormatter.format(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fallbackReply.isEmpty else { throw CoachTutorError.invalidJSON }
        return RoleplayExchangeResponse(
            tutorReply: fallbackReply,
            tutorHintZh: nil,
            grammarCorrection: nil,
            nativeRecast: nil,
            blindspotPattern: nil
        )
    }

    static func parseJournalSummaryJSON(
        _ raw: String,
        lessonTitle: String,
        fallbackNotes: String
    ) -> (tutorSummary: String, updatedTutorNotes: String) {
        let cleaned = extractJSONObject(from: raw)
        if let data = cleaned.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let summary = ((dict["tutorSummary"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = ((dict["updatedTutorNotes"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !summary.isEmpty {
                return (summary, notes)
            }
        }
        return (
            String(localized: "完成了《\(lessonTitle)》微课训练，继续保持开口节奏！"),
            fallbackNotes
        )
    }

    static func parseBatchReviewJSON(
        _ raw: String,
        learnerTurns: [EnglishRoleplayTurn],
        language: String
    ) -> BatchSessionReviewResult {
        let cleaned = extractJSONObject(from: raw)
        guard let data = cleaned.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return BatchSessionReviewResult(annotations: [], cards: [], summary: "")
        }

        let summary = ((dict["summary"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var annotations: [RoleplayTurnAnnotation] = []
        if let rawNotes = dict["annotations"] as? [[String: Any]] {
            for row in rawNotes {
                guard let source = row["source"] as? Int, source >= 1, source <= learnerTurns.count else { continue }
                let corr = (row["grammarCorrection"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let recast = (row["nativeRecast"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let pattern = (row["blindspotPattern"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard (corr?.isEmpty == false) || (recast?.isEmpty == false) else { continue }
                annotations.append(RoleplayTurnAnnotation(
                    turnID: learnerTurns[source - 1].id,
                    grammarCorrection: corr,
                    nativeRecast: recast,
                    blindspotPattern: pattern
                ))
            }
        }

        var cards: [CoachReviewCard] = []
        var seenExpressions = Set<String>()
        var usedTurnIDs = Set<UUID>()
        if let rawCards = dict["cards"] as? [[String: Any]] {
            for row in rawCards {
                guard let source = row["source"] as? Int, source >= 1, source <= learnerTurns.count else { continue }
                let turn = learnerTurns[source - 1]
                let quote = ((row["quote"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let expr = ((row["expression"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let note = ((row["note"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !quote.isEmpty, quote.count <= 300, turn.text.contains(quote),
                      !expr.isEmpty, expr.count <= 200, !note.isEmpty, note.count <= 320,
                      !usedTurnIDs.contains(turn.id),
                      seenExpressions.insert(expr.lowercased()).inserted else {
                    continue
                }
                usedTurnIDs.insert(turn.id)
                cards.append(CoachReviewCard(
                    id: turn.id,
                    language: language,
                    expression: expr,
                    quote: quote,
                    note: note
                ))
                if cards.count == 3 { break }
            }
        }

        return BatchSessionReviewResult(annotations: annotations, cards: cards, summary: summary)
    }

    private static let thinkBlockRegex = try? NSRegularExpression(pattern: #"(?is)<think>.*?</think>"#)
    private static let jsonFenceRegex = try? NSRegularExpression(pattern: #"(?is)```(?:json)?\s*(\{.*?\})\s*```"#)

    static func extractJSONObject(from raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let thinkRegex = thinkBlockRegex {
            text = thinkRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: ""
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let fenceRegex = jsonFenceRegex,
           let match = fenceRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range(at: 1), in: text) {
            return String(text[range])
        }
        if let first = text.firstIndex(of: "{"),
           let last = text.lastIndex(of: "}"),
           last > first {
            return String(text[first...last])
        }
        return text
    }
}
