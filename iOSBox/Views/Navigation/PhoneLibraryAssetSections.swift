import SwiftUI

struct PhoneLibraryKnowledgeGridSection: View {
    let readingAnnotationsCount: Int
    let bookmarksCount: Int
    let enabledMemoryCount: Int
    let arenaDecisionsCount: Int
    let booksCount: Int
    let showsArena: Bool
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
                statButtonTile(title: "阅读笔记", count: readingAnnotationsCount, symbol: "book.and.pencil", id: "library.tile.notes", action: onOpenNotes)
                statButtonTile(title: "跨会话收藏", count: bookmarksCount, symbol: "bookmark", id: "library.tile.bookmarks", action: onOpenBookmarks)
                statLinkTile(title: "个人记忆", count: enabledMemoryCount, symbol: "brain.head.profile", id: "library.tile.memory") {
                    PersonalMemoryView()
                }
                if showsArena {
                    statLinkTile(title: "模型对比", count: arenaDecisionsCount, symbol: "checkmark.bubble", id: "library.tile.arena") {
                        ArenaDecisionLibrary()
                    }
                } else {
                    statLinkTile(title: "语义检索", count: booksCount, symbol: "sparkle.magnifyingglass", id: "library.tile.semantic") {
                        SemanticShelfView()
                    }
                }
            }
        }
    }

    private func statButtonTile(title: LocalizedStringKey, count: Int, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            statTileContent(title: title, count: count, symbol: symbol)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func statLinkTile<Destination: View>(
        title: LocalizedStringKey,
        count: Int,
        symbol: String,
        id: String,
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink(destination: destination) {
            statTileContent(title: title, count: count, symbol: symbol)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func statTileContent(title: LocalizedStringKey, count: Int, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(alignment: .center) {
                DSIconTile(systemImage: symbol, tint: theme.readableText, size: 32, cornerRadius: DS.Radius.xs)
                Spacer()
                Text(verbatim: "\(count)")
                    .font(.title3.monospacedDigit().weight(.bold))
                    .foregroundStyle(.primary)
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
        .contentShape(Rectangle())
    }
}

struct PhoneLibraryAssistantsToolsSection: View {
    let booksEmpty: Bool
    let presetsCount: Int
    let friendCount: Int
    let roundtableCount: Int
    let dueCoachCount: Int
    let preferences: AppPreferences
    let theme: DS.AccentTheme
    let onOpenSection: (AssistantListView.WorkshopSection) -> Void
    let onOpenCoachHub: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(alignment: .center) {
                Text("助手与学习")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                OptionalModuleControls(compact: true)
            }

            VStack(spacing: 0) {
                let showsSemanticRow = !booksEmpty && preferences.showsArena

                if showsSemanticRow {
                    NavigationLink {
                        SemanticShelfView()
                    } label: {
                        groupedRowContent(title: String(localized: "书架语义检索"), countText: nil, symbol: "sparkle.magnifyingglass")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("library.semanticSearch")

                    sectionRowDivider
                }
                shortcutRow(.presets, title: "助手预设", countText: "\(presetsCount)", symbol: "sparkles")

                if preferences.showsBookFriends {
                    sectionRowDivider
                    shortcutRow(.friends, title: "好友", countText: friendCount > 0 ? "\(friendCount)" : nil, symbol: "person.2")
                }

                if preferences.showsGroupChat {
                    sectionRowDivider
                    shortcutRow(.roundtables, title: "圆桌沙龙", countText: "\(roundtableCount)", symbol: "person.3")
                }

                if preferences.showsEnglishCoach {
                    sectionRowDivider
                    Button(action: onOpenCoachHub) {
                        groupedRowContent(
                            title: String(localized: "语习私教"),
                            countText: dueCoachCount > 0 ? "\(dueCoachCount)" : nil,
                            symbol: "waveform.and.mic"
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("workspace.workshop.study")
                }
            }
            .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
            )
        }
    }

    private var sectionRowDivider: some View {
        Divider().overlay(DS.Surface.hairline).padding(.leading, 48)
    }

    private func shortcutRow(
        _ section: AssistantListView.WorkshopSection,
        title: String.LocalizationValue,
        countText: String?,
        symbol: String
    ) -> some View {
        Button {
            onOpenSection(section)
        } label: {
            groupedRowContent(title: String(localized: title), countText: countText, symbol: symbol)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workspace.workshop.\(section.id)")
    }

    private func groupedRowContent(title: String, countText: String?, symbol: String) -> some View {
        HStack(spacing: DS.Spacing.md) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(theme.readableText)
                .frame(width: 24)
                .accessibilityHidden(true)

            Text(verbatim: title)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let countText, !countText.isEmpty {
                Text(verbatim: countText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(DS.Surface.inkSecondary)
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(DS.Surface.inkSecondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, DS.Spacing.md)
        .padding(.vertical, DS.Spacing.xs)
        .frame(minHeight: DS.TouchTarget.minimum)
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
