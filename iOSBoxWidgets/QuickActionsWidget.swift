import AppIntents
import FugueExtensionShared
import SwiftUI
import WidgetKit

enum QuickEntryActionChoice: String, AppEnum {
    case newChat = "new-chat"
    case voiceNote = "voice-note"
    case scanDocument = "scan-document"
    case bookmarks = "bookmarks"

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "快捷动作"
    static let caseDisplayRepresentations: [QuickEntryActionChoice: DisplayRepresentation] = [
        .newChat: DisplayRepresentation(title: "新建对话", image: .init(systemName: "square.and.pencil")),
        .voiceNote: DisplayRepresentation(title: "录音纪要", image: .init(systemName: "waveform.and.mic")),
        .scanDocument: DisplayRepresentation(title: "扫描文档", image: .init(systemName: "doc.viewfinder")),
        .bookmarks: DisplayRepresentation(title: "收藏知识库", image: .init(systemName: "bookmark.fill"))
    ]

    var action: QuickEntryAction {
        switch self {
        case .newChat: return .newChat
        case .voiceNote: return .voiceNote
        case .scanDocument: return .scanDocument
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

    func snapshot(for configuration: QuickActionWidgetIntent, in context: Context) async -> QuickLaunchTimelineEntry {
        QuickLaunchTimelineEntry(
            date: .now,
            action: configuration.action.action,
            snapshot: WidgetSnapshotStore().load()
        )
    }

    func timeline(for configuration: QuickActionWidgetIntent, in context: Context) async -> Timeline<QuickLaunchTimelineEntry> {
        let entry = QuickLaunchTimelineEntry(
            date: .now,
            action: configuration.action.action,
            snapshot: WidgetSnapshotStore().load()
        )
        let nextRefresh = Calendar.current.date(byAdding: .hour, value: 1, to: .now) ?? .now.addingTimeInterval(3600)
        return Timeline(entries: [entry], policy: .after(nextRefresh))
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
    @Environment(\.widgetFamily) private var family
    @AppStorage(WidgetSnapshotStore.sharedLockKey, store: UserDefaults(suiteName: WidgetSnapshotStore.groupID)) private var appLockEnabled = true
    @AppStorage(WidgetSnapshotStore.recentTitlesKey, store: UserDefaults(suiteName: WidgetSnapshotStore.groupID)) private var allowsRecentTitles = false
    let entry: QuickLaunchTimelineEntry

    private var showRecentTitles: Bool { !appLockEnabled && allowsRecentTitles && entry.snapshot.showRecentTitles }

    @ViewBuilder
    private func quickActionButton<Label: View>(
        for action: QuickEntryAction,
        @ViewBuilder label: () -> Label
    ) -> some View {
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
        case .bookmarks:
            Button(intent: QuickBookmarksIntent(), label: label)
                .buttonStyle(.plain)
        }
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

    private var homeWidgetBackground: some View {
        LinearGradient(
            colors: [
                Color(red: 0.08, green: 0.11, blue: 0.19),
                Color(red: 0.12, green: 0.16, blue: 0.28)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var smallHomeView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.cyan)
                Text("夜奔")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer(minLength: 0)
            }

            Spacer(minLength: 0)

            Image(systemName: entry.action.systemImage)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.cyan)
                .frame(width: 44, height: 44)
                .background(.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.action.title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(entry.action.subtitle)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }

            if entry.snapshot.bookmarkedCount > 0 {
                Text("收藏 \(entry.snapshot.bookmarkedCount) 条")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.cyan.opacity(0.9))
            } else {
                Text("轻点直达")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.58))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var mediumHomeView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.cyan)
                Text("夜奔快捷入口")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 8)
                statusBadge
            }

            if showRecentTitles && !entry.snapshot.recentConversations.isEmpty {
                HStack(spacing: 8) {
                    ForEach(QuickEntryAction.allCases) { item in
                        let isHighlighted = item == entry.action
                        quickActionButton(for: item) {
                            VStack(spacing: 4) {
                                Image(systemName: item.systemImage)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.cyan)
                                    .widgetAccentable()
                                Text(item.shortTitle)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                isHighlighted ? .cyan.opacity(0.20) : .white.opacity(0.1),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(isHighlighted ? .cyan.opacity(0.45) : .clear, lineWidth: 1)
                            )
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(entry.snapshot.recentConversations.prefix(2))) { item in
                        if let url = URL(string: "iosbox://conversation/\(item.id.uuidString)") {
                            Link(destination: url) {
                                HStack(spacing: 6) {
                                    Image(systemName: item.isPinned ? "pin.fill" : "bubble.left")
                                        .font(.caption2)
                                        .foregroundStyle(.cyan.opacity(0.85))
                                    Text(item.title)
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.9))
                                        .lineLimit(1)
                                        .privacySensitive()
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }
                }
            } else {
                let topRow = [QuickEntryAction.newChat, QuickEntryAction.voiceNote]
                let bottomRow = [QuickEntryAction.scanDocument, QuickEntryAction.bookmarks]
                VStack(spacing: 8) {
                    actionGridRow(topRow)
                    actionGridRow(bottomRow)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var largeHomeView: some View {
        let topRow = [QuickEntryAction.newChat, QuickEntryAction.voiceNote]
        let bottomRow = [QuickEntryAction.scanDocument, QuickEntryAction.bookmarks]
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.cyan)
                Text("夜奔快捷入口")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 8)
                statusBadge
            }

            VStack(spacing: 8) {
                actionGridRow(topRow, expandVertically: false)
                actionGridRow(bottomRow, expandVertically: false)
            }

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.cyan.opacity(0.9))
                    Text("最近活跃对话")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.82))
                    Spacer(minLength: 0)
                }

                if showRecentTitles && !entry.snapshot.recentConversations.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(entry.snapshot.recentConversations.prefix(4))) { item in
                            conversationLinkRow(item, prominent: false)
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
        let topRow = [QuickEntryAction.newChat, QuickEntryAction.voiceNote]
        let bottomRow = [QuickEntryAction.scanDocument, QuickEntryAction.bookmarks]
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.cyan)
                    Text("夜奔快捷入口")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    statusBadge
                }

                VStack(spacing: 10) {
                    extraLargeActionRow(topRow)
                    extraLargeActionRow(bottomRow)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 1)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "text.bubble.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.cyan)
                    Text("最近对话与草稿")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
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
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.cyan.opacity(0.16), in: Capsule())
                    }
                }

                if showRecentTitles && !entry.snapshot.recentConversations.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(entry.snapshot.recentConversations.prefix(5))) { item in
                            conversationLinkRow(item, prominent: true)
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

    @ViewBuilder
    private var statusBadge: some View {
        if entry.snapshot.bookmarkedCount > 0 {
            Text("已就绪 \(entry.snapshot.readyModelCount) 模型 · 收藏 \(entry.snapshot.bookmarkedCount)")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.8))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.white.opacity(0.12), in: Capsule())
        } else if entry.snapshot.readyModelCount > 0 {
            Text("已就绪 \(entry.snapshot.readyModelCount) 模型")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.8))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.white.opacity(0.12), in: Capsule())
        }
    }

    private func actionGridRow(_ actions: [QuickEntryAction], expandVertically: Bool = true) -> some View {
        HStack(spacing: 8) {
            ForEach(actions) { item in
                let isHighlighted = item == entry.action
                quickActionButton(for: item) {
                    HStack(spacing: 8) {
                        Image(systemName: item.systemImage)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.cyan)
                            .widgetAccentable()
                            .frame(width: 28, height: 28)
                            .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(item.subtitle)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, maxHeight: expandVertically ? .infinity : nil, alignment: .leading)
                    .background(
                        isHighlighted ? .cyan.opacity(0.18) : .white.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(isHighlighted ? .cyan.opacity(0.4) : .clear, lineWidth: 1)
                    )
                }
            }
        }
    }

    private func extraLargeActionRow(_ actions: [QuickEntryAction]) -> some View {
        HStack(spacing: 10) {
            ForEach(actions) { item in
                let isHighlighted = item == entry.action
                quickActionButton(for: item) {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: item.systemImage)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.cyan)
                            .widgetAccentable()
                            .frame(width: 34, height: 34)
                            .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        Spacer(minLength: 0)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(item.subtitle)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.70))
                                .lineLimit(2)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(
                        isHighlighted ? .cyan.opacity(0.18) : .white.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(isHighlighted ? .cyan.opacity(0.45) : .white.opacity(0.08), lineWidth: 1)
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func conversationLinkRow(_ item: WidgetRecentConversation, prominent: Bool) -> some View {
        if let url = URL(string: "iosbox://conversation/\(item.id.uuidString)") {
            let stamp = relativeTimeText(for: item.updatedAt)
            Link(destination: url) {
                HStack(spacing: 8) {
                    Image(systemName: item.isPinned ? "pin.fill" : "bubble.left")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(item.isPinned ? .cyan : .cyan.opacity(0.82))
                        .frame(width: 16)

                    Text(item.title)
                        .font(prominent ? .caption.weight(.semibold) : .caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .privacySensitive()

                    Spacer(minLength: 6)

                    if item.isPinned {
                        Text("置顶")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.cyan.opacity(0.16), in: Capsule())
                    }

                    if !stamp.isEmpty {
                        Text(verbatim: stamp)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.54))
                            .lineLimit(1)
                            .privacySensitive()
                    }

                    if prominent {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.36))
                    }
                }
                .padding(.horizontal, prominent ? 10 : 9)
                .padding(.vertical, prominent ? 8 : 6)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: prominent ? 10 : 8, style: .continuous))
            }
        }
    }

    private func recentPlaceholderCard(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 10) {
            HStack(spacing: 6) {
                Image(systemName: showRecentTitles ? "sparkles.rectangle.stack" : "lock.shield")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.cyan)
                Group {
                    if showRecentTitles {
                        Text("暂无近期会话，轻点开启新的推演或速记")
                    } else {
                        Text("在设置中开启「在桌面小组件显示最近对话标题」后可在此速览近期会话")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(compact ? 2 : 3)
            }

            Spacer(minLength: 0)

            quickActionButton(for: .newChat) {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.caption.weight(.semibold))
                        .widgetAccentable()
                    Text("立即开始新推演")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, compact ? 6 : 8)
                .background(.cyan.opacity(0.24), in: Capsule())
                .overlay(Capsule().strokeBorder(.cyan.opacity(0.45), lineWidth: 1))
            }
        }
        .padding(compact ? 10 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 1)
        )
    }

    private func relativeTimeText(for date: Date) -> String {
        guard date > Date.distantPast.addingTimeInterval(86400) else { return "" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: entry.date)
    }
}
