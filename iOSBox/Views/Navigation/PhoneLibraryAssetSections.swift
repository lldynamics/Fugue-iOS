import SwiftUI

struct PhoneLibraryKnowledgeGridSection: View {
    let readingAnnotationsCount: Int
    let bookmarksCount: Int
    let booksCount: Int
    let theme: DS.AccentTheme
    let onOpenNotes: () -> Void
    let onOpenBookmarks: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let columns = Array(
            repeating: GridItem(.flexible(), spacing: DS.Spacing.sm),
            count: dynamicTypeSize.isAccessibilitySize ? 1 : 2
        )

        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text("知识沉淀")
                .font(.headline)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)

            LazyVGrid(columns: columns, spacing: DS.Spacing.sm) {
                statButtonTile(title: "阅读笔记", count: readingAnnotationsCount, symbol: "book.pages", id: "library.tile.notes",
                               emptyHint: "阅读时选中段落即可保存", action: onOpenNotes)
                statButtonTile(title: "跨会话收藏", count: bookmarksCount, symbol: "bookmark", id: "library.tile.bookmarks",
                               emptyHint: "在回复的「更多」里收藏", action: onOpenBookmarks)
                statLinkTile(title: "语义检索", count: booksCount, symbol: "sparkle.magnifyingglass", id: "library.tile.semantic") {
                    SemanticShelfView()
                }
            }
        }
    }

    private func statButtonTile(title: LocalizedStringKey, count: Int, symbol: String, id: String,
                                emptyHint: LocalizedStringKey? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            statTileContent(title: title, count: count, symbol: symbol, emptyHint: emptyHint)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func statLinkTile<Destination: View>(
        title: LocalizedStringKey,
        count: Int,
        symbol: String,
        id: String,
        emptyHint: LocalizedStringKey? = nil,
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink(destination: destination) {
            statTileContent(title: title, count: count, symbol: symbol, emptyHint: emptyHint)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    /// A zero count shows a one-line hint instead of a large "0", so empty tiles invite action.
    private func statTileContent(title: LocalizedStringKey, count: Int, symbol: String, emptyHint: LocalizedStringKey? = nil) -> some View {
        let showsHint = count == 0 && emptyHint != nil
        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(alignment: .center) {
                DSIconTile(systemImage: symbol, tint: theme.readableText, size: 32, cornerRadius: DS.Radius.xs)
                Spacer()
                if !showsHint {
                    Text(verbatim: "\(count)")
                        .font(.title3.monospacedDigit().weight(.bold))
                        .foregroundStyle(.primary)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if showsHint, let emptyHint {
                    Text(emptyHint)
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
        .contentShape(Rectangle())
    }
}

struct PhoneLibraryDailyHighlightCard: View {
    let highlight: ReadingAnnotation
    let theme: DS.AccentTheme
    let onOpenNotes: () -> Void

    var body: some View {
        Button(action: onOpenNotes) {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "quote.opening")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.readableText)
                        .accessibilityHidden(true)
                    Text("重温摘录")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.readableText)
                    Spacer()
                    Text("《\(highlight.bookTitle)》")
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(1)
                }

                Text(verbatim: highlight.excerpt)
                    .font(.system(.subheadline, design: .serif))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .padding(.leading, DS.Spacing.sm)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(theme.tintColor)
                            .frame(width: 2)
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library.dailyHighlight")
    }
}
