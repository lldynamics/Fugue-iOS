import Foundation
import SwiftData

/// No live model or large collection crosses back to the home screen.
struct LibraryOverview: Sendable {
    struct Recent: Sendable {
        let id: UUID
        let title: String
    }
    var recent: Recent?
    var noteCount = 0
    var bookmarkCount = 0
    var daily: ReadingAnnotation.Snapshot?
    var preview: SavedLibrarySnapshot?

    static var bookmarks: FetchDescriptor<ChatMessage> {
        FetchDescriptor(predicate: #Predicate { $0.isBookmarked && !$0.isContextDivider && $0.conversation != nil })
    }

    @concurrent
    static func load(container: ModelContainer, includePreview: Bool, date: Date = .now) async throws -> Self {
        let context = ModelContext(container)
        var notes = FetchDescriptor<ReadingAnnotation>(sortBy: [
            SortDescriptor(\.updatedAt, order: .reverse), SortDescriptor(\.id)
        ])
        var messages = bookmarks
        var result = Self(noteCount: try context.fetchCount(notes), bookmarkCount: try context.fetchCount(messages))
        try Task.checkCancellation()
        var recent = FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.messageCount > 0 && $0.modeRaw != "study" },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        recent.fetchLimit = 1
        if let chat = try context.fetch(recent).first {
            result.recent = Recent(id: chat.id, title: chat.title)
        }
        if result.noteCount > 0 {
            let day = Calendar.current.ordinality(of: .day, in: .year, for: date) ?? 0
            var one = notes
            one.fetchOffset = day % result.noteCount
            one.fetchLimit = 1
            result.daily = try context.fetch(one).first?.snapshot
        }
        guard includePreview else { return result }
        let limit = 3
        notes.fetchLimit = limit
        messages.sortBy = [SortDescriptor(\.bookmarkSortDate, order: .reverse), SortDescriptor(\.id)]
        messages.fetchLimit = limit
        var items = [SavedLibraryItem]()
        // An empty or unsupported legacy message cannot be displayed. Read the
        // next small page only if the previous page did not give us three rows.
        var offset = 0
        while items.count < limit && offset < result.bookmarkCount {
            try Task.checkCancellation()
            messages.fetchOffset = offset
            let rows = try context.fetch(messages)
            items.append(contentsOf: rows.compactMap(SavedLibraryItem.init(message:)))
            guard rows.count == limit else { break }
            offset += rows.count
        }
        items.append(contentsOf: try context.fetch(notes).map { SavedLibraryItem(note: $0.snapshot) })
        if !items.isEmpty {
            result.preview = SavedLibrarySnapshot(Array(SavedLibrarySnapshot(items).items.prefix(limit)))
        }
        return result
    }
}

extension SavedLibrarySnapshot {
    @concurrent
    static func existingBookIDs(for snapshot: Self, in container: ModelContainer) async throws -> Set<UUID> {
        let cited = Set(snapshot.items.compactMap { item -> UUID? in
            if case .book(let citation) = item.origin { return citation.volumeID }
            return nil
        })
        guard !cited.isEmpty else { return [] }
        let context = ModelContext(container)
        var books = FetchDescriptor<BookVolume>()
        books.propertiesToFetch = [\.id]
        var result = Set<UUID>()
        try context.enumerate(books, batchSize: 128) { book in
            try Task.checkCancellation()
            if cited.contains(book.id) { result.insert(book.id) }
        }
        return result
    }

    @concurrent
    static func load(container: ModelContainer) async throws -> Self {
        let context = ModelContext(container)
        var items = [SavedLibraryItem]()
        try context.enumerate(LibraryOverview.bookmarks, batchSize: 128) { row in
            try Task.checkCancellation()
            if let item = SavedLibraryItem(message: row) { items.append(item) }
        }
        try context.enumerate(FetchDescriptor<ReadingAnnotation>(), batchSize: 128) { row in
            try Task.checkCancellation()
            items.append(SavedLibraryItem(note: row.snapshot))
        }
        try Task.checkCancellation()
        return Self(items)
    }
}
