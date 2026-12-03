import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Full-stage iPad Bookshelf space with hero continue-reading banner, multi-column book cover grid or list,
/// sort/filter controls, drag-and-drop import & multi-window drag out, background OCR progress,
/// semantic search, and reading notes.
struct PadBookshelfView: View {
    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Query private var readingStates: [ShelfReadingState]

    fileprivate typealias ReadingSession = (book: BookVolume, chat: Conversation, chapterTitle: String?, chapterIndex: Int?)

    var body: some View {
        let chapters = savedChapterMap
        let dates = lastReadDateMap
        return PadBookshelfContent(books: books, conversations: conversations, chapterMap: chapters,
                                   readDates: dates, recentSession: activeReadingSession(chapterMap: chapters, readDates: dates))
    }

    private var savedChapterMap: [UUID: Int] {
        Dictionary(readingStates.map { ($0.bookID, $0.chapter) }, uniquingKeysWith: { first, _ in first })
    }

    private var lastReadDateMap: [UUID: Date] {
        var map: [UUID: Date] = [:]
        for state in readingStates {
            if let ts = state.updatedTimestamp, ts > 0 {
                map[state.bookID] = Date(timeIntervalSince1970: ts)
            }
        }
        for chat in conversations {
            guard let id = chat.readingVolumeID else { continue }
            if let existing = map[id] {
                if chat.updatedAt > existing { map[id] = chat.updatedAt }
            } else {
                map[id] = chat.updatedAt
            }
        }
        return map
    }

    private func activeReadingSession(chapterMap: [UUID: Int], readDates: [UUID: Date]) -> ReadingSession? {
        guard !books.isEmpty else { return nil }
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let candidates = conversations.lazy.compactMap { chat -> (BookVolume, Conversation, Date)? in
            guard let id = chat.readingVolumeID,
                  let book = byID[id],
                  chat.isCompanion(for: id) else { return nil }
            let stamp = max(chat.updatedAt, readDates[id] ?? .distantPast)
            return (book, chat, stamp)
        }
        guard let best = candidates.max(by: { $0.2 < $1.2 }) else { return nil }
        let (book, chat, _) = best
        let index = chapterMap[book.id].map { min(max(0, $0), max(0, book.chapterTitles.count - 1)) }
        let chapter = index.flatMap { book.chapterTitles.indices.contains($0) ? book.chapterTitles[$0] : nil }
        return (book, chat, chapter, index)
    }
}

private struct PadBookshelfContent: View {
    let books: [BookVolume]
    let conversations: [Conversation]
    let chapterMap: [UUID: Int]
    let readDates: [UUID: Date]
    let recentSession: PadBookshelfView.ReadingSession?

    private enum SortOption: String, CaseIterable, Identifiable {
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

    private enum FilterOption: String, CaseIterable, Identifiable {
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

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openWindow) private var openWindow
    @Environment(WorkspaceNavigation.self) private var workspaceNavigation: WorkspaceNavigation?
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @AppStorage("iosbox.pad.bookshelfSort") private var sortRaw: String = SortOption.recentRead.rawValue
    @AppStorage("iosbox.pad.bookshelfListStyle") private var useListLayout = false
    @State private var filterOption: FilterOption = .all
    @State private var searchText = ""
    @State private var pickingBookFile = false
    @State private var importingBook = false
    @State private var isDropTargeted = false
    @State private var startingLibraryDiscussion = false
    @State private var showingReadingNotes = false
    @State private var showBookFriends = false
    @State private var preselectedBookID: UUID?
    @State private var bookToRemove: BookVolume?
    @State private var bookError: String?
    @State private var createdLibraryChatID: UUID?
    @State private var preferences = AppPreferences.shared
    @State private var ocrQueue = BackgroundPDFOCRQueue.shared

    private var theme: DS.AccentTheme { preferences.accentTheme }
    private var sortOption: SortOption {
        get { SortOption(rawValue: sortRaw) ?? .recentRead }
        nonmutating set { sortRaw = newValue.rawValue }
    }

    private var filteredBooks: [BookVolume] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = books.filter { book in
            switch filterOption {
            case .all:
                break
            case .inProgress:
                guard chapterMap[book.id] != nil else { return false }
            case .unread:
                guard chapterMap[book.id] == nil else { return false }
            }
            guard !query.isEmpty else { return true }
            return book.title.localizedStandardContains(query)
                || book.chapterTitles.contains(where: { $0.localizedStandardContains(query) })
        }

        switch sortOption {
        case .recentRead:
            return matched.sorted { lhs, rhs in
                let ld = readDates[lhs.id] ?? lhs.importedAt
                let rd = readDates[rhs.id] ?? rhs.importedAt
                return ld > rd
            }
        case .recentImported:
            return matched.sorted { $0.importedAt > $1.importedAt }
        case .title:
            return matched.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }

    private static let coverAccents: [DS.AccentTheme] = [.vermilion, .teal, .cobalt, .amber, .indigo, .graphite]

    private func coverColor(for book: BookVolume) -> Color {
        let hash = book.id.uuidString.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return Self.coverAccents[abs(hash) % Self.coverAccents.count].solidFill
    }

    var body: some View {
        let filtered = filteredBooks
        return ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let session = recentSession {
                    continueReadingBanner(session)
                }

                if !ocrQueue.orderedJobs.isEmpty {
                    ocrJobsSection
                }

                if books.isEmpty {
                    emptyShelfState
                } else {
                    VStack(alignment: .leading, spacing: DS.Spacing.md) {
                        shelfControlBar(count: filtered.count)

                        if filtered.isEmpty {
                            ContentUnavailableView {
                                Label(
                                    searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        ? String(localized: "当前筛选下暂无书籍")
                                        : String(localized: "未找到匹配的书籍"),
                                    systemImage: "books.vertical"
                                )
                            } actions: {
                                if filterOption != .all || !searchText.isEmpty {
                                    Button("显示全部") {
                                        filterOption = .all
                                        searchText = ""
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                        } else if useListLayout {
                            LazyVStack(spacing: DS.Spacing.sm) {
                                ForEach(filtered) { book in
                                    bookListRow(book, savedChapter: chapterMap[book.id])
                                }
                            }
                        } else {
                            let columns = [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 280 : 228, maximum: 320), spacing: DS.Spacing.lg, alignment: .top)]
                            LazyVGrid(columns: columns, spacing: DS.Spacing.lg) {
                                ForEach(filtered) { book in
                                    bookCard(book, savedChapter: chapterMap[book.id])
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, DS.Spacing.xl)
            .padding(.vertical, DS.Spacing.lg)
        }
        .background(DS.Surface.canvas.ignoresSafeArea())
        .contentShape(Rectangle())
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                    .strokeBorder(theme.tintColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                    .background(theme.softFill.opacity(0.6), in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                    .overlay {
                        Label("松开即可导入到书架", systemImage: "book.badge.plus")
                            .font(.headline)
                            .foregroundStyle(theme.readableText)
                            .padding(.horizontal, DS.Spacing.lg)
                            .padding(.vertical, DS.Spacing.md)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .padding(DS.Spacing.lg)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: BookImporter.dropContentTypes, isTargeted: $isDropTargeted, perform: importDroppedBooks)
        .navigationTitle("书架")
        .navigationBarTitleDisplayMode(.large)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !books.isEmpty {
                PadDirectorySearchBar(text: $searchText, placeholder: String(localized: "搜索书名或章节"))
                    .frame(height: DS.TouchTarget.minimum)
                    .padding(.horizontal, DS.Spacing.lg)
                    .background(DS.Surface.canvas)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !books.isEmpty {
                    NavigationLink {
                        SemanticShelfView()
                    } label: {
                        Label("书架语义检索", systemImage: "sparkle.magnifyingglass")
                    }
                    .accessibilityIdentifier("bookshelf.semanticSearch")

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

                Button {
                    pickingBookFile = true
                } label: {
                    if importingBook {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("从文件导入书籍", systemImage: "plus")
                    }
                }
                .disabled(importingBook)
            }
        }
        .sheet(isPresented: $showingReadingNotes, onDismiss: routeCreatedLibraryChatIfNeeded) {
            ShelfReadingNotesSheet { citation in
                do {
                    guard let book = try BookLibrary.find(citation.volumeID, in: modelContext) else { throw BookImportError.unavailable }
                    let target = preferences.initialTarget(from: ProviderConfig.readyTargets(in: providers))
                    let chat = try BookLibrary.companion(for: book, newDiscussion: false, target: target, in: modelContext)
                    try ChatDraftStore.shared.state(for: chat.id).addReadingCitation(citation)
                    createdLibraryChatID = chat.id
                    showingReadingNotes = false
                } catch { bookError = error.localizedDescription }
            }
        }
        .sheet(isPresented: $showBookFriends, onDismiss: routeCreatedLibraryChatIfNeeded) {
            BookFriendSetupSheet(initialBookID: preselectedBookID) { chat in
                createdLibraryChatID = chat.id
                showBookFriends = false
            }
        }
        .sheet(isPresented: $startingLibraryDiscussion, onDismiss: routeCreatedLibraryChatIfNeeded) {
            LibraryDiscussionSheet { chat in
                createdLibraryChatID = chat.id
                startingLibraryDiscussion = false
            }
        }
        .confirmationDialog(
            "从书架移除这本书？",
            isPresented: Binding(get: { bookToRemove != nil }, set: { if !$0 { bookToRemove = nil } }),
            presenting: bookToRemove
        ) { volume in
            Button("从书架移除", role: .destructive) {
                do {
                    try BookLibrary.remove(volume, in: modelContext)
                } catch {
                    bookError = error.localizedDescription
                }
                bookToRemove = nil
            }
            Button("取消", role: .cancel) { bookToRemove = nil }
        } message: { _ in
            Text("已有聊天记录和引用会保留。继续与这本书的好友聊天时，需要重新导入同一版本。")
        }
        .fileImporter(
            isPresented: $pickingBookFile,
            allowedContentTypes: BookImporter.sourceContentTypes
        ) { result in
            switch result {
            case .success(let url):
                importBookToShelf(url)
            case .failure(let failure):
                if (failure as NSError).code != NSUserCancelledError {
                    bookError = failure.localizedDescription
                }
            }
        }
        .alert("书籍提示", isPresented: Binding(get: { bookError != nil }, set: { if !$0 { bookError = nil } })) {
            Button("好", role: .cancel) { bookError = nil }
        } message: {
            Text(verbatim: bookError ?? "")
        }
    }

    private func continueReadingBanner(_ session: (book: BookVolume, chat: Conversation, chapterTitle: String?, chapterIndex: Int?)) -> some View {
        let total = max(session.book.chapterTitles.count, 1)
        let progress = session.chapterIndex.map { Double($0 + 1) / Double(total) }
        let title = progress == nil ? String(localized: "打开共读对话") : String(localized: "继续阅读")
        let spineColor = coverColor(for: session.book)

        let ctaButton = Button {
            openConversationInCurrentWindow(session.chat.id, openOriginal: progress != nil)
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
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                    .fill(spineColor)
                    .frame(width: 54, height: 74)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Color.black.opacity(0.16))
                            .frame(width: 6)
                            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                    }
                Text(verbatim: String(session.book.title.prefix(4)))
                    .font(.system(.caption2, design: .serif).weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .padding(6)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                Text(verbatim: title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.readableText)

                Text(verbatim: session.book.title)
                    .font(.system(.title3, design: .serif).weight(.bold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                if let chapterTitle = session.chapterTitle, !chapterTitle.isEmpty {
                    Text("上次读到 \(chapterTitle)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let progress {
                    ProgressView(value: progress)
                        .tint(spineColor)
                        .frame(maxWidth: 260)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        return ViewThatFits(in: .horizontal) {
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

    private func shelfControlBar(count: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DS.Spacing.md) {
                Text("我的书架（\(count)）")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize()
                shelfFilterPills
                Spacer(minLength: DS.Spacing.sm)
                shelfSortAndLayoutControls
            }
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                HStack {
                    Text("我的书架（\(count)）")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Spacer()
                    shelfSortAndLayoutControls
                }
                shelfFilterPills
            }
        }
    }

    private var shelfFilterPills: some View {
        HStack(spacing: DS.Spacing.xs) {
            ForEach(FilterOption.allCases) { option in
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
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            }
        }
    }

    private var shelfSortAndLayoutControls: some View {
        HStack(spacing: DS.Spacing.xs) {
            Menu {
                ForEach(SortOption.allCases) { option in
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
            }
            .hoverEffect(.highlight)
            .accessibilityLabel("排序方式")

            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    useListLayout.toggle()
                }
            } label: {
                Image(systemName: useListLayout ? "square.grid.2x2" : "list.bullet")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .frame(width: 34, height: 34)
                    .background(DS.Surface.subtle, in: Circle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel(useListLayout ? String(localized: "切换为网格视图") : String(localized: "切换为列表视图"))
        }
    }

    private func makeBookDragProvider(for book: BookVolume) -> NSItemProvider {
        let provider = NSItemProvider()
        if UIApplication.shared.supportsMultipleScenes {
            let activity = WorkspaceNavigation.makeSceneActivity(bookVolumeID: book.id, title: book.title)
            provider.registerObject(activity, visibility: .all)
        }
        if let url = URL(string: "iosbox://book/\(book.id.uuidString)") {
            provider.registerObject(url as NSURL, visibility: .ownProcess)
        }
        return provider
    }

    @ViewBuilder
    private func bookActionMenuItems(for book: BookVolume, savedChapter: Int?) -> some View {
        Button { startKnowledgeChat(with: book) } label: {
            Label(savedChapter == nil ? String(localized: "开始阅读") : String(localized: "继续阅读"), systemImage: "book")
        }
        if UIApplication.shared.supportsMultipleScenes {
            Button {
                openDetachedReaderWindow(for: book, savedChapter: savedChapter)
            } label: {
                Label("在新窗口中打开阅读", systemImage: "uiwindow.split.2x1")
            }
        }
        Button { startKnowledgeChat(with: book, newDiscussion: true) } label: {
            Label("新开讨论", systemImage: "square.and.pencil")
        }
        Button {
            preselectedBookID = book.id
            showBookFriends = true
        } label: {
            Label("创建角色", systemImage: "person.badge.plus")
        }
        Divider()
        Button(role: .destructive) {
            bookToRemove = book
        } label: {
            Label("从书架移除", systemImage: "trash")
        }
    }

    private func bookListRow(_ book: BookVolume, savedChapter: Int?) -> some View {
        let totalChapters = max(book.chapterTitles.count, 1)
        let currentIndex = savedChapter.map { min(max(0, $0), totalChapters - 1) }
        let progress = currentIndex.map { Double($0 + 1) / Double(totalChapters) } ?? 0
        let coverTint = coverColor(for: book)

        return HStack(spacing: DS.Spacing.md) {
            Button {
                startKnowledgeChat(with: book)
            } label: {
                HStack(spacing: DS.Spacing.md) {
                    RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
                        .fill(coverTint)
                        .frame(width: 40, height: 54)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(Color.black.opacity(0.16))
                                .frame(width: 5)
                                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous))
                        }
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: book.title)
                            .font(.system(.headline, design: .serif).weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if let index = currentIndex, !book.chapterTitles.isEmpty {
                            let title = book.chapterTitles[index]
                            Text("上次读到 \(title.isEmpty ? String(localized: "第 \(index + 1) 节") : title) · 共 \(book.chapterTitles.count) 节")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text("尚未开始阅读 · 共 \(book.chapterTitles.count) 节")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        ProgressView(value: progress)
                            .tint(coverTint)
                            .frame(maxWidth: 260)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel(savedChapter == nil ? Text("开始阅读《\(book.title)》") : Text("继续阅读《\(book.title)》"))

            Menu {
                bookActionMenuItems(for: book, savedChapter: savedChapter)
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.secondary)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                    .background(DS.Surface.subtle, in: Circle())
                    .contentShape(Circle())
            }
            .hoverEffect(.highlight)
            .accessibilityLabel(Text("《\(book.title)》的书籍操作"))
        }
        .padding(DS.Spacing.md)
        .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous).strokeBorder(DS.Surface.hairline, lineWidth: 1))
        .contextMenu {
            bookActionMenuItems(for: book, savedChapter: savedChapter)
        }
        .onDrag { makeBookDragProvider(for: book) }
    }

    private var ocrJobsSection: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            ForEach(ocrQueue.orderedJobs) { job in
                PDFOCRJobRow(job: job, queue: ocrQueue, theme: theme)
                    .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.card)
            }
        }
    }

    private var emptyShelfState: some View {
        VStack(spacing: DS.Spacing.lg) {
            ContentUnavailableView {
                Label("书架中暂无文档", systemImage: "books.vertical")
            } description: {
                Text("支持 EPUB、TXT、Markdown 和 PDF（含扫描版离线文字识别）。可直接把文件拖到这里，或先体验本地示例书摘。")
            } actions: {
                HStack(spacing: DS.Spacing.md) {
                    Button {
                        pickingBookFile = true
                    } label: {
                        Label("从文件导入书籍", systemImage: "book.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)

                    LocalReadingSampleButton()
                        .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func bookCard(_ book: BookVolume, savedChapter: Int?) -> some View {
        let totalChapters = max(book.chapterTitles.count, 1)
        let currentIndex = savedChapter.map { min(max(0, $0), totalChapters - 1) }
        let progress = currentIndex.map { Double($0 + 1) / Double(totalChapters) } ?? 0
        let coverTint = coverColor(for: book)

        return VStack(alignment: .leading, spacing: DS.Spacing.md) {
            // Literary cover header
            Button {
                startKnowledgeChat(with: book)
            } label: {
                ZStack(alignment: .bottomLeading) {
                    RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                        .fill(coverTint)
                        .frame(height: 112)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(Color.black.opacity(0.15))
                                .frame(width: 10)
                                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                        }
                        .overlay(alignment: .topTrailing) {
                            Text("共 \(book.chapterTitles.count) 节")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white.opacity(0.86))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.18), in: Capsule())
                                .padding(10)
                        }

                    Text(verbatim: book.title)
                        .font(.system(.headline, design: .serif).weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
                .contentShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            }
            .buttonStyle(.plain)
            .hoverEffect(.lift)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                if let index = currentIndex, !book.chapterTitles.isEmpty {
                    let title = book.chapterTitles[index]
                    Text("上次读到 \(title.isEmpty ? String(localized: "第 \(index + 1) 节") : title)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityIdentifier("shelf.progress")
                } else {
                    Text("尚未开始阅读")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                ProgressView(value: progress)
                    .tint(coverTint)
            }

            HStack(spacing: DS.Spacing.xs) {
                Button {
                    startKnowledgeChat(with: book)
                } label: {
                    Text(savedChapter == nil ? String(localized: "开始阅读") : String(localized: "继续阅读"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.readableText)
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                        .background(theme.softFill, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel(savedChapter == nil ? Text("开始阅读《\(book.title)》") : Text("继续阅读《\(book.title)》"))

                Menu {
                    bookActionMenuItems(for: book, savedChapter: savedChapter)
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(.secondary)
                        .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                        .background(DS.Surface.subtle, in: Circle())
                        .contentShape(Circle())
                }
                .hoverEffect(.highlight)
                .accessibilityLabel(Text("《\(book.title)》的书籍操作"))
            }
        }
        .padding(DS.Spacing.md)
        .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous).strokeBorder(DS.Surface.hairline, lineWidth: 1))
        .contextMenu {
            bookActionMenuItems(for: book, savedChapter: savedChapter)
        }
        .onDrag { makeBookDragProvider(for: book) }
    }

    private func openConversationInCurrentWindow(_ id: UUID, openOriginal: Bool = false) {
        if let workspaceNavigation {
            workspaceNavigation.openConversation(id: id, openOriginal: openOriginal)
        } else {
            if openOriginal { SystemEntryRouter.shared.openOriginalForChatID = id }
            SystemEntryRouter.shared.conversationID = id
        }
    }

    private func openDetachedReaderWindow(for book: BookVolume, savedChapter: Int?) {
        guard UIApplication.shared.supportsMultipleScenes else {
            startKnowledgeChat(with: book)
            return
        }
        if SceneWindowCoordinator.shared.activateExistingReaderWindow(forBookVolumeID: book.id) {
            return
        }
        let existingCompanion = conversations.first { $0.isCompanion(for: book.id) }
        openWindow(
            id: SceneWindowID.reader,
            value: ReaderWindowPayload(
                volumeID: book.id,
                initialChapter: savedChapter,
                sourceConversationID: existingCompanion?.id
            )
        )
    }

    private func routeCreatedLibraryChatIfNeeded() {
        guard let id = createdLibraryChatID else { return }
        createdLibraryChatID = nil
        openConversationInCurrentWindow(id)
    }

    private func startKnowledgeChat(with book: BookVolume, newDiscussion: Bool = false) {
        do {
            let target = preferences.initialTarget(from: ProviderConfig.readyTargets(in: providers))
            let chat = try BookLibrary.companion(for: book, newDiscussion: newDiscussion, target: target, in: modelContext)
            openConversationInCurrentWindow(chat.id, openOriginal: !newDiscussion)
        } catch {
            bookError = error.localizedDescription
        }
    }

    private func importBookToShelf(_ url: URL) {
        guard !importingBook else { return }
        importingBook = true
        Task { @MainActor in
            defer { importingBook = false }
            do {
                preselectedBookID = try await BookImporter.importToShelf(url, in: modelContext).id
            } catch {
                bookError = error.localizedDescription
            }
        }
    }

    private func importDroppedBooks(_ providers: [NSItemProvider]) -> Bool {
        guard !importingBook, !providers.isEmpty else { return false }
        guard providers.count <= BookImporter.maximumDroppedBooks else {
            bookError = String(localized: "请分批拖入图书，每批最多 \(BookImporter.maximumDroppedBooks) 本。")
            return true
        }
        importingBook = true
        let (files, continuation) = AsyncStream<(String?, Result<URL, any Error>)>.makeStream()
        let pending = DispatchGroup()
        let budget = BookImporter.DropBudget()
        for provider in providers {
            let name = provider.suggestedName
            pending.enter()
            BookImporter.stageDrop(provider, budget: budget) { result in
                continuation.yield((name, result))
                pending.leave()
            }
        }
        pending.notify(queue: .main) { continuation.finish() }

        Task { @MainActor in
            defer { importingBook = false }
            var failures = [String]()
            for await (name, result) in files {
                switch result {
                case .success(let url):
                    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                    do {
                        preselectedBookID = try await BookImporter.importToShelf(url, in: modelContext).id
                    } catch {
                        failures.append("\(url.lastPathComponent)\n\(error.localizedDescription)")
                    }
                case .failure(let error):
                    failures.append([name, error.localizedDescription].compactMap { $0 }.joined(separator: "\n"))
                }
            }
            if !failures.isEmpty { bookError = failures.joined(separator: "\n\n") }
        }
        return true
    }
}
