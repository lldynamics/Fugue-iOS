import Foundation
import SwiftData

extension SavedLibraryItem {
    @MainActor static func current(_ id: String, in context: ModelContext) throws -> Self? {
        guard let key = UUID(uuidString: String(id.dropFirst(5))) else { return nil }
        if id.hasPrefix("note-") {
            let query = FetchDescriptor<ReadingAnnotation>(predicate: #Predicate { $0.id == key })
            guard let note = try context.fetch(query).first, !note.isDeleted else { return nil }
            return Self(note: note.snapshot)
        }
        guard id.hasPrefix("chat-") else { return nil }
        let query = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.id == key })
        guard let message = try context.fetch(query).first, !message.isDeleted else { return nil }
        return Self(message: message)
    }
}

extension KnowledgeMatch {
    static func bookVersion(_ book: BookVolume, chapter: Int?) -> Int? {
        guard let chapter else { return book.chapterManifestData?.hashValue }
        guard let item = book.chapterManifest.first(where: { $0.index == chapter }) else { return nil }
        return [book.title, item.title, item.blobDigest].hashValue
    }

    static func stageVersion(_ stage: ConversationStage) -> Int {
        var hasher = Hasher()
        hasher.combine(stage.revision)
        hasher.combine(stage.notes.text)
        hasher.combine(stage.sourceIDs)
        return hasher.finalize()
    }

    /// Validate the original sources even when they aren't in the latest result
    /// set. Only the at most eight chosen entries need to be looked up.
    @MainActor static func validSelections(_ items: [Self], projectID: UUID?, in context: ModelContext) throws -> [Self] {
        guard !items.isEmpty else { return [] }
        let scope = try projectID.flatMap { try ChatProject.current(id: $0, in: context) }
        if projectID != nil && scope == nil { return [] }
        func conversation(_ id: UUID) throws -> Conversation? {
            let query = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == id })
            guard let chat = try context.fetch(query).first, !chat.isDeleted,
                  projectID == nil || chat.assistanceSettings.project?.id == projectID else { return nil }
            return chat
        }
        return try items.filter { match in
            guard let version = match.version else { return false }
            switch match.id {
            case .book(let id, let chapter, _, _):
                let query = FetchDescriptor<BookVolume>(predicate: #Predicate { $0.id == id })
                guard scope?.bookIDs.contains(id) != false,
                      let book = try context.fetch(query).first, !book.isDeleted else { return false }
                return bookVersion(book, chapter: chapter) == version
            case .saved(let id):
                guard let item = try SavedLibraryItem.current(id, in: context), item.hashValue == version else { return false }
                switch item.origin {
                case .book(let citation): return scope?.bookIDs.contains(citation.volumeID) != false
                case .message(let chat, _): return try conversation(chat) != nil
                }
            case .project(let id):
                guard projectID == nil || projectID == id,
                      let project = try scope ?? ChatProject.current(id: id, in: context) else { return false }
                return [project.name, project.notes].hashValue == version
            case .document(let id):
                guard let doc = try WorkspaceRecord.find(id, in: context)?.workDocument,
                      projectID == nil || doc.projectID == projectID else { return false }
                return [doc.title, doc.body].hashValue == version
            case .stage(let chat, let id):
                guard let stage = try conversation(chat)?.assistanceSettings.stageSummaries?.first(where: { $0.id == id }),
                      !stage.notes.text.isEmpty else { return false }
                return stageVersion(stage) == version
            case .message(let chat, let id):
                let query = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.id == id })
                guard let message = try context.fetch(query).first, !message.isDeleted, !message.isContextDivider,
                      !message.assistanceMetadata.isExcludedFromContext, !message.isStreaming,
                      message.role == .user || message.role == .assistant, message.conversation?.id == chat,
                      try conversation(chat) != nil else { return false }
                return message.content.hashValue == version
            }
        }
    }
}
