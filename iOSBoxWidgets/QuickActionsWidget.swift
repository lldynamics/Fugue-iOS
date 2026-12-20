import AppIntents
import FugueExtensionShared
import SwiftUI
import WidgetKit

enum QuickEntryActionChoice: String, AppEnum {
    case newChat = "new-chat"
    case voiceNote = "voice-note"
    case scanDocument = "scan-document"
    case review = "daily-review"
    case bookmarks = "bookmarks"

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "快捷动作"
    static let caseDisplayRepresentations: [QuickEntryActionChoice: DisplayRepresentation] = [
        .newChat: DisplayRepresentation(title: "新建对话", image: .init(systemName: "square.and.pencil")),
        .voiceNote: DisplayRepresentation(title: "录音纪要", image: .init(systemName: "waveform.and.mic")),
        .scanDocument: DisplayRepresentation(title: "扫描文档", image: .init(systemName: "doc.viewfinder")),
        .review: DisplayRepresentation(title: "今天复习", image: .init(systemName: "checklist")),
        .bookmarks: DisplayRepresentation(title: "收藏知识库", image: .init(systemName: "bookmark.fill"))
    ]

    var action: QuickEntryAction {
        switch self {
        case .newChat: return .newChat
        case .voiceNote: return .voiceNote
        case .scanDocument: return .scanDocument
        case .review: return .review
        case .bookmarks: return .bookmarks
        }
    }
}

struct QuickActionWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "选择快捷入口"
    static let description = IntentDescription("配置小组件点击后直达的常用功能。")

    @Parameter(title: "快捷动作", default: .newChat)
    var action: QuickEntryActionChoice

    init() {}

    init(action: QuickEntryActionChoice) {
        self.action = action
    }
}

struct QuickLaunchTimelineEntry: TimelineEntry {
    let date: Date
    let action: QuickEntryAction
    let snapshot: WidgetSnapshot
}

struct QuickLaunchTimelineProvider: AppIntentTimelineProvider {
    func recommendations() -> [AppIntentRecommendation<QuickActionWidgetIntent>] {
        [
            AppIntentRecommendation(intent: QuickActionWidgetIntent(action: .newChat), description: String(localized: "新建对话")),
            AppIntentRecommendation(intent: QuickActionWidgetIntent(action: .voiceNote), description: String(localized: "录音纪要")),
            AppIntentRecommendation(intent: QuickActionWidgetIntent(action: .scanDocument), description: String(localized: "扫描文档")),
            AppIntentRecommendation(intent: QuickActionWidgetIntent(action: .bookmarks), description: String(localized: "收藏知识库"))
        ]
    }

    func placeholder(in context: Context) -> QuickLaunchTimelineEntry {
        QuickLaunchTimelineEntry(date: .now, action: .newChat, snapshot: .empty)
    }

    private func makeEntry(for configuration: QuickActionWidgetIntent) -> QuickLaunchTimelineEntry {
        QuickLaunchTimelineEntry(
            date: .now,
            action: configuration.action.action,
            snapshot: WidgetSnapshotStore().load()
        )
    }

    func snapshot(for configuration: QuickActionWidgetIntent, in context: Context) async -> QuickLaunchTimelineEntry {
        makeEntry(for: configuration)
    }

    func timeline(for configuration: QuickActionWidgetIntent, in context: Context) async -> Timeline<QuickLaunchTimelineEntry> {
        let nextRefresh = Calendar.current.date(byAdding: .hour, value: 1, to: .now) ?? .now.addingTimeInterval(3600)
        return Timeline(entries: [makeEntry(for: configuration)], policy: .after(nextRefresh))
    }
}

struct IOSBoxQuickLaunchWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: QuickEntryWidgetKind.quickLaunch,
            intent: QuickActionWidgetIntent.self,
            provider: QuickLaunchTimelineProvider()
        ) { entry in
            QuickLaunchWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("夜奔快捷入口")
        .description("从桌面或锁屏打开夜奔，确认后新建对话、录音或扫描文档，也可直接查看收藏。")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .systemExtraLarge,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline
        ])
    }
}

private struct QuickLaunchWidgetEntryView: View {
    private var topRow: [QuickEntryAction] { Array(entry.action.gridActions.prefix(2)) }
    private var bottomRow: [QuickEntryAction] { Array(entry.action.gridActions.suffix(2)) }

    private enum ConversationRowStyle {
        case inline, compactCard, prominentCard
    }

    @Environment(\.widgetFamily) private var family
    let entry: QuickLaunchTimelineEntry

    private var showRecentTitles: Bool { entry.snapshot.showRecentTitles }

    @ViewBuilder
    private func quickActionButton<Label: View>(
        for action: QuickEntryAction,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Group {
            switch action {
            case .newChat:
                Button(intent: QuickNewChatIntent(), label: label)
                    .buttonStyle(.plain)
            case .voiceNote:
                Button(intent: QuickVoiceNoteIntent(), label: label)
                    .buttonStyle(.plain)
            case .scanDocument:
                Button(intent: QuickScanDocumentIntent(), label: label)
                    .buttonStyle(.plain)
            case .review:
                Link(destination: action.deepLinkURL, label: label).buttonStyle(.plain)
            case .bookmarks:
                Button(intent: QuickBookmarksIntent(), label: label)
                    .buttonStyle(.plain)
            }
        }
        .accessibilityLabel(Text(action.title))
    }

    var body: some View {
        switch family {
        case .systemSmall:
            quickActionButton(for: entry.action) {
                smallHomeView
            }
            .containerBackground(for: .widget) { homeWidgetBackground }

        case .systemMedium:
            mediumHomeView
                .containerBackground(for: .widget) { homeWidgetBackground }

        case .systemLarge:
            largeHomeView
                .containerBackground(for: .widget) { homeWidgetBackground }

        case .systemExtraLarge:
            extraLargeHomeView
                .containerBackground(for: .widget) { homeWidgetBackground }

        case .accessoryCircular:
            quickActionButton(for: entry.action) {
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: entry.action.systemImage)
                        .font(.title3.weight(.semibold))
                        .widgetAccentable()
                }
            }
            .containerBackground(.fill.tertiary, for: .widget)

        case .accessoryRectangular:
            quickActionButton(for: entry.action) {
                HStack(spacing: 8) {
                    Image(systemName: entry.action.systemImage)
                        .font(.title3.weight(.semibold))
                        .widgetAccentable()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("夜奔")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(entry.action.title)
                            .font(.headline)
                            .lineLimit(1)
                        Text(entry.action.subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
            .containerBackground(.fill.tertiary, for: .widget)

        case .accessoryInline:
            Label("夜奔 · \(entry.action.shortTitle)", systemImage: entry.action.systemImage)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(entry.action.deepLinkURL)

        default:
            quickActionButton(for: entry.action) {
                smallHomeView
            }
            .containerBackground(for: .widget) { homeWidgetBackground }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var ink: Color { .primary }
    private var accentInk: Color {
        if contrast == .increased { return ink }
        return colorScheme == .dark ? .cyan : Color(red: 0.00, green: 0.26, blue: 0.37)
    }

    private var homeWidgetBackground: some View {
        LinearGradient(
            colors: colorScheme == .dark ? [
                Color(red: 0.08, green: 0.11, blue: 0.19),
                Color(red: 0.12, green: 0.16, blue: 0.28)
            ] : [.white, Color(red: 0.90, green: 0.95, blue: 1.0)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var smallHomeView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(accentInk)
                Text("夜奔")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ink.opacity(0.85))
                Spacer(minLength: 0)
            }

            Spacer(minLength: 0)

            Image(systemName: entry.action.systemImage)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(accentInk)
                .frame(width: 44, height: 44)
                .background(ink.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.action.title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(ink)
                    .lineLimit(1)
                Text(entry.action.subtitle)
                    .font(.caption2)
                    .foregroundStyle(ink.opacity(0.85))
                    .lineLimit(1)
            }

            if entry.snapshot.bookmarkedCount > 0 {
                Text("收藏 \(entry.snapshot.bookmarkedCount) 条")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(accentInk.opacity(0.9))
            } else {
                Text("轻点直达")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ink.opacity(0.85))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var mediumHomeView: some View {
        VStack(alignment: .leading, spacing: 10) {
            widgetHeader()

            if showRecentTitles && !entry.snapshot.recentConversations.isEmpty {
                HStack(spacing: 8) {
                    ForEach(entry.action.gridActions) { item in
                        actionCard(for: item, cornerRadius: 10, highlightOpacity: 0.20, strokeOpacity: 0.45) {
                            VStack(spacing: 4) {
                                Image(systemName: item.systemImage)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(accentInk)
                                    .widgetAccentable()
                                Text(item.shortTitle)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(ink)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(entry.snapshot.recentConversations.prefix(2))) { item in
                        conversationRowLink(item, style: .inline)
                    }
                }
            } else {
                VStack(spacing: 8) {
                    actionGridRow(topRow)
                    actionGridRow(bottomRow)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var largeHomeView: some View {
        VStack(alignment: .leading, spacing: 10) {
            widgetHeader()

            VStack(spacing: 8) {
                actionGridRow(topRow, expandVertically: false)
                actionGridRow(bottomRow, expandVertically: false)
            }

            Rectangle()
                .fill(ink.opacity(0.10))
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(accentInk.opacity(0.9))
                    Text("最近活跃对话")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ink.opacity(0.82))
                    Spacer(minLength: 0)
                }

                if showRecentTitles && !entry.snapshot.recentConversations.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(entry.snapshot.recentConversations.prefix(4))) { item in
                            conversationRowLink(item, style: .compactCard)
                        }
                    }
                    Spacer(minLength: 0)
                } else {
                    recentPlaceholderCard(compact: true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var extraLargeHomeView: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                widgetHeader(iconFont: .subheadline.weight(.bold), titleFont: .headline.weight(.semibold))

                VStack(spacing: 10) {
                    extraLargeActionRow(topRow)
                    extraLargeActionRow(bottomRow)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Rectangle()
                .fill(ink.opacity(0.12))
                .frame(width: 1)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "text.bubble.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accentInk)
                    Text("最近对话")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    quickActionButton(for: entry.action) {
                        HStack(spacing: 4) {
                            Image(systemName: entry.action.systemImage)
                                .font(.caption2.weight(.bold))
                                .widgetAccentable()
                            Text(entry.action.shortTitle)
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(accentInk)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(accentInk.opacity(0.16), in: Capsule())
                    }
                }

                if showRecentTitles && !entry.snapshot.recentConversations.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(entry.snapshot.recentConversations.prefix(5))) { item in
                            conversationRowLink(item, style: .prominentCard)
                        }
                    }
                    Spacer(minLength: 0)
                } else {
                    recentPlaceholderCard(compact: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func widgetHeader(iconFont: Font = .caption.weight(.bold), titleFont: Font = .subheadline.weight(.semibold)) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(iconFont)
                .foregroundStyle(accentInk)
            Text("夜奔快捷入口")
                .font(titleFont)
                .foregroundStyle(ink)
                .lineLimit(1)
            Spacer(minLength: 8)
            statusBadge
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if entry.snapshot.bookmarkedCount > 0 {
            statusBadgePill(Text("已就绪 \(entry.snapshot.readyModelCount) 模型 · 收藏 \(entry.snapshot.bookmarkedCount)"))
        } else if entry.snapshot.readyModelCount > 0 {
            statusBadgePill(Text("已就绪 \(entry.snapshot.readyModelCount) 模型"))
        }
    }

    private func statusBadgePill(_ text: Text) -> some View {
        text
            .font(.caption2.weight(.medium))
            .foregroundStyle(ink.opacity(0.8))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(ink.opacity(0.12), in: Capsule())
    }

    private func actionCard<Content: View>(
        for item: QuickEntryAction,
        cornerRadius: CGFloat,
        highlightOpacity: Double = 0.18,
        strokeOpacity: Double = 0.4,
        inactiveStroke: Color = .clear,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isHighlighted = item == entry.action
        return quickActionButton(for: item) {
            content()
                .background(
                    isHighlighted ? accentInk.opacity(highlightOpacity) : ink.opacity(0.09),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(isHighlighted ? accentInk.opacity(strokeOpacity) : inactiveStroke, lineWidth: 1)
                )
        }
    }

    private func actionIconBadge(_ systemImage: String, iconFont: Font, size: CGFloat, cornerRadius: CGFloat) -> some View {
        Image(systemName: systemImage)
            .font(iconFont)
            .foregroundStyle(accentInk)
            .widgetAccentable()
            .frame(width: size, height: size)
            .background(ink.opacity(0.12), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private func actionGridRow(_ actions: [QuickEntryAction], expandVertically: Bool = true) -> some View {
        HStack(spacing: 8) {
            ForEach(actions) { item in
                actionCard(for: item, cornerRadius: 12) {
                    HStack(spacing: 8) {
                        actionIconBadge(item.systemImage, iconFont: .subheadline.weight(.semibold), size: 28, cornerRadius: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ink)
                                .lineLimit(1)
                            Text(item.subtitle)
                                .font(.caption2)
                                .foregroundStyle(ink.opacity(0.85))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, maxHeight: expandVertically ? .infinity : nil, alignment: .leading)
                }
            }
        }
    }

    private func extraLargeActionRow(_ actions: [QuickEntryAction]) -> some View {
        HStack(spacing: 10) {
            ForEach(actions) { item in
                actionCard(for: item, cornerRadius: 14, strokeOpacity: 0.45, inactiveStroke: ink.opacity(0.08)) {
                    VStack(alignment: .leading, spacing: 8) {
                        actionIconBadge(item.systemImage, iconFont: .title3.weight(.semibold), size: 34, cornerRadius: 10)
                        Spacer(minLength: 0)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(ink)
                                .lineLimit(1)
                            Text(item.subtitle)
                                .font(.caption2)
                                .foregroundStyle(ink.opacity(0.85))
                                .lineLimit(2)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
    }

    @ViewBuilder
    private func conversationRowLink(_ item: WidgetRecentConversation, style: ConversationRowStyle) -> some View {
        if let url = URL(string: "iosbox://conversation/\(item.id.uuidString)") {
            let prominent = style == .prominentCard
            let isInline = style == .inline
            let showTimestamp = !isInline && item.updatedAt > Date.distantPast.addingTimeInterval(86400)
            Link(destination: url) {
                HStack(spacing: isInline ? 6 : 8) {
                    Image(systemName: item.isPinned ? "pin.fill" : "bubble.left")
                        .font(isInline ? .caption2 : .caption2.weight(.semibold))
                        .foregroundStyle(isInline || !item.isPinned ? accentInk.opacity(isInline ? 0.85 : 0.82) : accentInk)
                        .frame(width: isInline ? nil : 16)

                    Text(item.title)
                        .font(isInline ? .caption : (prominent ? .caption.weight(.semibold) : .caption.weight(.medium)))
                        .foregroundStyle(ink.opacity(isInline ? 0.9 : 0.92))
                        .lineLimit(1)
                        .privacySensitive()

                    Spacer(minLength: isInline ? 0 : 6)

                    if !isInline && item.isPinned {
                        Text("置顶")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(accentInk)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(accentInk.opacity(0.16), in: Capsule())
                    }

                    if showTimestamp {
                        Text(item.updatedAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(ink.opacity(0.85))
                            .lineLimit(1)
                            .multilineTextAlignment(.trailing)
                            .privacySensitive()
                    }

                    if prominent {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(ink.opacity(0.80))
                    }
                }
                .padding(.horizontal, isInline ? 0 : (prominent ? 10 : 9))
                .padding(.vertical, isInline ? 0 : (prominent ? 8 : 6))
                .background(
                    isInline ? .clear : ink.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: prominent ? 10 : 8, style: .continuous)
                )
            }
        }
    }

    private func recentPlaceholderCard(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 10) {
            HStack(spacing: 6) {
                Image(systemName: showRecentTitles ? "sparkles.rectangle.stack" : "lock.shield")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accentInk)
                Group {
                    if showRecentTitles {
                        Text("暂无近期会话，轻点开启新对话或速记")
                    } else {
                        Text("在设置中开启「在桌面小组件显示最近对话标题」后可在此速览近期会话")
                    }
                }
                .font(.caption2)
                .foregroundStyle(ink.opacity(0.85))
                .lineLimit(compact ? 2 : 3)
            }

            Spacer(minLength: 0)

            quickActionButton(for: .newChat) {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.caption.weight(.semibold))
                        .widgetAccentable()
                    Text("立即开始新对话")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(ink)
                .padding(.horizontal, 12)
                .padding(.vertical, compact ? 6 : 8)
                .background(accentInk.opacity(0.24), in: Capsule())
                .overlay(Capsule().strokeBorder(accentInk.opacity(0.45), lineWidth: 1))
            }
        }
        .padding(compact ? 10 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ink.opacity(0.08), lineWidth: 1)
        )
    }
}
