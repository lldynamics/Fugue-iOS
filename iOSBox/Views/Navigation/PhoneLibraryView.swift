import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct PhoneLibraryView: View {
    let books: [BookVolume]
    let onOpenSection: (AssistantListView.WorkshopSection) -> Void
    let onResumeReading: (Conversation) -> Void
    let onOpenConversation: (Conversation) -> Void
    let onOpenBookmarks: () -> Void
    let onOpenSearch: () -> Void
    let onOpenSettings: () -> Void
    let onOpenUsage: () -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Query private var readingStates: [ShelfReadingState]
    @Query(sort: \ReadingAnnotation.updatedAt, order: .reverse) private var readingAnnotations: [ReadingAnnotation]
    @Query(sort: \PersonalMemory.createdAt) private var personalMemories: [PersonalMemory]
    @Query(sort: \AssistantPreset.sortOrder) private var presets: [AssistantPreset]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query private var personaProfiles: [PersonaProfile]
    @Query(filter: #Predicate<ChatMessage> { $0.isBookmarked && !$0.isContextDivider }) private var bookmarkedMessages: [ChatMessage]
    @Query(filter: #Predicate<ChatMessage> { $0.comparisonGroupID != nil && $0.assistanceMetadataData != nil }) private var comparisonMessages: [ChatMessage]

    private enum CoachSheetRoute: Identifiable {
        case hub
        case resume(UUID)

        var id: String {
            switch self {
            case .hub: return "hub"
            case .resume(let id): return "resume-\(id.uuidString)"
            }
        }

        var initialTab: EnglishCoachHubView.CoachTab {
            if case .resume = self { return .freePractice }
            return .today
        }

        var resumeSessionID: UUID? {
            if case .resume(let id) = self { return id }
            return nil
        }
    }

    @State private var preferences = AppPreferences.shared
    @State private var coachStore = CoachRuntime.shared
    @State private var ocrQueue = BackgroundPDFOCRQueue.shared
    @State private var pickingBookFile = false
    @State private var importingBook = false
    @State private var showingReadingNotes = false
    @State private var startingLibraryDiscussion = false
    @State private var createdLibraryChat: Conversation?
    @State private var coachSheetRoute: CoachSheetRoute?
    @State private var bookError: String?

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var savedChapterMap: [UUID: Int] {
        BookshelfReadingMetrics.savedChapterMap(from: readingStates)
    }

    private var readingSession: (book: BookVolume, chat: Conversation, chapterTitle: String?, chapterIndex: Int)? {
        let chapters = savedChapterMap
        let dates = BookshelfReadingMetrics.lastReadDateMap(readingStates: readingStates, conversations: conversations)
        guard let session = BookshelfReadingMetrics.activeReadingSession(
            books: books,
            conversations: conversations,
            chapterMap: chapters,
            readDates: dates
        ) else { return nil }
        return (session.book, session.chat, session.chapterTitle, session.chapterIndex ?? 0)
    }

    private var pausedPracticeSession: CoachPracticeSession? {
        coachStore.resumableFreeSession
    }

    private var metadataCounts: (bookmarks: Int, arenaDecisions: Int) {
        let bookmarks = bookmarkedMessages.reduce(into: 0) { count, msg in
            if msg.conversation != nil { count += 1 }
        }
        let arena = comparisonMessages.reduce(into: 0) { count, msg in
            if let decisions = msg.assistanceMetadata.arenaDecisions {
                count += decisions.filter { $0.isDeleted != true }.count
            }
        }
        return (bookmarks, arena)
    }

    private var enabledMemoryCount: Int {
        personalMemories.filter(\.isEnabled).count
    }

    private var roundtableCount: Int {
        preferences.customGroupTemplates.count + GroupRoomTemplate.builtInTemplates.count
    }

    private var friendCount: Int {
        personaProfiles.count + BookFriendHistory.grouped(conversations).count
    }

    private var dailyAnnotation: ReadingAnnotation? {
        guard !readingAnnotations.isEmpty else { return nil }
        let day = Calendar.current.ordinality(of: .day, in: .year, for: .now) ?? 0
        return readingAnnotations[day % readingAnnotations.count]
    }

    var body: some View {
        let counts = metadataCounts
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                searchButton

                BookshelfOCRJobsSection(queue: ocrQueue, theme: theme)

                if readingSession != nil || pausedPracticeSession != nil {
                    VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                        if let session = readingSession {
                            continueReadingCard(session)
                        }
                        if let paused = pausedPracticeSession {
                            pausedPracticeRow(paused)
                        }
                    }
                }

                bookshelfPreviewSection
                knowledgeGridSection(counts: counts)
                assistantsAndToolsSection

                if let highlight = dailyAnnotation {
                    dailyHighlightCard(highlight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DS.Spacing.lg)
            .padding(.top, DS.Spacing.xs)
            .padding(.bottom, DS.Spacing.xxl)
        }
        .background(DS.Surface.canvas.ignoresSafeArea())
        .navigationTitle("资料库")
        .toolbar {
            if preferences.showsUsageTab {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onOpenUsage) {
                        Label("用量", systemImage: "chart.bar.xaxis")
                    }
                    .accessibilityIdentifier("workspace.usage")
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button {
                        pickingBookFile = true
                    } label: {
                        Label("从文件导入书籍", systemImage: "book.badge.plus")
                    }
                    .disabled(importingBook)

                    if !books.isEmpty {
                        Button {
                            startingLibraryDiscussion = true
                        } label: {
                            Label("用一组资料新建对话", systemImage: "books.vertical")
                        }
                    }

                    Button {
                        showingReadingNotes = true
                    } label: {
                        Label("阅读笔记", systemImage: "book.and.pencil")
                    }
                } label: {
                    if importingBook {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("新建与导入", systemImage: "plus")
                    }
                }
                .accessibilityIdentifier("library.addMenu")

                Button(action: onOpenSettings) {
                    Label("设置", systemImage: "gearshape")
                }
                .accessibilityIdentifier("workspace.settings")
            }
        }
        .bookshelfSharedModals(
            showingReadingNotes: $showingReadingNotes,
            startingLibraryDiscussion: $startingLibraryDiscussion,
            pickingBookFile: $pickingBookFile,
            bookError: $bookError,
            providers: providers,
            preferences: preferences,
            modelContext: modelContext,
            onCreatedChat: { createdLibraryChat = $0 },
            onDismissCreatedChat: routeCreatedLibraryChatIfNeeded,
            onImportBookURL: importBookToShelf
        )
        .sheet(item: $coachSheetRoute, onDismiss: routeCreatedLibraryChatIfNeeded) { route in
            EnglishCoachHubView(
                onClose: { coachSheetRoute = nil },
                initialTab: route.initialTab,
                initialFreeSessionID: route.resumeSessionID,
                onOpenConversation: { createdLibraryChat = $0 }
            )
        }
        .onAppear {
            coachStore.absorbLegacyVoicePracticeIfNeeded(in: modelContext)
        }
    }

    // MARK: - Search

    private var searchButton: some View {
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

    // MARK: - Continue Activity

    private func continueReadingCard(_ session: (book: BookVolume, chat: Conversation, chapterTitle: String?, chapterIndex: Int)) -> some View {
        let total = max(session.book.chapterTitles.count, 1)
        let progress = Double(min(session.chapterIndex + 1, total)) / Double(total)
        let spineColor = BookshelfReadingMetrics.coverColor(for: session.book)
        let large = dynamicTypeSize.isAccessibilitySize

        return Button {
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

                        HStack(spacing: DS.Spacing.xs) {
                            ProgressView(value: progress)
                                .tint(spineColor)
                            Text(verbatim: "\(min(session.chapterIndex + 1, total))/\(total)")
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

    private func pausedPracticeRow(_ paused: CoachPracticeSession) -> some View {
        Button {
            coachSheetRoute = .resume(paused.id)
        } label: {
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

    // MARK: - Bookshelf Preview

    private var bookshelfPreviewSection: some View {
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
                Button {
                    onOpenSection(.books)
                } label: {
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
                        Button {
                            pickingBookFile = true
                        } label: {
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

    private func shelfPreviewCard(_ book: BookVolume) -> some View {
        let (_, _, progress) = BookshelfReadingMetrics.chapterProgress(for: book, savedChapter: savedChapterMap[book.id])
        let spineColor = BookshelfReadingMetrics.coverColor(for: book)
        let cardWidth: CGFloat = dynamicTypeSize.isAccessibilitySize ? 156 : 112

        return Button {
            startKnowledgeChat(with: book)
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

                ProgressView(value: progress)
                    .tint(spineColor)

                if progress > 0 {
                    Text(verbatim: "\(Int((progress * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(DS.Surface.inkSecondary)
                } else {
                    Text("尚未开始阅读")
                        .font(.caption2)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(1)
                }
            }
            .frame(width: cardWidth, alignment: .leading)
            .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.card, padding: DS.Spacing.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(savedChapterMap[book.id] == nil ? Text("开始阅读《\(book.title)》") : Text("继续阅读《\(book.title)》"))
    }

    // MARK: - Knowledge Assets Grid

    private func knowledgeGridSection(counts: (bookmarks: Int, arenaDecisions: Int)) -> some View {
        let columns = Array(
            repeating: GridItem(.flexible(), spacing: DS.Spacing.sm),
            count: dynamicTypeSize.isAccessibilitySize ? 1 : 2
        )

        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text("知识沉淀")
                .font(.headline)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)

            LazyVGrid(columns: columns, spacing: DS.Spacing.sm) {
                statButtonTile(title: "阅读笔记", count: readingAnnotations.count, symbol: "book.and.pencil", id: "library.tile.notes") {
                    showingReadingNotes = true
                }
                statButtonTile(title: "跨会话收藏", count: counts.bookmarks, symbol: "bookmark", id: "library.tile.bookmarks", action: onOpenBookmarks)
                statLinkTile(title: "个人记忆", count: enabledMemoryCount, symbol: "brain.head.profile", id: "library.tile.memory") {
                    PersonalMemoryView()
                }
                if preferences.showsArena {
                    statLinkTile(title: "模型对比", count: counts.arenaDecisions, symbol: "checkmark.bubble", id: "library.tile.arena") {
                        ArenaDecisionLibrary()
                    }
                } else {
                    statLinkTile(title: "语义检索", count: books.count, symbol: "sparkle.magnifyingglass", id: "library.tile.semantic") {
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

    // MARK: - Assistants & Tools

    private var assistantsAndToolsSection: some View {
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
                let showsSemanticRow = !books.isEmpty && preferences.showsArena

                if showsSemanticRow {
                    NavigationLink {
                        SemanticShelfView()
                    } label: {
                        groupedRowContent(title: String(localized: "书架语义检索"), countText: nil, symbol: "sparkle.magnifyingglass")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("library.semanticSearch")
                }

                if showsSemanticRow {
                    sectionRowDivider
                }
                shortcutRow(.presets, title: "助手预设", countText: "\(presets.count)", symbol: "sparkles")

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
                    let dueCount = coachStore.dueReviewCards(limit: 99).count
                    Button {
                        coachSheetRoute = .hub
                    } label: {
                        groupedRowContent(
                            title: String(localized: "语习私教"),
                            countText: dueCount > 0 ? "\(dueCount)" : nil,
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

    // MARK: - Daily Highlight

    private func dailyHighlightCard(_ highlight: ReadingAnnotation) -> some View {
        Button {
            showingReadingNotes = true
        } label: {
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

    // MARK: - Actions

    private func routeCreatedLibraryChatIfNeeded() {
        guard let chat = createdLibraryChat else { return }
        createdLibraryChat = nil
        onOpenConversation(chat)
    }

    private func startKnowledgeChat(with book: BookVolume) {
        do {
            let chat = try BookshelfReadingMetrics.startKnowledgeChat(
                with: book,
                providers: providers,
                preferences: preferences,
                in: modelContext
            )
            SystemEntryRouter.shared.openOriginalForChatID = chat.id
            onOpenConversation(chat)
        } catch {
            bookError = error.localizedDescription
        }
    }

    private func importBookToShelf(_ url: URL) {
        importingBook = true
        Task { @MainActor in
            defer { importingBook = false }
            do {
                try await BookImporter.importToShelf(url, in: modelContext)
            } catch {
                bookError = error.localizedDescription
            }
        }
    }
}
