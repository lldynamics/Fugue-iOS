import Foundation
import SwiftUI

struct BookshelfReadingSession {
    let book: BookVolume
    let chat: Conversation
    let chapterTitle: String?
    let chapterIndex: Int?
}

/// Shared O(N) reading-state and cover-color projection used by both iPhone (`PhoneLibraryView`)
/// and iPad (`PadBookshelfView`) bookshelf surfaces.
enum BookshelfReadingMetrics {
    private static let coverAccents: [DS.AccentTheme] = [.vermilion, .teal, .cobalt, .amber, .indigo, .graphite]

    static func savedChapterMap(from readingStates: [ShelfReadingState]) -> [UUID: Int] {
        Dictionary(readingStates.map { ($0.bookID, $0.chapter) }, uniquingKeysWith: { first, _ in first })
    }

    static func lastReadDateMap(
        readingStates: [ShelfReadingState],
        conversations: [Conversation]
    ) -> [UUID: Date] {
        var map: [UUID: Date] = [:]
        map.reserveCapacity(readingStates.count)
        for state in readingStates {
            if let ts = state.updatedTimestamp, ts > 0 {
                let candidate = Date(timeIntervalSince1970: ts)
                if let existing = map[state.bookID] {
                    if candidate > existing { map[state.bookID] = candidate }
                } else {
                    map[state.bookID] = candidate
                }
            }
        }
        for chat in conversations {
            guard let id = chat.readingVolumeID else { continue }
            if let existing = map[id] {
                if chat.updatedAt > existing { map[id] = chat.updatedAt }
            } else {
                map[id] = chat.updatedAt
            }
        }
        return map
    }

    static func activeReadingSession(
        books: [BookVolume],
        conversations: [Conversation],
        chapterMap: [UUID: Int],
        readDates: [UUID: Date]
    ) -> BookshelfReadingSession? {
        guard !books.isEmpty else { return nil }
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let candidates = conversations.lazy.compactMap { chat -> (BookVolume, Conversation, Date)? in
            guard let id = chat.readingVolumeID,
                  let book = byID[id],
                  chat.isCompanion(for: id) else { return nil }
            let stamp = max(chat.updatedAt, readDates[id] ?? .distantPast)
            return (book, chat, stamp)
        }
        guard let best = candidates.max(by: { $0.2 < $1.2 }) else { return nil }
        let (book, chat, _) = best
        let index = chapterMap[book.id].map { min(max(0, $0), max(0, book.chapterTitles.count - 1)) }
        let chapter = index.flatMap { book.chapterTitles.indices.contains($0) ? book.chapterTitles[$0] : nil }
        return BookshelfReadingSession(book: book, chat: chat, chapterTitle: chapter, chapterIndex: index)
    }

    static func coverColor(for book: BookVolume) -> Color {
        let hash = book.id.uuidString.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return coverAccents[abs(hash) % coverAccents.count].solidFill
    }
}
