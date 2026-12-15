import SwiftUI

struct PhoneLibrarySavedSection: View {
    let readingAnnotationsCount: Int
    let bookmarksCount: Int
    let theme: DS.AccentTheme
    let onOpenSaved: () -> Void
    let onOpenNotes: () -> Void
    let onOpenBookmarks: () -> Void

    var body: some View {
        VStack(spacing: DS.Spacing.xs) {
            Button(action: onOpenSaved) {
                HStack {
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Text("已保存资料", tableName: "SavedLibrary").font(.headline)
                        Text("查找摘录、批注和收藏，回到出处或引用。", tableName: "SavedLibrary")
                            .font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                    }
                    Spacer(minLength: 0)
                    chevron
                }
                .frame(minHeight: DS.TouchTarget.minimum)
                .padding(.bottom, DS.Spacing.xs)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("library.saved.open")

            Divider()
            collectionRow(title: "阅读笔记", count: readingAnnotationsCount, symbol: "book.pages",
                          emptyHint: "阅读时选中段落即可保存", action: onOpenNotes)
                .accessibilityIdentifier("library.tile.notes")
            Divider()
            collectionRow(title: "对话收藏", count: bookmarksCount, symbol: "bookmark",
                          emptyHint: "在回复的「更多」里收藏", action: onOpenBookmarks)
                .accessibilityIdentifier("library.tile.bookmarks")
        }
        .buttonStyle(.plain)
        .dsCard(fill: DS.Surface.card)
    }

    private var chevron: some View {
        Image(systemName: "chevron.forward")
            .font(.caption.weight(.semibold))
            .foregroundStyle(DS.Surface.inkSecondary)
            .accessibilityHidden(true)
    }

    private func collectionRow(title: LocalizedStringKey, count: Int, symbol: String,
                               emptyHint: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: symbol)
                    .foregroundStyle(theme.readableText)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    Text(title).font(.body)
                    if count == 0 {
                        Text(emptyHint).font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                    }
                }
                Spacer(minLength: 0)
                if count > 0 {
                    Text("共 \(count) 条")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
                chevron
            }
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }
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
