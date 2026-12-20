import SwiftData
import SwiftUI

struct PhoneLibrarySearchButton: View {
    let onOpenSearch: () -> Void

    var body: some View {
        Button(action: onOpenSearch) {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "magnifyingglass")
                    .accessibilityHidden(true)
                Text("搜索书架、收藏、对话和文档")
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .font(.body)
            .foregroundStyle(DS.Surface.inkSecondary)
            .padding(.horizontal, DS.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .background(DS.Surface.neutralChipFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索书架、收藏、对话和文档")
        .accessibilityIdentifier("library.search")
    }
}

struct LibraryResumeReading: View {
    let books: [BookVolume]
    let theme: DS.AccentTheme
    let onResume: (BookVolume) -> Void

    @Query(sort: \ShelfReadingState.updatedTimestamp, order: .reverse) private var readingStates: [ShelfReadingState]

    var body: some View {
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let progress = readingStates.first(where: { $0.updatedTimestamp != nil && byID[$0.bookID] != nil }),
           let book = byID[progress.bookID],
           let chapter = BookshelfChapterPosition(savedIndex: progress.chapter, count: book.chapterTitles.count) {
            Button { onResume(book) } label: {
                HStack(spacing: DS.Spacing.md) {
                    BookshelfBookCover(title: nil, color: BookshelfReadingMetrics.coverColor(for: book), width: 40, height: 56)
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Text("最近在读").font(.caption.weight(.semibold)).foregroundStyle(theme.readableText)
                        Text(verbatim: book.title).font(.headline)
                        Text("上次读到 \(book.chapterTitles[chapter.index])")
                            .font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.forward").foregroundStyle(DS.Surface.inkSecondary).accessibilityHidden(true)
                }
                .dsCard(fill: DS.Surface.card, padding: DS.Spacing.md)
            }
            .buttonStyle(.plain)
            .accessibilityHint("继续阅读")
            .accessibilityIdentifier("workspace.workshop.resumeReading")
        }
    }
}

struct LibrarySearchActions {
    let prepareBookQuote: (BookSearchHit, ReadingCitation, Conversation?) throws -> Conversation
    let openConversation: (Conversation) -> Void
}

struct LibraryIndexResults: View {
    let query: HistorySearchQuery
    let openConversation: (Conversation) -> Void
    let openMessage: (ConversationMessageRoute) -> Void
    let openBookHit: (BookSearchHit) -> Void

    @Environment(\.modelContext) private var context
    @Query private var conversations: [Conversation]
    @State private var session = HistorySearchSession()
    @State private var revision = 0

    var body: some View {
        ConversationSearchResults(
            conversations: conversations, query: query, session: session,
            retry: { revision += 1 },
            onSelectConversation: openConversation,
            onSelectRoute: openMessage,
            onSelectBookHit: openBookHit
        )
        .task(id: ConversationListView.SearchRefresh(query: query, revision: revision)) {
            await session.update(query, in: context.container)
        }
    }
}
