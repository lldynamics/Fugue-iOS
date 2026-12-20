import Foundation
import SwiftData

/// Spans are sorted per chapter. Prefix ends let a lookup skip earlier ranges
/// without overlooking a long quotation crossing several shorter ones.
struct ReadingCitationIndex {
    private struct Chapter: Hashable {
        let volume: UUID
        let chapter: Int?
    }

    private struct Span {
        let row: Int
        let citation: ReadingCitation
        let start: Int
        var prefixEnd: Int
    }

    private var chapters: [Chapter: [Span]] = [:]

    init(_ references: [[ReadingCitation]]) {
        for (row, items) in references.enumerated() {
            for item in items {
                guard let start = item.utf16Offset, start >= 0 else { continue }
                let key = Chapter(volume: item.volumeID, chapter: item.chapterIndex)
                let (end, overflow) = start.addingReportingOverflow(item.excerpt.utf16.count)
                chapters[key, default: []].append(.init(row: row, citation: item, start: start, prefixEnd: overflow ? .max : end))
            }
        }
        for key in Array(chapters.keys) {
            var spans = chapters.removeValue(forKey: key) ?? []
            spans.sort { $0.start < $1.start }
            var end = 0
            for i in spans.indices {
                end = max(end, spans[i].prefixEnd)
                spans[i].prefixEnd = end
            }
            chapters[key] = spans
        }
    }

    func matches(_ item: ReadingCitation) -> [Int] {
        guard let start = item.utf16Offset, start >= 0,
              let spans = chapters[Chapter(volume: item.volumeID, chapter: item.chapterIndex)] else { return [] }
        var low = 0, high = spans.count
        while low < high {
            let mid = low + (high - low) / 2
            if spans[mid].prefixEnd < start { low = mid + 1 } else { high = mid }
        }
        var result = Set<Int>()
        let length = item.excerpt.utf16.count
        for span in spans[low...] {
            if span.start > start, span.start - start >= length { break }
            if VersionLink.overlaps(item, span.citation) { result.insert(span.row) }
        }
        return result.sorted()
    }
}

struct SourceRelationshipScan: Sendable {
    struct LinkRow: Identifiable, Sendable {
        let conversationID: UUID
        let chatTitle: String
        let id: UUID
        let references: [ReadingCitation]
        let summary: String?
    }
    struct GoalRow: Identifiable, Sendable {
        let id: UUID
        let title: String
    }
    struct NoteRow: Identifiable, Sendable {
        let id: UUID
        let excerpt: String
        let citation: ReadingCitation
        let matchingLinks: [LinkRow]
        let matchingGoals: [GoalRow]
    }

    var availableBooks: Set<UUID> = []
    var links: [LinkRow] = []
    var notes: [NoteRow] = []

    @concurrent
    static func load(container: ModelContainer, projectID: UUID?, bookID: UUID?) async throws -> Self {
        let context = ModelContext(container)
        var result = Self()
        let books = try context.fetch(FetchDescriptor<BookVolume>())
        result.availableBooks = Set(books.map(\.id))
        var members = Set<UUID>()
        if let projectID {
            let workspace = FetchDescriptor<WorkspaceRecord>(predicate: #Predicate { $0.id == projectID })
            var project = try context.fetch(workspace).first?.project
            let descriptor = FetchDescriptor<Conversation>(predicate: #Predicate { $0.assistanceSettingsData != nil })
            try context.enumerate(descriptor, batchSize: 128) { chat in
                try Task.checkCancellation()
                guard let value = chat.assistanceSettings.project, value.isValid, value.id == projectID else { return }
                members.insert(chat.id)
                project = ChatProject.merged(project, value)
            }
            result.availableBooks.formIntersection(project?.bookIDs ?? [])
        }
        guard let bookID, result.availableBooks.contains(bookID) else { return result }
        var goals: [(id: UUID, title: String, material: String)] = []
        if projectID == nil {
            let studies = FetchDescriptor<Conversation>(predicate: #Predicate { $0.modeRaw == "study" })
            try context.enumerate(studies, batchSize: 128) { chat in
                try Task.checkCancellation()
                if let material = chat.assistanceSettings.studyCheckpoint?.material {
                    goals.append((chat.id, chat.title, material))
                }
            }
        }

        let messages = FetchDescriptor<ChatMessage>(predicate: #Predicate {
            !$0.isStreaming && !$0.isContextDivider && ($0.mayReferenceBook == true || ($0.mayReferenceBook == nil && $0.assistanceMetadataData != nil))
        }, sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        try context.enumerate(messages, batchSize: 128) { message in
            try Task.checkCancellation()
            guard let chat = message.conversation, !chat.isDeleted,
                  projectID == nil || members.contains(chat.id),
                  message.role == .user || message.role == .assistant else { return }
            let meta = message.assistanceMetadata
            guard !meta.isExcludedFromContext else { return }
            var refs = ReadingReferences(knowledge: meta.knowledgeEvidence, book: meta.bookReply,
                                         friend: chat.activeBookFriend, limits: chat.readingChapterLimits).sources
            if case .book(let source) = meta.quoteOrigin { refs.append(source) }
            for material in meta.quotedMaterials ?? [] {
                if case .book(let source) = material.origin { refs.append(source) }
            }
            let used = refs.filter { $0.volumeID == bookID }
            guard !used.isEmpty else { return }
            let stage = chat.assistanceSettings.stageSummaries?.first { $0.sourceIDs.contains(message.id) }
            result.links.append(.init(conversationID: chat.id, chatTitle: chat.title, id: message.id,
                                      references: used, summary: stage?.notes.text))
        }
        let index = ReadingCitationIndex(result.links.map(\.references))
        let notes = FetchDescriptor<ReadingAnnotation>(predicate: #Predicate { $0.volumeID == bookID },
                                                      sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        try context.enumerate(notes, batchSize: 128) { note in
            try Task.checkCancellation()
            let snapshot = note.snapshot
            let matchingGoals: [GoalRow] = goals.compactMap {
                $0.material.contains(snapshot.excerpt) ? GoalRow(id: $0.id, title: $0.title) : nil
            }
            let links = index.matches(snapshot.citation).map { result.links[$0] }
            result.notes.append(.init(id: snapshot.id, excerpt: snapshot.excerpt, citation: snapshot.citation,
                                      matchingLinks: links, matchingGoals: matchingGoals))
        }
        return result
    }
}
