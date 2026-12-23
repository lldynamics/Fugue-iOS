import Foundation
import SwiftData
import FuguePersistence

/// One local recovery record per editing session. Never use the document ID as the
/// record ID: another window may be editing a different revision of the same file.
struct DocumentDraft: Identifiable, Codable, Equatable {
    let id: UUID
    let documentID: UUID
    let projectID: UUID?
    let baseline: UUID?
    let title: String
    let body: String

    static func fingerprint(_ value: WorkDocument) throws -> UUID {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return UUID(contentOf: try encoder.encode(value))
    }

    @MainActor func checkedRecord(in context: ModelContext) throws -> WorkspaceRecord {
        guard let record = try WorkspaceRecord.find(id, in: context),
              record.documentDraft == self else { throw ChatMaterial.Failure.changed }
        return record
    }

    @MainActor static func write(
        title: String, body: String, seed: WorkDocument, saved: WorkDocument?,
        replacing previous: Self?, in context: ModelContext
    ) throws -> Self {
        let record = try previous?.checkedRecord(in: context)
        let signature: UUID?
        if let previous, previous.documentID == seed.id {
            signature = previous.baseline
        } else {
            signature = try saved.map(fingerprint)
        }
        let next = Self(id: previous?.id ?? UUID(), documentID: seed.id, projectID: seed.projectID,
                        baseline: signature, title: title, body: body)
        let data = try JSONEncoder().encode(next)
        try WorkspaceRecord.commit(in: context) {
            if let record {
                record.data = data
                record.updated = .now
            } else {
                context.insert(WorkspaceRecord(id: next.id, kind: .documentDraft, data: data))
            }
        }
        return next
    }

    /// A different editor owns a newer revision. Discard only this window's changes.
    @MainActor func discardIfCurrent(in context: ModelContext) throws {
        do { try remove(in: context) }
        catch ChatMaterial.Failure.changed { return }
    }

    @MainActor func remove(in context: ModelContext) throws {
        let record = try checkedRecord(in: context)
        try WorkspaceRecord.commit(in: context) { context.delete(record) }
    }

    /// A deleted document or a different saved revision must never be overwritten
    /// by a recovered editing session. Keep both by offering a new copy instead.
    @MainActor func resume(in context: ModelContext) throws -> DocumentEditingSession {
        _ = try checkedRecord(in: context)
        let record = try WorkspaceRecord.find(documentID, in: context)
        if let baseline, let current = record?.workDocument,
           try Self.fingerprint(current) == baseline {
            return DocumentEditingSession(seed: current, existing: true, recovery: self)
        }
        let conflict = baseline != nil || record != nil
        let seed = WorkDocument(id: conflict ? UUID() : documentID, title: "", body: "", projectID: projectID)
        return DocumentEditingSession(seed: seed, recovery: self, recoveredCopy: conflict)
    }
}

struct DocumentEditingSession: Identifiable {
    let seed: WorkDocument
    var existing = false
    var recovery: DocumentDraft?
    var recoveredCopy = false
    var id: UUID { recovery?.id ?? seed.id }
}

extension WorkspaceRecord {
    var documentDraft: DocumentDraft? {
        guard kind == Kind.documentDraft.rawValue,
              let draft = try? JSONDecoder().decode(DocumentDraft.self, from: data),
              draft.id == id else { return nil }
        return draft
    }

    var workDocument: WorkDocument? {
        guard kind == Kind.document.rawValue,
              let doc = try? JSONDecoder().decode(WorkDocument.self, from: data),
              doc.id == id else { return nil }
        return doc
    }
}
