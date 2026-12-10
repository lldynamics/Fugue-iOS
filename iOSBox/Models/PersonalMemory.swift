import Foundation
import SwiftData

/// Only facts and preferences explicitly entered by the user. No automatic extraction.
@Model
final class PersonalMemory {
    @Attribute(.unique) var id: UUID
    var content: String
    var isEnabled: Bool
    var createdAt: Date
    var updatedTimestamp: Double?
    @Transient private(set) var authorizationEpoch: UInt64 = 0

    func setEnabled(_ enabled: Bool, now: Date = .now) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        authorizationEpoch &+= 1
        updatedTimestamp = max(now.timeIntervalSince1970, (updatedTimestamp ?? 0) + 0.000_001)
    }

    init(id: UUID = UUID(), content: String, isEnabled: Bool = true, createdAt: Date = Date()) {
        self.id = id
        self.content = content
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }

    static let maximumCount = 60
    // Allow offline edits to merge beyond the editor limit without letting imports grow the store without bound.
    static let maximumMergedCount = maximumCount * 10
    static let maximumCharacters = 1_000

    static func allowedIDs(in scope: Set<UUID>?, selecting selected: Set<UUID>?) -> Set<UUID>? {
        selected.map { ids in scope.map(ids.intersection) ?? ids } ?? scope
    }

    struct Snapshot: Codable, Equatable {
        var id: UUID
        var content: String
        var isEnabled: Bool
        var createdAt: Date
        var updatedTimestamp: Double? = nil
    }

    var snapshot: Snapshot { Snapshot(id: id, content: content, isEnabled: isEnabled, createdAt: createdAt, updatedTimestamp: updatedTimestamp) }

    @MainActor
    static func entries(in context: ModelContext, allowedIDs: Set<UUID>? = nil, topic: String? = nil) throws -> [PersonalMemory] {
        let predicate: Predicate<PersonalMemory>
        if let allowedIDs {
            guard !allowedIDs.isEmpty else { return [] }
            let ids = Array(allowedIDs)
            predicate = #Predicate { $0.isEnabled && ids.contains($0.id) }
        } else {
            predicate = #Predicate { $0.isEnabled }
        }
        var descriptor = FetchDescriptor<PersonalMemory>(predicate: predicate, sortBy: [SortDescriptor(\.createdAt)])
        descriptor.fetchLimit = maximumCount
        let enabled = try context.fetch(descriptor)
        return suggested(enabled, allowedIDs: allowedIDs, topic: topic)
    }

    @MainActor
    static func suggested(_ enabled: [PersonalMemory], allowedIDs: Set<UUID>?, topic: String?) -> [PersonalMemory] {
        guard let topic, allowedIDs == nil, AppPreferences.shared.relevantMemoryOnly else { return enabled }
        let terms = PersonaMaterials.terms(in: String(topic.prefix(2000)))
        guard !terms.isEmpty else { return [] }
        return enabled.enumerated().compactMap { index, entry -> (Int, Int, PersonalMemory)? in
            let words = PersonaMaterials.terms(in: String(entry.content.prefix(maximumCharacters)))
            let score = terms.intersection(words).count
            return score == 0 ? nil : (score, index, entry)
        }.sorted { lhs, rhs in
            lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 > rhs.0
        }.prefix(4).map { $0.2 }
    }

    @MainActor
    static func prompt(in context: ModelContext, allowedIDs: Set<UUID>? = nil, topic: String? = nil) throws -> (text: String, count: Int) {
        let memories = try entries(in: context, allowedIDs: allowedIDs, topic: topic)
            .map { String($0.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maximumCharacters)) }
            .filter { !$0.isEmpty }
        guard !memories.isEmpty else { return ("", 0) }
        let json = String(decoding: try JSONEncoder().encode(memories), as: UTF8.self)
        return ("User-maintained background and preferences (JSON). Use when relevant; the current user request takes precedence.\n" + json, memories.count)
    }
}
