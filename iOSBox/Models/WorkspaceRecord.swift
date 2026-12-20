import Foundation
import SwiftData

struct ProjectTask: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var title: String
    var due: Date?
    var completed = false
}

/// Local independent records. Member conversations still carry portable project settings.
@Model final class WorkspaceRecord {
    #Index<WorkspaceRecord>([\.kind, \.updated])
    enum Kind: String { case project, document, versions, search, workflow }
    @Attribute(.unique) var id: UUID
    var kind: String
    var data: Data
    var updated: Date

    init(id: UUID = UUID(), kind: Kind, data: Data) {
        self.id = id
        self.kind = kind.rawValue
        self.data = data
        updated = .now
    }

    var project: ChatProject? {
        guard kind == Kind.project.rawValue, let value = try? JSONDecoder().decode(ChatProject.self, from: data),
              value.isValid, value.id == id else { return nil }
        return value
    }

    @MainActor static func find(_ key: UUID, in context: ModelContext) throws -> WorkspaceRecord? {
        try context.fetch(FetchDescriptor<WorkspaceRecord>(predicate: #Predicate { $0.id == key })).first
    }

    @MainActor static func commit(in context: ModelContext, _ change: () throws -> Void) throws {
        guard PersistenceController.canCommitUserData(in: context) else { throw ChatMaterial.Failure.changed }
        if context.hasChanges { try context.save() }
        do {
            try change()
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }
}

struct WorkDocument: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var body: String
    var versions: [String] = []
    var projectID: UUID?

    static func steps(in command: String) -> [String] {
        command.components(separatedBy: .newlines).reduce(into: [""]) { result, line in
            if line.trimmingCharacters(in: .whitespaces) == "---" {
                result.append("")
            } else {
                result[result.count - 1] += line + "\n"
            }
        }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    mutating func revise(_ text: String) {
        guard text != body else { return }
        if !body.isEmpty { versions = Array((versions + [body]).suffix(10)) }
        body = text
    }

    @MainActor func save(replacing original: Self?, in context: ModelContext) throws {
        let record = try WorkspaceRecord.find(id, in: context)
        if let record {
            guard record.kind == WorkspaceRecord.Kind.document.rawValue,
                  try JSONDecoder().decode(Self.self, from: record.data) == original else { throw ChatMaterial.Failure.changed }
        } else if original != nil { throw ChatMaterial.Failure.changed }
        let encoded = try JSONEncoder().encode(self)
        try WorkspaceRecord.commit(in: context) {
            if let record {
                record.data = encoded
                record.updated = .now
            } else {
                context.insert(WorkspaceRecord(id: id, kind: .document, data: encoded))
            }
        }
    }
}
