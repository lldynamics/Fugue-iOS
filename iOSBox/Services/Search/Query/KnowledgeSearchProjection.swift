import Foundation
import FuguePersistence
import SwiftData

struct KnowledgeMatch: Identifiable, Sendable {
    enum Source: Hashable, Sendable {
        case saved(String)
        case project(UUID)
        case document(UUID)
        case stage(UUID, UUID)
        case message(UUID, UUID)
        case book(UUID, Int?, Int?, String)
    }

    let id: Source
    let title: String
    let item: ChatMaterial
    let kind: Int
    var model = ""
    var date: Date?
    var fileNames: [String] = []
    var bookHit: BookSearchHit?
    // Process-local content versions only. Never persist these or derive them
    // from a search term, the displayed snippet, or unrelated activity dates.
    var version: Int?
    var isFileMatchOnly: Bool { item.text.isEmpty && !fileNames.isEmpty }

    /// The title is already visible above the excerpt. Keep the complete heading
    /// in the actual quote passed to the composer.
    var previewText: String {
        switch id {
        case .book:
            if case .book(let citation) = item.origin { return citation.excerpt }
        case .saved:
            let prefix = "《\(SavedLibraryItem.quoteHeading(title))》 "
            if item.text.hasPrefix(prefix) { return String(item.text.dropFirst(prefix.count)) }
        default: break
        }
        return item.text
    }

    static func book(_ citation: ReadingCitation, date: Date?, hit: BookSearchHit? = nil, volume: BookVolume? = nil) -> Self {
        let fallback = citation.utf16Offset == nil ? citation.excerpt : ""
        return .init(id: .book(citation.volumeID, citation.chapterIndex, citation.utf16Offset, fallback),
                     title: citation.quoteHeading, item: .init(text: citation.quotedText, origin: .book(citation)),
                     kind: 2, date: date, bookHit: hit,
                     version: volume.flatMap { bookVersion($0, chapter: citation.chapterIndex) })
    }

    static func unique(_ items: [Self], collapse: Bool = false) -> [Self] {
        var sources = Set<Source>()
        var text = Set<String>()
        return items.filter {
            ($0.isFileMatchOnly || !$0.item.text.isEmpty) && sources.insert($0.id).inserted &&
                (!collapse || $0.isFileMatchOnly || text.insert(SavedKnowledgeQuery.normalized($0.item.text)).inserted)
        }
    }
}

/// Values only. A missing project maps to empty sets, never to unrestricted search.
struct KnowledgeSearchProjection: Sendable {
    let conversationIDs: Set<UUID>?
    let bookIDs: Set<UUID>?
    let local: [KnowledgeMatch]

    func request(_ keyword: String) -> HistorySearchQuery {
        .init(text: keyword, includeReasoning: false, conversationIDs: conversationIDs, bookIDs: bookIDs)
    }

    @concurrent
    static func load(in container: ModelContainer, projectID: UUID?, keyword: String,
                     related: [String], browseSaved: Bool = false) async throws -> Self {
        let context = ModelContext(container)
        let terms = SearchTokenizer.queryHighlightTerms(for: keyword)
        func relevant(_ text: String) -> Bool {
            (!terms.isEmpty && terms.allSatisfy { text.localizedStandardContains($0) }) ||
                related.contains { text.localizedStandardContains($0) }
        }
        func excerpt(_ text: String) -> String {
            guard text.utf8.count > ChatQuote.limit else { return text }
            for term in [keyword] + terms + related where !term.isEmpty {
                guard let hit = text.localizedStandardRange(of: term) else { continue }
                let start = text.index(hit.lowerBound, offsetBy: -64, limitedBy: text.startIndex) ?? text.startIndex
                return (start == text.startIndex ? "" : "…") + String(text[start...].prefix(ChatQuote.limit - 1))
            }
            return ChatQuote.excerpt(text)
        }

        var projects: [UUID: ChatProject] = [:]
        var members = Set<UUID>()
        var stages: [KnowledgeMatch] = []
        let settings = FetchDescriptor<Conversation>(predicate: #Predicate { $0.assistanceSettingsData != nil })
        if !browseSaved || projectID != nil {
            try context.enumerate(settings, batchSize: 128) { chat in
                try Task.checkCancellation()
                let value = chat.assistanceSettings
                if let project = value.project, project.isValid {
                    projects[project.id] = ChatProject.merged(projects[project.id], project)
                    if project.id == projectID { members.insert(chat.id) }
                }
                guard !browseSaved, projectID == nil || members.contains(chat.id) else { return }
                for stage in value.stageSummaries ?? [] where relevant(stage.notes.text) {
                    let origin = stage.sourceIDs.last.map { QuoteOrigin.message(conversationID: chat.id, messageID: $0) }
                    stages.append(.init(id: .stage(chat.id, stage.id), title: chat.title,
                                        item: .init(text: excerpt(stage.notes.text), origin: origin),
                                        kind: 5, date: Date(timeIntervalSince1970: stage.editedAt),
                                        version: KnowledgeMatch.stageVersion(stage)))
                }
            }
            for row in try context.fetch(FetchDescriptor<WorkspaceRecord>(predicate: #Predicate { $0.kind == "project" })) {
                if let project = row.project { projects[project.id] = ChatProject.merged(projects[project.id], project) }
            }
        }
        if let projectID, projects[projectID] == nil {
            return Self(conversationIDs: [], bookIDs: [], local: [])
        }
        let books = projectID.map { Set(projects[$0]?.bookIDs ?? []) }
        let excerptTerms = [keyword] + terms + related
        var matches: [KnowledgeMatch] = []
        try context.enumerate(FetchDescriptor<ReadingAnnotation>(), batchSize: 128) { note in
            try Task.checkCancellation()
            guard books?.contains(note.volumeID) != false else { return }
            let saved = SavedLibraryItem(note: note.snapshot)
            if browseSaved || relevant(saved.sourceLabel + " " + saved.text + " " + saved.annotation) {
                matches.append(.init(id: .saved(saved.id), title: saved.sourceLabel, item: saved.searchMaterial(matching: excerptTerms), kind: 3, date: saved.date, version: saved.hashValue))
            }
        }
        let bookmarks = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.isBookmarked && !$0.isContextDivider })
        try context.enumerate(bookmarks, batchSize: 128) { message in
            try Task.checkCancellation()
            guard let chat = message.conversation, projectID == nil || members.contains(chat.id),
                  let saved = SavedLibraryItem(message: message),
                  browseSaved || relevant(saved.sourceLabel + " " + saved.text + " " + saved.attachmentLabels.joined(separator: " ")) else { return }
            matches.append(.init(id: .saved(saved.id), title: saved.sourceLabel, item: saved.searchMaterial(matching: excerptTerms), kind: 3,
                                 model: message.modelID, date: saved.date, fileNames: message.attachments.map(\.fileName), version: saved.hashValue))
        }
        if browseSaved {
            return Self(conversationIDs: projectID == nil ? nil : members, bookIDs: books,
                        local: matches.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) })
        }
        for project in projects.values.sorted(by: { $0.id < $1.id })
        where (projectID == nil || projectID == project.id) && relevant(project.name + " " + project.notes) {
            matches.append(.init(id: .project(project.id), title: project.name,
                                 item: .init(text: excerpt(project.notes.isEmpty ? project.name : project.notes), origin: nil),
                                 kind: 4, date: Date(timeIntervalSince1970: project.modifiedAt),
                                 version: [project.name, project.notes].hashValue))
        }
        matches.append(contentsOf: stages)
        let documents = FetchDescriptor<WorkspaceRecord>(predicate: #Predicate { $0.kind == "document" },
                                                         sortBy: [SortDescriptor(\.updated, order: .reverse)])
        try context.enumerate(documents, batchSize: 32) { record in
            try Task.checkCancellation()
            guard let doc = try? JSONDecoder().decode(WorkDocument.self, from: record.data), doc.id == record.id,
                  projectID == nil || doc.projectID == projectID, relevant(doc.title + " " + doc.body) else { return }
            matches.append(.init(id: .document(doc.id), title: doc.title,
                                 item: .init(text: excerpt(doc.body), origin: nil), kind: 6, date: record.updated,
                                 version: [doc.title, doc.body].hashValue))
        }
        return Self(conversationIDs: projectID == nil ? nil : members, bookIDs: books, local: matches)
    }

    @concurrent
    func messages(_ found: [ConversationSearchResult], in container: ModelContainer) async throws -> [KnowledgeMatch] {
        let ids = Array(Set(found.flatMap { $0.hits.map(\.id) }))
        guard !ids.isEmpty else { return [] }
        let context = ModelContext(container)
        let messages = try context.fetch(FetchDescriptor<ChatMessage>(predicate: #Predicate { ids.contains($0.id) }))
        let byID = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        var matches: [KnowledgeMatch] = []
        for group in found where conversationIDs?.contains(group.id) != false {
            try Task.checkCancellation()
            for hit in group.hits {
                guard let msg = byID[hit.id], let chat = msg.conversation, chat.id == group.id, !chat.isDeleted,
                      !msg.isDeleted, !msg.isContextDivider, !msg.assistanceMetadata.isExcludedFromContext,
                      !msg.isStreaming, msg.role == .user || msg.role == .assistant else { continue }
                let kind = msg.assistanceMetadata.isLiveVoiceTranscript == true ? 7 : 1
                let origin = QuoteOrigin.message(conversationID: chat.id, messageID: hit.id)
                matches.append(.init(id: .message(chat.id, hit.id), title: chat.title + " · " + hit.speaker,
                                     item: .init(text: hit.matchedField == .attachment ? "" : hit.excerpt.fullSnippet, origin: origin), kind: kind,
                                     model: msg.modelID, date: hit.createdAt, fileNames: msg.attachments.map(\.fileName),
                                     version: msg.content.hashValue))
            }
        }
        return matches
    }
}
