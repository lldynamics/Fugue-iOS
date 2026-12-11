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

    var body: some View {
        let chapters = BookshelfReadingMetrics.savedChapterMap(from: readingStates)
        let dates = BookshelfReadingMetrics.lastReadDateMap(readingStates: readingStates, conversations: conversations)
        return PadBookshelfContent(
            books: books,
            conversations: conversations,
            chapterMap: chapters,
            readDates: dates,
            recentSession: BookshelfReadingMetrics.activeReadingSession(
                books: books,
                conversations: conversations,
                chapterMap: chapters,
                readDates: dates
            )
        )
    }
}

private struct PadBookshelfContent: View {
    let books: [BookVolume]
    let conversations: [Conversation]
    let chapterMap: [UUID: Int]
    let readDates: [UUID: Date]
    let recentSession: BookshelfReadingSession?

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openWindow) private var openWindow
    @Environment(WorkspaceNavigation.self) private var workspaceNavigation: WorkspaceNavigation?
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @AppStorage("iosbox.pad.bookshelfSort") private var sortRaw: String = PadBookshelfSortOption.recentRead.rawValue
    @AppStorage("iosbox.pad.bookshelfListStyle") private var useListLayout = false
    @State private var bookshelfWidth: CGFloat = 0
    @State private var filterOption: PadBookshelfFilterOption = .all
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

    private func bookshelfToolbarLabel(_ title: LocalizedStringKey, symbol: String) -> some View {
        Group {
            if bookshelfWidth >= 930 && !dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: 4) {
                    Image(systemName: symbol).accessibilityHidden(true)
                    Text(title).font(.caption)
                }
                .accessibilityElement(children: .combine)
            } else {
                Label(title, systemImage: symbol)
                    .labelStyle(.iconOnly)
                    .accessibilityLabel(Text(title))
            }
        }
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }
    private var sortOption: PadBookshelfSortOption {
        PadBookshelfSortOption(rawValue: sortRaw) ?? .recentRead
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

    private var cardCallbacks: PadBookCardCallbacks {
        PadBookCardCallbacks(
            onStartReading: { startKnowledgeChat(with: $0) },
            onOpenDetachedReader: { book, chapter in openDetachedReaderWindow(for: book, savedChapter: chapter) },
            onNewDiscussion: { startKnowledgeChat(with: $0, newDiscussion: true) },
            onCreateBookFriend: { book in
                preselectedBookID = book.id
                showBookFriends = true
            },
            onRemoveBook: { bookToRemove = $0 }
        )
    }

    var body: some View {
        let filtered = filteredBooks
        let callbacks = cardCallbacks
        return ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let session = recentSession {
                    PadContinueReadingBanner(session: session, theme: theme) { id, openOriginal in
                        openConversationInCurrentWindow(id, openOriginal: openOriginal)
                    }
                }

                BookshelfOCRJobsSection(queue: ocrQueue, theme: theme)

                if books.isEmpty {
                    PadBookshelfEmptyState { pickingBookFile = true }
                } else {
                    VStack(alignment: .leading, spacing: DS.Spacing.md) {
                        PadBookshelfControlBar(
                            count: filtered.count,
                            sortRaw: $sortRaw,
                            useListLayout: $useListLayout,
                            filterOption: $filterOption,
                            theme: theme
                        )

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
                                    PadBookListRow(book: book, savedChapter: chapterMap[book.id], callbacks: callbacks)
                                }
                            }
                        } else {
                            let columns = [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 280 : 228, maximum: 320), spacing: DS.Spacing.lg, alignment: .top)]
                            LazyVGrid(columns: columns, spacing: DS.Spacing.lg) {
                                ForEach(filtered) { book in
                                    PadBookGridCard(book: book, savedChapter: chapterMap[book.id], theme: theme, callbacks: callbacks)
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
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { bookshelfWidth = $0 }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !books.isEmpty {
                    NavigationLink {
                        SemanticShelfView()
                    } label: {
                        bookshelfToolbarLabel("书架语义检索", symbol: "sparkle.magnifyingglass")
                    }
                    .accessibilityIdentifier("bookshelf.semanticSearch")

                    Button {
                        startingLibraryDiscussion = true
                    } label: {
                        bookshelfToolbarLabel("用一组资料新建对话", symbol: "books.vertical")
                    }
                }

                Button {
                    showingReadingNotes = true
                } label: {
                    bookshelfToolbarLabel("阅读笔记", symbol: "book.pages")
                }

                Button {
                    pickingBookFile = true
                } label: {
                    if importingBook {
                        ProgressView().controlSize(.small)
                    } else {
                        bookshelfToolbarLabel("从文件导入书籍", symbol: "plus")
                    }
                }
                .disabled(importingBook)
            }
        }
        .bookshelfSharedModals(
            showingReadingNotes: $showingReadingNotes,
            startingLibraryDiscussion: $startingLibraryDiscussion,
            pickingBookFile: $pickingBookFile,
            bookToRemove: $bookToRemove,
            bookError: $bookError,
            providers: providers,
            preferences: preferences,
            modelContext: modelContext,
            onCreatedChat: { createdLibraryChatID = $0.id },
            onDismissCreatedChat: routeCreatedLibraryChatIfNeeded,
            onImportBookURL: importBookToShelf
        )
        .sheet(isPresented: $showBookFriends, onDismiss: routeCreatedLibraryChatIfNeeded) {
            BookFriendSetupSheet(initialBookID: preselectedBookID) { chat in
                createdLibraryChatID = chat.id
                showBookFriends = false
            }
        }
    }

    private func openConversationInCurrentWindow(_ id: UUID, openOriginal: Bool = false) {
        BookshelfReadingMetrics.openConversationInCurrentWindow(id, openOriginal: openOriginal, navigation: workspaceNavigation)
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
            let chat = try BookshelfReadingMetrics.startKnowledgeChat(
                with: book,
                newDiscussion: newDiscussion,
                providers: providers,
                preferences: preferences,
                in: modelContext
            )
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
