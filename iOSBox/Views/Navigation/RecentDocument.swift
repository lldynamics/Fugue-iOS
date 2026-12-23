import SwiftData
import SwiftUI

/// Lists only need a title and an address. Resolve the current revision again
/// on tap so that a background save cannot put a stale copy into the editor.
struct RecentDocument: Equatable, Sendable {
    let id: UUID
    let projectID: UUID?
    let title: String
    let updated: Date
    let isDraft: Bool

    @concurrent static func latest(in container: ModelContainer, projectID: UUID?) async throws -> Self? {
        let context = ModelContext(container)
        var query = FetchDescriptor<WorkspaceRecord>(
            predicate: #Predicate { $0.kind == "document" || $0.kind == "documentDraft" },
            sortBy: [SortDescriptor(\.updated, order: .reverse)]
        )
        query.fetchLimit = 12
        while true {
            try Task.checkCancellation()
            let records = try context.fetch(query)
            for record in records {
                try Task.checkCancellation()
                let title: String
                let owner: UUID?
                if let draft = record.documentDraft {
                    title = draft.title
                    owner = draft.projectID
                } else if let doc = record.workDocument {
                    title = doc.title
                    owner = doc.projectID
                } else { continue }
                guard projectID == nil || owner == projectID else { continue }
                return Self(id: record.id, projectID: owner,
                            title: title.isEmpty ? String(localized: "未命名文档") : title,
                            updated: record.updated, isDraft: record.kind == "documentDraft")
            }
            guard records.count == query.fetchLimit else { return nil }
            query.fetchOffset = (query.fetchOffset ?? 0) + records.count
        }
    }

    @MainActor func open(in context: ModelContext) throws -> DocumentEditingSession {
        guard let record = try WorkspaceRecord.find(id, in: context) else { throw ChatMaterial.Failure.changed }
        if isDraft, let draft = record.documentDraft, draft.projectID == projectID {
            return try draft.resume(in: context)
        }
        guard !isDraft, let doc = record.workDocument, doc.projectID == projectID else { throw ChatMaterial.Failure.changed }
        return .init(seed: doc, existing: true)
    }
}

private struct RecentDocumentLoader: ViewModifier {
    @Environment(\.modelContext) private var context
    @State private var revision = 0
    let projectID: UUID?
    @Binding var value: RecentDocument?

    private struct Key: Equatable {
        let container: ObjectIdentifier
        let project: UUID?
        let revision: Int
    }

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.modelSaves(in: context.container)) { event in
                if event.affectsModels(["WorkspaceRecord"]) { revision &+= 1 }
            }
            .task(id: Key(container: ObjectIdentifier(context.container), project: projectID, revision: revision)) {
                let latest = try? await RecentDocument.latest(in: context.container, projectID: projectID)
                guard !Task.isCancelled else { return }
                value = latest
            }
    }
}

extension View {
    func recentDocument(projectID: UUID? = nil, result: Binding<RecentDocument?>) -> some View {
        modifier(RecentDocumentLoader(projectID: projectID, value: result))
    }
}
