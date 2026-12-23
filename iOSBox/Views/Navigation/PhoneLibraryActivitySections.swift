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
           let book = byID[progress.bookID] {
            HomeReadingRow(book: book, state: progress, featured: true) { onResume(book) }
                .homeEntryCard()
                .accessibilityIdentifier("workspace.workshop.resumeReading")
        }
    }
}

struct LibrarySearchActions {
    let prepareBookQuote: (BookSearchHit, ReadingCitation, Conversation?) throws -> Conversation
    let openConversation: (Conversation) -> Void
}

struct HomeReadingRow: View {
    let book: BookVolume
    let state: ShelfReadingState?
    var featured = false
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: DS.Spacing.md) {
                BookshelfBookCover(title: nil, color: BookshelfReadingMetrics.coverColor(for: book), width: 36, height: 50)
                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    if featured {
                        Text(state == nil ? "最近导入" : "最近在读")
                            .font(.caption.weight(.semibold)).foregroundStyle(AppPreferences.shared.accentTheme.readableText)
                    }
                    Text(verbatim: book.title).font(.headline).lineLimit(2)
                    if let state, let position = BookshelfChapterPosition(savedIndex: state.chapter, count: book.chapterTitles.count) {
                        Text("上次读到 \(book.chapterTitles[position.index])")
                            .font(.subheadline).lineLimit(2).foregroundStyle(DS.Surface.inkSecondary)
                    } else {
                        Text("开始阅读").font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(.vertical, featured ? DS.Spacing.xs : DS.Spacing.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(state == nil ? Text("开始阅读") : Text("继续阅读"))
    }
}

struct HomeReadingRows: View {
    let books: [BookVolume]
    let history: [ShelfReadingState]
    let open: (BookVolume) -> Void

    var body: some View {
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let states = history.filter { $0.updatedTimestamp != nil && byID[$0.bookID] != nil }
        if states.isEmpty && !books.isEmpty {
            Text("最近导入").font(.caption).foregroundStyle(.secondary).padding(.top, DS.Spacing.xs)
            ForEach(books.sorted { $0.importedAt > $1.importedAt }.prefix(5)) { book in
                HomeReadingRow(book: book, state: nil) { open(book) }
                    .accessibilityIdentifier("inbox.reading")
                Divider()
            }
        } else {
            ForEach(states.prefix(5)) { state in
                if let book = byID[state.bookID] {
                    HomeReadingRow(book: book, state: state) { open(book) }
                        .accessibilityIdentifier("inbox.reading")
                    Divider()
                }
            }
        }
    }
}
