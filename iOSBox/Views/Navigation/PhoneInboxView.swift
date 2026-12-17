import SwiftUI

enum PhoneComposeEntry {
    case writing, attachments
}

struct PhoneInboxLayoutMetrics: Equatable {
    let usesTwoColumns: Bool
    let leadingColumnWidth: CGFloat?
    let trailingColumnWidth: CGFloat?
    let centerGutter: CGFloat
    let isCompactHeight: Bool

    static func resolve(
        containerSize: CGSize,
        verticalDivision: CGRect? = nil,
        horizontalPadding: CGFloat = DS.Spacing.xl
    ) -> PhoneInboxLayoutMetrics {
        let isCompactHeight = containerSize.height > 0 && containerSize.height < 700
        let minColumnWidth: CGFloat = 310
        let defaultGutter: CGFloat = 32
        guard containerSize.width >= 720 else {
            return PhoneInboxLayoutMetrics(
                usesTwoColumns: false,
                leadingColumnWidth: nil,
                trailingColumnWidth: nil,
                centerGutter: 0,
                isCompactHeight: isCompactHeight
            )
        }
        let innerWidth = containerSize.width - horizontalPadding * 2
        if let division = verticalDivision, !division.isNull, !division.isEmpty {
            let gutter = max(defaultGutter, division.width + 24)
            let extraHalf = (gutter - division.width) / 2
            let left = division.minX - horizontalPadding - extraHalf
            let right = (containerSize.width - horizontalPadding) - (division.maxX + extraHalf)
            if left >= minColumnWidth && right >= minColumnWidth {
                return PhoneInboxLayoutMetrics(
                    usesTwoColumns: true,
                    leadingColumnWidth: left,
                    trailingColumnWidth: right,
                    centerGutter: gutter,
                    isCompactHeight: isCompactHeight
                )
            }
        }
        let colWidth = (innerWidth - defaultGutter) / 2
        let fitsTwo = colWidth >= minColumnWidth
        return PhoneInboxLayoutMetrics(
            usesTwoColumns: fitsTwo,
            leadingColumnWidth: fitsTwo ? colWidth : nil,
            trailingColumnWidth: fitsTwo ? colWidth : nil,
            centerGutter: fitsTwo ? defaultGutter : 0,
            isCompactHeight: isCompactHeight
        )
    }
}

/// One date style for every conversation list: 今天 / 昨天 / weekday / month-day / full date.
/// Avoids live-ticking relative times ("9 秒") that pull attention in long lists.
enum ConversationDateLabel {
    static func text(for date: Date, calendar: Calendar = .current, now: Date = .now) -> Text {
        if calendar.isDateInToday(date) { return Text("今天") }
        if calendar.isDateInYesterday(date) { return Text("昨天") }
        if let lastWeek = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: now)),
           date > lastWeek, date < now {
            return Text(date, format: .dateTime.weekday(.abbreviated))
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) { return Text(date, format: .dateTime.month().day()) }
        return Text(date, style: .date)
    }
}

struct PhoneInboxView<Preview: View>: View {
    let conversations: [Conversation]
    let theme: DS.AccentTheme
    let studyEntry: StudyHomeButton
    let preview: (Conversation) -> Preview
    let openConversation: (Conversation) -> Void
    let resumeDraft: (Conversation) -> Void
    let compose: (PhoneComposeEntry) -> Void
    let openArchive: () -> Void
    let search: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.calendar) private var calendar
    @State private var layout = PhoneInboxLayoutMetrics.resolve(containerSize: .zero)
    @AppStorage("home.showShortcuts") private var shortcuts = false
    @AppStorage("home.hideLearning") private var hideLearning = false
    @State private var homeOptions = false
    @State private var showsDrafts = false
    @State private var selectedDraftID: UUID?
    private let drafts = ChatDraftStore.shared

    var body: some View {
        let studyID = studyEntry.conversation?.id
        let resume = ConversationHomeResume.resolve(
            from: conversations, excluding: studyID, draftDates: drafts.draftDates
        )
        let featuredIDs = resume.featuredIDs
        let otherChats = conversations.lazy.filter { !featuredIDs.contains($0.id) && $0.modeRaw != "study" && !$0.isDeleted }
        // Fill the space above the compose bar instead of stopping at three rows.
        let recentLimit = layout.isCompactHeight ? 3 : (layout.usesTwoColumns ? 8 : 5)
        let activeRecent = Array(otherChats.filter { $0.messageCount > 0 }.prefix(recentLimit))
        let recent = activeRecent.isEmpty ? Array(otherChats.prefix(recentLimit)) : activeRecent
        let sectionSpacing = layout.isCompactHeight ? DS.Spacing.sm : DS.Spacing.md
        let rowPadding = layout.isCompactHeight ? DS.Spacing.sm : DS.Spacing.md

        VStack(spacing: 0) {
            if conversations.isEmpty {
                VStack(spacing: 0) {
                    searchButton.padding(.horizontal, DS.Spacing.xl)
                    if shortcuts { HomeShortcutRow().padding(.horizontal, DS.Spacing.xl) }
                    if !hideLearning { studyEntry.padding(.horizontal, DS.Spacing.xl).padding(.top, DS.Spacing.sm) }
                    emptyState
                }
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                composeBar(horizontalPadding: DS.Spacing.xl)
                    .frame(maxWidth: 720)
                    .frame(maxWidth: .infinity)
            } else if layout.usesTwoColumns,
                      let leadingWidth = layout.leadingColumnWidth,
                      let trailingWidth = layout.trailingColumnWidth {
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: sectionSpacing) {
                                searchButton
                                entryCards(resume)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, DS.Spacing.sm)
                            .padding(.bottom, DS.Spacing.lg)
                        }
                        composeBar(horizontalPadding: 0)
                    }
                    .frame(width: leadingWidth, alignment: .leading)
                    .frame(maxHeight: .infinity)

                    Divider()
                        .opacity(0.6)
                        .padding(.vertical, DS.Spacing.sm)
                        .frame(width: layout.centerGutter)
                        .accessibilityHidden(true)

                    ScrollView {
                        recentSection(resume, recent: recent, rowPadding: rowPadding)
                            .padding(.top, DS.Spacing.xs)
                            .padding(.bottom, DS.Spacing.xl)
                    }
                    .frame(width: trailingWidth, alignment: .leading)
                    .frame(maxHeight: .infinity)
                }
                .padding(.horizontal, DS.Spacing.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: sectionSpacing) {
                        searchButton
                        entryCards(resume)
                        recentSection(resume, recent: recent, rowPadding: rowPadding)
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, DS.Spacing.xl)
                    .padding(.top, DS.Spacing.sm)
                    .padding(.bottom, DS.Spacing.xl)
                }
                .overlay(alignment: .bottom) {
                    // Soft edge so rows fade out above the compose bar instead of being cut.
                    LinearGradient(colors: [DS.Surface.canvas.opacity(0), DS.Surface.canvas],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: DS.Spacing.xl)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                composeBar(horizontalPadding: DS.Spacing.xl)
                    .frame(maxWidth: 720)
                    .frame(maxWidth: .infinity)
            }
        }
        .onGeometryChange(for: PhoneInboxLayoutMetrics.self) { proxy in
            var division: CGRect?
            if #available(iOS 27.1, *) {
                let bounds = CGRect(origin: .zero, size: proxy.size)
                division = proxy.reservedRegions(kind: .division).compactMap { region -> CGRect? in
                    guard region.frame.height > region.frame.width else { return nil }
                    let expanded = CGRect(
                        x: region.frame.minX - region.margins.leading,
                        y: region.frame.minY - region.margins.top,
                        width: region.frame.width + region.margins.leading + region.margins.trailing,
                        height: region.frame.height + region.margins.top + region.margins.bottom
                    ).intersection(bounds)
                    guard !expanded.isNull, expanded.minX > 0, expanded.maxX < bounds.width else { return nil }
                    return expanded
                }.first
            }
            return PhoneInboxLayoutMetrics.resolve(containerSize: proxy.size, verticalDivision: division)
        } action: { layout = $0 }
        .buttonStyle(.plain)
        .background(DS.Surface.canvas)
        .navigationTitle("对话")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { homeOptions = true } label: { Label("自定义首页", systemImage: "slider.horizontal.3") }
            }
            if resume.needsDraftPicker {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showsDrafts = true
                    } label: {
                        HStack(spacing: DS.Spacing.xs) {
                            Text("全部草稿")
                            Text(resume.draftCount, format: .number).monospacedDigit()
                        }
                        .font(.subheadline.weight(.medium))
                    }
                    .accessibilityIdentifier("inbox.allDrafts")
                }
            }
        }
        .sheet(isPresented: $homeOptions) { HomeOptions() }
        .sheet(isPresented: $showsDrafts, onDismiss: {
            defer { selectedDraftID = nil }
            guard let id = selectedDraftID, drafts.draftDates[id] != nil,
                  let chat = conversations.first(where: { $0.id == id && !$0.isDeleted }) else { return }
            resumeDraft(chat)
        }) {
            draftPicker(resume.orderedDrafts)
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await drafts.loadInboxPreviews() }
        }
    }

    private func recentSection(_ resume: ConversationHomeResume, recent: [Conversation], rowPadding: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if resume.standaloneRecent != nil || !recent.isEmpty {
                    Text("最近对话").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                }
                Spacer()
                Button(action: openArchive) {
                    HStack(spacing: DS.Spacing.xxs) {
                        Text("全部对话")
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).accessibilityHidden(true)
                    }
                    .font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("inbox.archive")
            }
            if let chat = resume.standaloneRecent {
                recentRow(chat, verticalPadding: rowPadding, isLatest: true) {
                    if resume.recentHasDraft { resumeDraft(chat) }
                    else { openConversation(chat) }
                }
                .accessibilityIdentifier("inbox.resumeRecent")
                Divider().accessibilityHidden(true)
            }
            ForEach(recent) { chat in
                recentRow(chat, verticalPadding: rowPadding) { openConversation(chat) }
                    .accessibilityIdentifier("inbox.recent.\(chat.id.uuidString)")
                Divider().accessibilityHidden(true)
            }
        }
    }

    private func draftPicker(_ chats: [Conversation]) -> some View {
        NavigationStack {
            List(chats) { chat in
                Button {
                    guard selectedDraftID == nil else { return }
                    selectedDraftID = chat.id
                    AppPreferences.shared.triggerSelectionHaptic()
                    showsDrafts = false
                } label: {
                    VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                        let summary = drafts.previews[chat.id]?.summary
                        Text(verbatim: summary ?? chat.title).font(.headline)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                        if summary != nil, !Conversation.isDefaultTitle(chat.title), summary != chat.title {
                            Text(verbatim: chat.title).font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        }
                        if let date = drafts.draftDates[chat.id] {
                            Text(date, format: .dateTime.month().day().hour().minute())
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("inbox.draft.\(chat.id.uuidString)")
                .listRowBackground(DS.Surface.card)
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.canvas)
            .navigationTitle("全部草稿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showsDrafts = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// Opens the full history search.
    private var searchButton: some View {
        Button(action: search) {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                Text("搜索对话与书架").lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(.body)
            .foregroundStyle(DS.Surface.inkSecondary)
            .padding(.horizontal, DS.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .background(DS.Surface.neutralChipFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .contentShape(Rectangle())
        }
        .accessibilityLabel("搜索对话与书架")
        .accessibilityIdentifier("inbox.search")
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("还没有对话", systemImage: "text.bubble")
        } description: {
            Text("在下方写个新问题开始，也可以点 ＋ 附上照片、文件或扫描文档。")
        } actions: {
            LocalReadingSampleButton()
        }
        .foregroundStyle(DS.Surface.inkSecondary)
        .frame(maxHeight: .infinity)
    }

    private func entryCards(_ resume: ConversationHomeResume) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            if let draft = resume.latestDraft {
                ConversationHomeResumeButton(
                    conversation: draft, kind: .draft, summary: drafts.previews[draft.id]?.summary, theme: theme
                ) { resumeDraft(draft) }
                .accessibilityIdentifier("inbox.resume")
            }
            // StudyHomeButton owns the learning sheet. Keep it mounted when completing
            // a lesson changes the home card's priority while the journal is visible.
            if shortcuts { HomeShortcutRow() }
            if !hideLearning { studyEntry.homeEntryCard(emphasized: resume.latestDraft == nil && studyEntry.hasProgress) }
        }
    }

    private func recentRow(_ chat: Conversation, verticalPadding: CGFloat, isLatest: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xxs))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: DS.Spacing.sm))
                layout {
                    HStack(spacing: DS.Spacing.xs) {
                        Text(verbatim: chat.title).font(.headline)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        if chat.isGroupMode {
                            DSBadge(text: "群聊", style: .accent(theme))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if isLatest {
                        Text("继续最近对话", tableName: "ConversationHome")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(theme.readableText)
                    } else {
                        dateLabel(chat.updatedAt).font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                preview(chat)
            }
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private func dateLabel(_ date: Date) -> Text {
        ConversationDateLabel.text(for: date, calendar: calendar)
    }

    private func composeBar(horizontalPadding: CGFloat) -> some View {
        HStack(spacing: 0) {
            Button { compose(.attachments) } label: {
                Image(systemName: "plus").font(.title3.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("添加附件并新建对话")
            .accessibilityIdentifier("inbox.attach")
            Rectangle().fill(DS.Surface.strongBorder).frame(width: 1, height: 20).accessibilityHidden(true)
            Button { compose(.writing) } label: {
                Text("开始对话")
                    .font(.headline)
                    .foregroundStyle(theme.solidForeground)
                    .padding(.horizontal, DS.Spacing.md)
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                    .background(theme.solidFill, in: Capsule())
                    .contentShape(Rectangle())
            }
            .accessibilityHint("写个新问题…")
            .accessibilityIdentifier("inbox.newQuestion")
            .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, DS.Spacing.xs)
        .background(DS.Surface.card, in: Capsule())
        .overlay { Capsule().strokeBorder(DS.Surface.strongBorder).allowsHitTesting(false) }
        .padding(.horizontal, horizontalPadding)
        .padding(.top, DS.Spacing.xs)
        .padding(.bottom, DS.Spacing.xxs)
    }
}
