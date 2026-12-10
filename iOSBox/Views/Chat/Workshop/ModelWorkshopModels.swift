import Foundation
import FugueCore

enum LabMode: String, Identifiable, CaseIterable {
    case blind = "盲测题库", extract = "资料提取表", review = "接力审稿", local = "本机摘要与改写"
    var id: Self { self }
    var title: String {
        switch self {
        case .blind: String(localized: "盲测题库")
        case .review: String(localized: "接力审稿")
        case .extract: String(localized: "资料提取表")
        case .local: String(localized: "本机摘要与改写")
        }
    }
}

struct BlindCase: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var prompt: String
    var rubric: String
    var attachments: [MessageAttachment]
    var rounds: [Round] = []
    struct Answer: Codable, Identifiable, Equatable, Sendable {
        var id = UUID()
        let model: String
        let text: String
        let cost: String
        let seconds: Double
        var failed: Bool? = nil
    }
    struct Round: Codable, Identifiable, Equatable, Sendable {
        var id = UUID()
        let date: Date
        let answers: [Answer]
        var vote: String?
    }
}

@MainActor enum BlindLibrary {
    static let maximumCases = 200
    static let maximumRoundsPerCase = 64

    static func url() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("ModelEvaluationCases.json")
    }
    static func read(from fileURL: URL? = nil) throws -> [BlindCase] {
        let file = try fileURL ?? url()
        do {
            return try JSONDecoder().decode([BlindCase].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }
    static func change(at fileURL: URL? = nil, _ edit: (inout [BlindCase]) throws -> Void) throws -> [BlindCase] {
        let file = try fileURL ?? url()
        var cases = try read(from: file)
        try edit(&cases)
        try JSONEncoder().encode(cases).write(to: file, options: [.atomic, .completeFileProtection])
        return cases
    }

    static func merge(_ local: [BlindCase], with incoming: [BlindCase]) -> [BlindCase] {
        guard !incoming.isEmpty else { return local }
        var result = local
        var indexByID = Dictionary(result.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        for incomingCase in incoming {
            if let existingIndex = indexByID[incomingCase.id] {
                var merged = result[existingIndex]
                var roundIndexByID = Dictionary(merged.rounds.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
                for round in incomingCase.rounds {
                    if let rIdx = roundIndexByID[round.id] {
                        if merged.rounds[rIdx].vote == nil, let vote = round.vote {
                            merged.rounds[rIdx].vote = vote
                        }
                    } else if merged.rounds.count < maximumRoundsPerCase {
                        roundIndexByID[round.id] = merged.rounds.count
                        merged.rounds.append(round)
                    }
                }
                merged.rounds.sort { $0.date < $1.date }
                result[existingIndex] = merged
            } else if result.count < maximumCases {
                var bounded = incomingCase
                if bounded.rounds.count > maximumRoundsPerCase {
                    bounded.rounds = Array(bounded.rounds.suffix(maximumRoundsPerCase))
                }
                indexByID[bounded.id] = result.count
                result.append(bounded)
            }
        }
        return result
    }

    @discardableResult
    static func mergeImported(_ incoming: [BlindCase], at fileURL: URL? = nil) throws -> [BlindCase] {
        guard !incoming.isEmpty else { return try read(from: fileURL) }
        return try change(at: fileURL) { saved in
            saved = merge(saved, with: incoming)
        }
    }
}
