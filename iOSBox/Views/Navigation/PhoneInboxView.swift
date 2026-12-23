import SwiftUI
import SwiftData

enum PhoneComposeEntry {
    case writing, attachments, files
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
    let books: [BookVolume]
    let theme: DS.AccentTheme
    let studyEntry: StudyHomeButton
    let preview: (Conversation) -> Preview
    let openConversation: (Conversation) -> Void
    let openMessage: (ConversationMessageRoute) -> Void
    let openBook: (BookVolume) -> Void
    let openBookshelf: () -> Void
    let openSettings: () -> Void
    let resumeDraft: (Conversation) -> Void
    let compose: (PhoneComposeEntry) -> Void
    let openArchive: () -> Void
    let search: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.calendar) private var calendar
    @State private var layout = PhoneInboxLayoutMetrics.resolve(containerSize: .zero)
    @Environment(\.modelContext) private var context
    @Query(filter: #Predicate<WorkspaceRecord> { $0.kind == "project" }) private var stored: [WorkspaceRecord]
    @Query(sort: \ShelfReadingState.updatedTimestamp, order: .reverse) private var reading: [ShelfReadingState]
    @State private var projectLocation: ProjectLocation?
    @State private var pendingChat: Conversation?
    @State private var pendingMessage: ConversationMessageRoute?
    @State private var recentProject: (project: ChatProject, date: Date)?
    @State private var projectRevision = UUID()
    @State private var recentDocument: RecentDocument?
    @State private var editing: DocumentEditingSession?
    @State private var error: String?
    @State private var readingMode = false
    @AppStorage("home.focus") private var focus = HomeFocus.conversations
    @AppStorage("home.showShortcuts") private var shortcuts = true
    @AppStorage("home.hideLearning") private var hideLearning = false
    @State private var homeOptions = false
    @State private var showsDrafts = false
    @State private var selectedDraftID: UUID?
    private let drafts = ChatDraftStore.shared

    var body: some View {
        inbox
            .onReceive(NotificationCenter.default.modelSaves(in: context.container)) { change in
                if change.affectsModels(["Conversation", "WorkspaceRecord"]) { projectRevision = UUID() }
            }
            .onChange(of: drafts.draftDates) { projectRevision = UUID() }
            .onChange(of: conversations.count) { projectRevision = UUID() }
            .onChange(of: stored.count) { projectRevision = UUID() }
            .task(id: projectRevision) {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                refreshRecentProject()
            }
    }

    private var inbox: some View {
        let studyID = studyEntry.conversation?.id
        let resume = ConversationHomeResume.resolve(
            from: conversations, excluding: studyID, draftDates: drafts.draftDates
        )
        let feature = featured(resume)
        let featuredIDs = resume.featuredIDs
        let otherChats = conversations.lazy.filter { !featuredIDs.contains($0.id) && $0.modeRaw != "study" && !$0.isDeleted }
        // Fill the space above the compose bar instead of stopping at three rows.
        let recentLimit = layout.isCompactHeight ? 3 : (layout.usesTwoColumns ? 8 : 5)
        let activeRecent = Array(otherChats.filter { $0.messageCount > 0 }.prefix(recentLimit))
        let recent = activeRecent.isEmpty ? Array(otherChats.prefix(recentLimit)) : activeRecent
        let sectionSpacing = layout.isCompactHeight ? DS.Spacing.sm : DS.Spacing.md
        let rowPadding = layout.isCompactHeight ? DS.Spacing.sm : DS.Spacing.md

        return VStack(spacing: 0) {
            if layout.usesTwoColumns,
                      let leadingWidth = layout.leadingColumnWidth,
                      let trailingWidth = layout.trailingColumnWidth {
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: sectionSpacing) {
                                searchButton
                                entryCards(resume, feature: feature)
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
                        recentSection(resume, feature: feature, recent: recent, rowPadding: rowPadding)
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
                        entryCards(resume, feature: feature)
                        recentSection(resume, feature: feature, recent: recent, rowPadding: rowPadding)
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
            ToolbarItem(placement: .topBarLeading) {
                Button(action: openSettings) { Label("设置", systemImage: "gearshape") }
                    .accessibilityIdentifier("inbox.settings")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { homeOptions = true } label: { Label("自定义首页", systemImage: "slider.horizontal.3") }
                    .accessibilityIdentifier("inbox.options")
            }
            if resume.needsDraftPicker || (resume.draftCount > 0 && !feature.showsDraft) {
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
        .recentDocument(result: $recentDocument)
        .onChange(of: focus, initial: true) { _, mode in readingMode = mode == .reading }
        .sheet(item: $editing) { session in WorkDocumentEditor(session: session) }
        .alert("无法打开资料", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") { error = nil }
        } message: { Text(verbatim: error ?? "") }
        .sheet(item: $projectLocation, onDismiss: {
            if let pendingMessage { openMessage(pendingMessage) }
            else if let pendingChat { openConversation(pendingChat) }
            pendingChat = nil
            pendingMessage = nil
        }) { location in
            ProjectWorkspace(initialLocation: location, openMessage: { route in
                pendingMessage = route
                projectLocation = nil
            }) { chat in
                pendingChat = chat
                projectLocation = nil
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

    @ViewBuilder private func recentSection(_ resume: ConversationHomeResume, feature: Feature, recent: [Conversation], rowPadding: CGFloat) -> some View {
        if conversations.isEmpty && books.isEmpty {
            emptyState
        } else {
            VStack(alignment: .leading, spacing: 0) {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xs))
                    : AnyLayout(HStackLayout(spacing: DS.Spacing.md))
                layout {
                    if !books.isEmpty && typeSize.isAccessibilitySize {
                        Menu {
                            Picker("最近使用", selection: $readingMode) {
                                Text("最近对话").tag(false)
                                Text("最近阅读").tag(true)
                            }
                        } label: {
                            Label(readingMode ? "最近阅读" : "最近对话", systemImage: "chevron.up.chevron.down")
                                .font(.headline).frame(minHeight: DS.TouchTarget.minimum)
                        }.accessibilityIdentifier("inbox.recents")
                    } else if books.isEmpty {
                        Text("最近对话").font(.headline).accessibilityAddTraits(.isHeader)
                        Spacer()
                    } else {
                        Picker("最近使用", selection: $readingMode) {
                            Text("最近对话").tag(false)
                            Text("最近阅读").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("inbox.recents")
                    }
                    let showBooks = readingMode && !books.isEmpty
                    Button(action: showBooks ? openBookshelf : openArchive) {
                        HStack(spacing: DS.Spacing.xxs) {
                            if showBooks { Text("书架") } else { Text("全部对话") }
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).accessibilityHidden(true)
                        }
                        .font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                        .frame(minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier(showBooks ? "inbox.bookshelf" : "inbox.archive")
                }
                if readingMode && !books.isEmpty {
                    HomeReadingRows(books: books.filter { $0.id != feature.bookID }, history: reading, open: openBook)
                } else if conversations.isEmpty {
                    emptyState
                } else {
                    if let draft = resume.latestDraft, !feature.showsDraft {
                        recentRow(draft, verticalPadding: rowPadding) { resumeDraft(draft) }
                            .accessibilityIdentifier("inbox.resume")
                        Divider().accessibilityHidden(true)
                    }
                    if let chat = resume.standaloneRecent, !feature.showsChat {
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

    /// Uses the same source picker and selection rules as the library.
    private var searchButton: some View {
        Button(action: search) {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    Text("搜索书架、收藏、对话和文档").fixedSize()
                    Text("跨资料搜索").lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .font(.body)
            .foregroundStyle(DS.Surface.inkSecondary)
            .padding(.horizontal, DS.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .background(DS.Surface.neutralChipFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .contentShape(Rectangle())
        }
        .accessibilityLabel("搜索书架、收藏、对话和文档")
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

    private enum Feature {
        case draft(Conversation), chat(Conversation), reading(BookVolume, ShelfReadingState?)
        case work(ChatProject), document(RecentDocument), none
        var bookID: UUID? { if case .reading(let book, _) = self { book.id } else { nil } }
        var showsDraft: Bool { if case .draft = self { true } else { false } }
        var showsChat: Bool { if case .chat = self { true } else { false } }
    }

    private func refreshRecentProject() {
        let projects = ChatProject.groups(in: conversations, stored: stored)
        var mostRecent: (project: ChatProject, date: Date)?
        for group in projects where group.project.allowsNewChat {
            var date = Date(timeIntervalSince1970: group.project.modifiedAt)
            for chat in group.members { date = max(date, chat.updatedAt, drafts.draftDates[chat.id] ?? .distantPast) }
            if date > (mostRecent?.date ?? .distantPast) { mostRecent = (group.project, date) }
        }
        recentProject = mostRecent
    }

    private func featured(_ resume: ConversationHomeResume) -> Feature {
        if focus == .conversations {
            if let draft = resume.latestDraft { return .draft(draft) }
            if let chat = resume.recentConversation { return .chat(chat) }
        }
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let lastRead = reading.first { $0.updatedTimestamp != nil && byID[$0.bookID] != nil }
        if focus == .reading {
            if let lastRead, let book = byID[lastRead.bookID] { return .reading(book, lastRead) }
            if let imported = books.max(by: { $0.importedAt < $1.importedAt }) { return .reading(imported, nil) }
        }
        let mostRecent = recentProject
        let latest = mostRecent?.date ?? .distantPast
        let workDate = max(latest, recentDocument?.updated ?? .distantPast)
        let readDate = lastRead?.updatedTimestamp.map(Date.init(timeIntervalSince1970:)) ?? .distantPast
        let chatDate = resume.recentConversation?.updatedAt ?? .distantPast
        if focus == .work || workDate > max(readDate, chatDate) {
            if let recentDocument, recentDocument.updated >= latest { return .document(recentDocument) }
            if let mostRecent { return .work(mostRecent.project) }
        }
        if let draft = resume.latestDraft { return .draft(draft) }
        if let lastRead, let book = byID[lastRead.bookID], readDate > chatDate { return .reading(book, lastRead) }
        if let chat = resume.recentConversation { return .chat(chat) }
        if let mostRecent { return .work(mostRecent.project) }
        return .none
    }

    private func entryCards(_ resume: ConversationHomeResume, feature: Feature) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            switch feature {
            case .draft(let draft):
                ConversationHomeResumeButton(
                    conversation: draft, kind: .draft, summary: drafts.previews[draft.id]?.summary, theme: theme
                ) { resumeDraft(draft) }
                .accessibilityIdentifier("inbox.resume")
            case .chat(let chat):
                ConversationHomeResumeButton(conversation: chat, kind: .recent(hasDraft: resume.recentHasDraft),
                                             summary: nil, theme: theme) { openConversation(chat) }
                    .accessibilityIdentifier("inbox.resumeRecent")
            case .reading(let book, let state):
                HomeReadingRow(book: book, state: state, featured: true) { openBook(book) }
                    .homeEntryCard()
                    .accessibilityIdentifier("inbox.resumeReading")
            case .work(let project):
                homeWorkButton(title: project.name, label: "继续项目", icon: "folder") {
                    projectLocation = ProjectLocation(projectID: project.id)
                }.accessibilityIdentifier("inbox.resumeProject")
            case .document(let doc):
                homeWorkButton(title: doc.title, label: doc.isDraft ? "继续编辑草稿" : "继续编辑文档", icon: "doc.text") {
                    do { editing = try doc.open(in: context) }
                    catch { self.error = error.localizedDescription }
                }.accessibilityIdentifier("inbox.resumeDocument")
            case .none:
                EmptyView()
            }
            if shortcuts { HomeShortcutRow(compose: compose) }
            // Keep this mounted during goal transitions; it owns the learning sheet.
            if !hideLearning { studyEntry.homeEntryCard(emphasized: false) }
        }
    }

    private func homeWorkButton(title: String, label: LocalizedStringKey, icon: String,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: DS.Spacing.md) {
                Image(systemName: icon).foregroundStyle(theme.readableText)
                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    Text(label).font(.caption.weight(.semibold)).foregroundStyle(theme.readableText)
                    Text(verbatim: title).font(.headline).lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
            }
            .frame(minHeight: DS.TouchTarget.minimum).contentShape(Rectangle())
        }.homeEntryCard()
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
                        Text("继续最近对话")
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
