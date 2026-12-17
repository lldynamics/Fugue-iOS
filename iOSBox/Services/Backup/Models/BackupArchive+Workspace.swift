import Foundation
import SwiftData

extension BackupArchive {
    /// Only called for manual encrypted backups. Searches and custom commands stay local.
    mutating func captureWorkspace(in context: ModelContext) throws {
        guard context.container.schema.entities.contains(where: { $0.name == "WorkspaceRecord" }) else { return }
        let members = Set(conversations.compactMap { $0.assistanceSettings?.project?.id })
        let records = try context.fetch(FetchDescriptor<WorkspaceRecord>(
            predicate: #Predicate { $0.kind == "project" || $0.kind == "document" },
            sortBy: [SortDescriptor(\.updated)]
        ))
        var projects: [ChatProject] = []
        var documents: [WorkDocument] = []
        for record in records {
            try Task.checkCancellation()
            if record.kind == "project" {
                guard let project = record.project else { throw BackupError.unrecognizedFormat }
                if !members.contains(project.id) { projects.append(project) }
            } else {
                let value = try JSONDecoder().decode(WorkDocument.self, from: record.data)
                guard value.id == record.id else { throw BackupError.conflictingIDs }
                documents.append(value)
            }
        }
        workspaceDocuments = documents.isEmpty ? nil : documents
        standaloneProjects = projects.isEmpty ? nil : projects
        try validateWorkspace()
    }

    func validateWorkspace() throws {
        let documents = workspaceDocuments ?? []
        let projects = standaloneProjects ?? []
        guard documents.count + projects.count <= BackupArchiveValidator.maximumJSONImportRecords,
              Set(documents.map(\.id) + projects.map(\.id)).count == documents.count + projects.count,
              projects.allSatisfy(\.isValid),
              documents.allSatisfy({ !$0.title.isEmpty && !$0.body.isEmpty && $0.versions.count <= 10 })
        else { throw BackupError.unrecognizedFormat }
        var budget = BackupContentBudget(remaining: BackupArchiveValidator.maximumFileBytes)
        for value in documents {
            try budget.count(value.title)
            try budget.count(value.body)
            for version in value.versions { try budget.count(version) }
        }
        for project in projects { try budget.countBytes(JSONEncoder().encode(project).count) }
    }

    /// The caller owns the transaction. Keep newer local edits, retaining a separate copy on conflict.
    @MainActor func restoreWorkspace(in context: ModelContext) throws -> Int {
        guard workspaceDocuments != nil || standaloneProjects != nil else { return 0 }
        try validateWorkspace()
        let records = try context.fetch(FetchDescriptor<WorkspaceRecord>())
        var occupied = Set(records.map(\.id))
        var count = 0
        for project in standaloneProjects ?? [] where occupied.insert(project.id).inserted {
            context.insert(WorkspaceRecord(id: project.id, kind: .project, data: try JSONEncoder().encode(project)))
            count += 1
        }
        var existing = try records.filter { $0.kind == "document" }.map {
            try JSONDecoder().decode(WorkDocument.self, from: $0.data)
        }
        for var document in workspaceDocuments ?? [] {
            if occupied.contains(document.id) {
                if existing.contains(where: { $0.hasSameContent(as: document) }) { continue }
                document.id = UUID()
            }
            guard occupied.insert(document.id).inserted else { throw BackupError.conflictingIDs }
            existing.append(document)
            context.insert(WorkspaceRecord(id: document.id, kind: .document, data: try JSONEncoder().encode(document)))
            count += 1
        }
        return count
    }
}

private extension WorkDocument {
    func hasSameContent(as other: Self) -> Bool {
        title == other.title && body == other.body && versions == other.versions && projectID == other.projectID
    }
}
