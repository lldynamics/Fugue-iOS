import Foundation
import FugueCore

struct ArenaDecision: Codable, Equatable, Identifiable, Sendable {
    struct Answer: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let provider: String
        let modelID: String
        let model: String
        let content: String
        var attachments: [MessageAttachment]
        let issue: String?
        let elapsedMs: Int?
        let tokensPerSecond: Double?
        let estimatedCost: Double?
        let currency: String?
    }

    let id: UUID
    let groupID: UUID
    let selectedID: UUID
    let question: String
    var answers: [Answer]
    var tags: [String]
    var reason: String
    var updatedTimestamp: Double
    var editID: UUID
    var isDeleted: Bool? = nil

    static func merged(_ local: [Self], _ incoming: [Self]) -> [Self] {
        var latest: [UUID: Self] = [:]
        for entry in local + incoming {
            if let previous = latest[entry.id],
               (previous.updatedTimestamp, previous.editID.uuidString) >= (entry.updatedTimestamp, entry.editID.uuidString) { continue }
            latest[entry.id] = entry
        }
        return latest.values.sorted { ($0.updatedTimestamp, $0.id.uuidString) > ($1.updatedTimestamp, $1.id.uuidString) }
    }
}
