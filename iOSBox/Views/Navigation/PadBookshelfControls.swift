import SwiftUI

enum PadBookshelfSortOption: String, CaseIterable, Identifiable {
    case recentRead
    case recentImported
    case title

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recentRead: return String(localized: "最近阅读")
        case .recentImported: return String(localized: "最近导入")
        case .title: return String(localized: "按书名")
        }
    }
}

enum PadBookshelfFilterOption: String, CaseIterable, Identifiable {
    case all
    case inProgress
    case unread

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return String(localized: "全部")
        case .inProgress: return String(localized: "阅读中")
        case .unread: return String(localized: "未开始")
        }
    }
}

struct PadBookshelfControlBar: View {
    let count: Int
    @Binding var sortRaw: String
    @Binding var useListLayout: Bool
    @Binding var filterOption: PadBookshelfFilterOption
    let theme: DS.AccentTheme

    private var sortOption: PadBookshelfSortOption {
        PadBookshelfSortOption(rawValue: sortRaw) ?? .recentRead
    }

    var body: some View {
        let heading = Text("我的书架（\(count)）")
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DS.Spacing.md) {
                heading.fixedSize()
                filterPills
                Spacer(minLength: DS.Spacing.sm)
                sortAndLayoutControls
            }
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                HStack {
                    heading
                    Spacer()
                    sortAndLayoutControls
                }
                filterPills
            }
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                heading
                sortAndLayoutControls
                ScrollView(.horizontal) { filterPills }
            }
        }
    }

    private var filterPills: some View {
        HStack(spacing: DS.Spacing.xs) {
            ForEach(PadBookshelfFilterOption.allCases) { option in
                let selected = filterOption == option
                Button {
                    filterOption = option
                } label: {
                    Text(verbatim: option.title)
                        .font(.caption.weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected ? theme.readableText : DS.Surface.inkSecondary)
                        .padding(.horizontal, DS.Spacing.md)
                        .frame(minHeight: 32)
                        .background(selected ? theme.softFill : DS.Surface.subtle, in: Capsule())
                        .frame(minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private var sortAndLayoutControls: some View {
        HStack(spacing: DS.Spacing.xs) {
            Menu {
                ForEach(PadBookshelfSortOption.allCases) { option in
                    Button {
                        sortRaw = option.rawValue
                    } label: {
                        Label(option.title, systemImage: sortOption == option ? "checkmark" : "arrow.up.arrow.down")
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.caption2.weight(.semibold))
                    Text(verbatim: sortOption.title)
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(DS.Surface.inkSecondary)
                .padding(.horizontal, DS.Spacing.sm)
                .frame(minHeight: 34)
                .background(DS.Surface.subtle, in: Capsule())
                .frame(minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
            }
            .hoverEffect(.highlight)
            .accessibilityLabel("排序方式")
            .accessibilityValue(Text(verbatim: sortOption.title))

            Button {
                DS.Motion.withAccessibleAnimation(.snappy(duration: 0.2)) {
                    useListLayout.toggle()
                }
            } label: {
                Image(systemName: useListLayout ? "square.grid.2x2" : "list.bullet")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .frame(minWidth: 34, minHeight: 34)
                    .background(DS.Surface.subtle, in: Circle())
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel(useListLayout ? String(localized: "切换为网格视图") : String(localized: "切换为列表视图"))
        }
    }
}

struct PadContinueReadingBanner: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let session: BookshelfReadingSession
    let theme: DS.AccentTheme
    let onOpenSession: (UUID, Bool) -> Void

    var body: some View {
        let position = BookshelfChapterPosition(savedIndex: session.chapterIndex, count: session.book.chapterTitles.count)
        let title = position == nil ? String(localized: "打开共读对话") : String(localized: "继续阅读")
        let spineColor = BookshelfReadingMetrics.coverColor(for: session.book)

        let ctaButton = Button {
            onOpenSession(session.chat.id, position != nil)
        } label: {
            Text(verbatim: title)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, DS.Spacing.lg)
                .frame(minHeight: DS.TouchTarget.minimum)
                .background(theme.solidFill, in: Capsule())
                .foregroundStyle(theme.solidForeground)
        }
        .buttonStyle(.plain)
        .hoverEffect(.lift)
        .accessibilityIdentifier("workspace.workshop.resumeReading")

        let headerSummary = HStack(spacing: DS.Spacing.lg) {
            BookshelfBookCover(
                title: String(session.book.title.prefix(4)),
                color: spineColor,
                width: 54,
                height: 74,
                cornerRadius: DS.Radius.sm,
                spineWidth: 6,
                titleFont: .system(.caption2, design: .serif).weight(.bold),
                titlePadding: EdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
            )

            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                // The button already says 继续阅读; the eyebrow names the section instead.
                Text("最近在读")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.readableText)

                Text(verbatim: session.book.title)
                    .font(.system(.title3, design: .serif).weight(.bold))
                    .foregroundStyle(.primary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)

                if let chapterTitle = session.chapterTitle, !chapterTitle.isEmpty {
                    Text("上次读到 \(chapterTitle)")
                        .font(.subheadline)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                }

                if let position {
                    Text("第 \(position.number) 节")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        ViewThatFits(in: .horizontal) {
            HStack(spacing: DS.Spacing.lg) {
                headerSummary
                ctaButton.fixedSize()
            }
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                headerSummary
                HStack {
                    Spacer(minLength: 0)
                    ctaButton
                }
            }
        }
        .padding(DS.Spacing.lg)
        .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous).strokeBorder(DS.Surface.hairline, lineWidth: 1))
    }
}

struct PadBookshelfEmptyState: View {
    let onPickBookFile: () -> Void

    @ViewBuilder
    private var importActions: some View {
        Button(action: onPickBookFile) {
            Label("从文件导入书籍", systemImage: "book.badge.plus")
        }
        .buttonStyle(.borderedProminent)

        LocalReadingSampleButton()
            .buttonStyle(.bordered)
    }

    var body: some View {
        VStack(spacing: DS.Spacing.lg) {
            ContentUnavailableView {
                Label("书架中暂无文档", systemImage: "books.vertical")
            } description: {
                Text("支持 EPUB、TXT、Markdown 和 PDF（含扫描版离线文字识别）。可直接把文件拖到这里，或先体验本地示例书摘。")
            } actions: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DS.Spacing.md) { importActions }
                    VStack(spacing: DS.Spacing.md) { importActions }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }
}
