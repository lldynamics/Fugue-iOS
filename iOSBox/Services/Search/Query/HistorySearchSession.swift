import Foundation
import Observation
import SwiftData

// MARK: - Observable Search Session for UI

@MainActor
@Observable
final class HistorySearchSession {
    private let search: ConversationHistorySearch
    private var generation = 0
    private(set) var completed: HistorySearchQuery?
    private(set) var results: [ConversationSearchResult] = []
    private(set) var bookHits: [BookSearchHit] = []
    private(set) var error: String?

    init(search: ConversationHistorySearch = SearchRuntime.shared.historySearch) {
        self.search = search
    }

    var hasAnyResults: Bool {
        !results.isEmpty || !bookHits.isEmpty
    }

    func update(
        _ query: HistorySearchQuery,
        in container: ModelContainer,
        delay: Duration = .milliseconds(160)
    ) async {
        generation += 1
        let current = generation
        guard !query.text.isEmpty else {
            completed = nil
            results = []
            bookHits = []
            error = nil
            return
        }
        do {
            try await Task.sleep(for: delay)
            let matched = try await search.searchAll(for: query, in: container)
            try Task.checkCancellation()
            guard generation == current else { return }
            results = matched.conversations
            bookHits = matched.books
            error = nil
        } catch {
            guard !Task.isCancelled, generation == current else { return }
            self.error = error.localizedDescription
            results = []
            bookHits = []
        }
        completed = query
    }
}
