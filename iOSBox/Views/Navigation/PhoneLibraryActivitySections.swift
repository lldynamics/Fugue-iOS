import SwiftUI

struct PhoneLibrarySearchButton: View {
    let onOpenSearch: () -> Void

    var body: some View {
        Button(action: onOpenSearch) {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "magnifyingglass")
                    .accessibilityHidden(true)
                Text("搜索对话与书架")
                    .lineLimit(1)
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
        .accessibilityLabel("搜索对话与书架")
        .accessibilityIdentifier("library.search")
    }
}

struct PhoneLibraryContinueReadingCard: View {
    let session: BookshelfReadingSession
    let theme: DS.AccentTheme
    let onResumeReading: (Conversation) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let position = BookshelfChapterPosition(savedIndex: session.chapterIndex, count: session.book.chapterTitles.count)
        let spineColor = BookshelfReadingMetrics.coverColor(for: session.book)
        let large = dynamicTypeSize.isAccessibilitySize

        Button {
            onResumeReading(session.chat)
        } label: {
            let layout = large
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.md))
                : AnyLayout(HStackLayout(alignment: .center, spacing: DS.Spacing.md))
            layout {
                HStack(alignment: .center, spacing: DS.Spacing.md) {
                    BookshelfBookCover(
                        title: session.book.title,
                        color: spineColor,
                        width: 50,
                        height: 68,
                        cornerRadius: DS.Radius.xs,
                        titlePadding: EdgeInsets(top: 0, leading: 10, bottom: 6, trailing: 6)
                    )

                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Text("继续阅读")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.readableText)

                        Text(verbatim: session.book.title)
                            .font(.system(.headline, design: .serif).weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(large ? 2 : 1)

                        if let chapterTitle = session.chapterTitle, !chapterTitle.isEmpty {
                            Text("上次读到 \(chapterTitle)")
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .lineLimit(1)
                        }

                        if let position {
                            Text("第 \(position.number) 节")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text("继续阅读")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.solidForeground)
                    .padding(.horizontal, DS.Spacing.md)
                    .frame(maxWidth: large ? .infinity : nil, minHeight: DS.TouchTarget.minimum)
                    .background(theme.solidFill, in: Capsule())
            }
            .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workspace.workshop.resumeReading")
    }
}

struct PhoneLibraryPausedPracticeRow: View {
    let paused: CoachPracticeSession
    let theme: DS.AccentTheme
    let onResume: () -> Void

    var body: some View {
        Button(action: onResume) {
            HStack(spacing: DS.Spacing.md) {
                DSIconTile(systemImage: "waveform", tint: theme.readableText, size: 36, cornerRadius: DS.Radius.sm)
                VStack(alignment: .leading, spacing: 2) {
                    Text("继续上次练习")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(verbatim: "\(paused.profile.languageName) · \(paused.displayTitle)")
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: DS.TouchTarget.minimum)
            .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct PhoneLibraryBookshelfPreviewSection: View {
    let books: [BookVolume]
    let savedChapterMap: [UUID: Int]
    let importingBook: Bool
    let theme: DS.AccentTheme
    let onOpenAllBooks: () -> Void
    let onPickBookFile: () -> Void
    let onSelectBook: (BookVolume) -> Void

    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(alignment: .center) {
                HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.xs) {
                    Text("我的书架")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(.isHeader)
                    if !books.isEmpty {
                        Text(verbatim: "· \(books.count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(DS.Surface.inkSecondary)
                    }
                }
                Spacer()
                Button(action: onOpenAllBooks) {
                    HStack(spacing: DS.Spacing.xxs) {
                        Text("全部")
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.readableText)
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("书架"))
                .accessibilityIdentifier("workspace.workshop.books")
            }

            if books.isEmpty {
                VStack(spacing: DS.Spacing.md) {
                    DSIconTile(systemImage: "books.vertical", tint: theme.readableText, size: 44, cornerRadius: DS.Radius.md)
                    VStack(spacing: DS.Spacing.xxs) {
                        Text("书架中暂无文档")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("支持 EPUB、TXT、Markdown 和 PDF（含扫描版离线文字识别）。")
                            .font(.caption)
                            .foregroundStyle(DS.Surface.inkSecondary)
                            .multilineTextAlignment(.center)
                    }
                    HStack(spacing: DS.Spacing.sm) {
                        Button(action: onPickBookFile) {
                            Label("从文件导入书籍", systemImage: "book.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(importingBook)

                        LocalReadingSampleButton()
                            .buttonStyle(.bordered)
                    }
                    .font(.caption.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
            } else if widthClass == .regular && !dynamicTypeSize.isAccessibilitySize {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: DS.Spacing.sm) {
                    ForEach(Array(books.prefix(8))) { shelfPreviewCard($0, fillsColumn: true) }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: DS.Spacing.sm) {
                        ForEach(Array(books.prefix(8))) { book in
                            shelfPreviewCard(book)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func shelfPreviewCard(_ book: BookVolume, fillsColumn: Bool = false) -> some View {
        let position = BookshelfChapterPosition(savedIndex: savedChapterMap[book.id], count: book.chapterTitles.count)
        let spineColor = BookshelfReadingMetrics.coverColor(for: book)
        let cardWidth: CGFloat = dynamicTypeSize.isAccessibilitySize ? 156 : 112

        return Button {
            onSelectBook(book)
        } label: {
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                BookshelfBookCover(
                    title: book.title,
                    color: spineColor,
                    height: 82,
                    cornerRadius: DS.Radius.xs,
                    titlePadding: EdgeInsets(top: 0, leading: 10, bottom: 6, trailing: 6)
                )
                .frame(maxWidth: .infinity)

                Text(verbatim: book.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let position {
                    Text("读至第 \(position.number) 节")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(DS.Surface.inkSecondary)
                } else {
                    Text("尚未开始阅读")
                        .font(.caption2)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(1)
                }
            }
            .frame(width: fillsColumn ? nil : cardWidth, alignment: .leading)
            .frame(maxWidth: fillsColumn ? .infinity : nil, alignment: .leading)
            .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.card, padding: DS.Spacing.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(position == nil ? Text("开始阅读《\(book.title)》") : Text("继续阅读《\(book.title)》"))
    }
}
