import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import FuguePersistence

struct PhoneLibraryView: View {
    let books: [BookVolume]
    let onOpenBookshelf: () -> Void
    let onOpenConversation: (Conversation) -> Void
    let onOpenSavedMessage: (ConversationMessageRoute) -> Void
    let onOpenBookmarks: () -> Void
    let prepareBookQuote: (BookSearchHit, ReadingCitation, Conversation?) throws -> Conversation
    let onOpenSettings: () -> Void
    let onOpenUsage: () -> Void
    var usesDedicatedPadBookshelf = false

    @Environment(WorkspaceNavigation.self) private var navigation: WorkspaceNavigation?
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @State private var overview = LibraryOverview()
    @State private var version = 0
    @State private var overviewFailed = false

    private struct OverviewKey: Equatable {
        let version: Int
        let preview: Bool
    }

    @State private var shelf = BookshelfPresentation()
    @State private var preferences = AppPreferences.shared
    @State private var ocrQueue = BackgroundPDFOCRQueue.shared
    @State private var librarySheet: LibrarySheet?
    @ScaledMetric(relativeTo: .body) private var minimumColumnWidth: CGFloat = 380
    @State private var wide = false
    @State private var selectedHighlight: ReadingAnnotation.Snapshot?

    private enum LibrarySheet: String, Identifiable {
        case search, saved, drafts, references
        var id: Self { self }
    }
    @State private var showsProjects = false
    @State private var showsLearning = false
    @State private var savedDestination: SavedDestination?
    private enum SavedDestination {
        case message(ConversationMessageRoute)
        case conversation(Conversation)
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var shelfActions: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xs))
            : AnyLayout(HStackLayout(spacing: DS.Spacing.lg))
        return layout {
            if !usesDedicatedPadBookshelf {
                Button(action: onOpenBookshelf) {
                    HStack(spacing: DS.Spacing.xs) {
                        Label("书架", systemImage: "books.vertical")
                        Text("\(books.count) 本")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(DS.Surface.inkSecondary)
                    }
                    .frame(minHeight: DS.TouchTarget.minimum)
                }
                .accessibilityIdentifier("workspace.workshop.books")
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            }
            NavigationLink {
                SemanticShelfView()
            } label: {
                Label("书架语义检索", systemImage: "sparkle.magnifyingglass")
                    .frame(minHeight: DS.TouchTarget.minimum)
            }
            .accessibilityIdentifier("library.tile.semantic")
        }
        .foregroundStyle(theme.readableText)
        .font(.subheadline.weight(.semibold))
    }

    private var rowLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xs))
            : AnyLayout(HStackLayout(spacing: DS.Spacing.md))
    }

    private var recentActivity: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Text("最近使用").font(.headline).accessibilityAddTraits(.isHeader)
            if !usesDedicatedPadBookshelf {
                LibraryResumeReading(books: books, theme: theme) { book in
                    shelf.start(book, newDiscussion: false, providers: providers, in: modelContext, navigation: navigation)
                }
            }
            rowLayout {
                if let recent = overview.recent {
                    Button {
                        let id = recent.id
                        let query = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == id })
                        if let chat = try? modelContext.fetch(query).first, !chat.isDeleted {
                            onOpenConversation(chat)
                        } else { version &+= 1 }
                    } label: {
                        Label { Text(verbatim: recent.title).lineLimit(1) } icon: { Image(systemName: "bubble.left") }
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    }
                    .accessibilityHint("打开最近对话")
                    .accessibilityIdentifier("library.recent")
                }
                Button { librarySheet = .drafts } label: {
                    Label("剪藏与草稿", systemImage: "tray")
                        .frame(minHeight: DS.TouchTarget.minimum)
                }
                .accessibilityIdentifier("library.drafts")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(theme.readableText)
        }
    }

    private var workAndStudy: some View {
        VStack(spacing: DS.Spacing.xs) {
            rowLayout {
                Button { showsProjects = true } label: {
                    Label("我的项目", systemImage: "folder")
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                }
                .accessibilityIdentifier("library.projects")
                NavigationLink { WorkDocumentShelf() } label: {
                    Label("成果文档", systemImage: "doc.text").frame(minHeight: DS.TouchTarget.minimum)
                }
                .accessibilityIdentifier("library.documents")
            }
            Divider()
            rowLayout {
                Button { showsLearning = true } label: {
                    Label("继续学习", systemImage: "graduationcap")
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                }
                .accessibilityIdentifier("library.learning")
                Button { librarySheet = .references } label: {
                    Label("引用关系", systemImage: "point.3.connected.trianglepath.dotted")
                        .frame(minHeight: DS.TouchTarget.minimum)
                }
                .accessibilityIdentifier("library.references")
            }
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.plain)
        .dsCard(fill: DS.Surface.card, padding: DS.Spacing.md)
    }

    private var directory: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            PhoneLibrarySearchButton { librarySheet = .search }
            recentActivity
            Divider()
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text("我的资料").font(.headline).accessibilityAddTraits(.isHeader)
                shelfActions
            }
            BookshelfOCRJobsSection(queue: ocrQueue, theme: theme)
            PhoneLibrarySavedSection(
                readingAnnotationsCount: overview.noteCount,
                bookmarksCount: overview.bookmarkCount,
                theme: theme,
                onOpenSaved: { librarySheet = .saved },
                onOpenNotes: { shelf.showingReadingNotes = true },
                onOpenBookmarks: onOpenBookmarks
            )

            if overviewFailed {
                Button("资料加载失败，点击重试") { version &+= 1 }
            }
            workAndStudy
            if let highlight = overview.daily {
                PhoneLibraryDailyHighlightCard(highlight: highlight, theme: theme) {
                    selectedHighlight = highlight
                }
            }

            NavigationLink { PersonalMemoryView() } label: {
                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    Label("个人记忆", systemImage: "brain.head.profile").font(.subheadline.weight(.semibold))
                    Text("记忆独立管理，不会混入资料搜索或引用。")
                        .font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                }
                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                .dsCard(fill: DS.Surface.card)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("library.tile.memory")
        }
    }

    var body: some View {
        // With a separate iPad shelf the directory has one fewer action across.
        // Fit two readable columns in the detail pane, including its gutter and insets.
        let columnWidth = max(usesDedicatedPadBookshelf ? 360 : 420, minimumColumnWidth)
        let previewWidth = 2 * columnWidth + DS.Spacing.xxl + 2 * DS.Spacing.lg
        let key = OverviewKey(version: version, preview: wide && !dynamicTypeSize.isAccessibilitySize)
        let recent = key.preview ? overview.preview : nil
        ScrollView {
            HStack(alignment: .top, spacing: DS.Spacing.xxl) {
                directory.frame(maxWidth: .infinity, alignment: .leading)
                if let recent {
                    SavedLibraryContents(
                        snapshot: recent, bookIDs: Set(books.map(\.id)),
                        onOpenMessage: onOpenSavedMessage,
                        onQuote: { items in
                            onOpenConversation(try SavedLibraryDraft.create(for: items, in: modelContext))
                        },
                        isPreview: true
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: recent == nil ? 720 : 1160, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, DS.Spacing.lg)
            .padding(.top, DS.Spacing.xs)
            .padding(.bottom, DS.Spacing.xxl)
        }
        .background(DS.Surface.canvas.ignoresSafeArea())
        .onGeometryChange(for: Bool.self) { $0.size.width >= previewWidth } action: { wide = $0 }
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave).receive(on: RunLoop.main)) { event in
            if event.affectsModels(["Conversation", "ChatMessage", "ReadingAnnotation"], in: modelContext.container) {
                version &+= 1
            }
        }
        .onReceive(NotificationCenter.default.workspaceDateChanges) { _ in version &+= 1 }
        .task(id: key) {
            do {
                let next = try await LibraryOverview.load(container: modelContext.container, includePreview: key.preview)
                try Task.checkCancellation()
                overview = next
                overviewFailed = false
            } catch where !Task.isCancelled {
                overview = LibraryOverview()
                overviewFailed = true
            } catch {}
        }
        .navigationTitle("资料库")
        .toolbar {
            if preferences.showsUsageTab && !usesDedicatedPadBookshelf {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onOpenUsage) {
                        Label("用量", systemImage: "chart.bar.xaxis")
                    }
                    .accessibilityIdentifier("workspace.usage")
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    if !usesDedicatedPadBookshelf {
                        Button {
                            shelf.pickingBookFile = true
                        } label: {
                            Label("从文件导入书籍", systemImage: "book.badge.plus")
                        }
                        .disabled(shelf.importingBook)
                    }

                    if !books.isEmpty {
                        Button {
                            shelf.startingLibraryDiscussion = true
                        } label: {
                            Label("用一组资料新建对话", systemImage: "books.vertical")
                        }
                    }

                    Button {
                        shelf.showingReadingNotes = true
                    } label: {
                        Label("阅读笔记", systemImage: "book.pages")
                    }
                } label: {
                    if shelf.importingBook {
                        ProgressView().controlSize(.small)
                    } else {
                        if usesDedicatedPadBookshelf {
                            Label("更多操作", systemImage: "ellipsis.circle")
                        } else {
                            Label("新建与导入", systemImage: "plus")
                        }
                    }
                }
                .accessibilityIdentifier("library.addMenu")

                Button(action: onOpenSettings) {
                    Label("设置", systemImage: "gearshape")
                }
                .accessibilityIdentifier("workspace.settings")
            }
        }
        .sheet(item: $selectedHighlight) { note in
            NavigationStack {
                SourceReader(source: note.citation)
                    .toolbar { Button("完成") { selectedHighlight = nil } }
            }
        }
        .sheet(isPresented: $showsLearning, onDismiss: { shelf.finish(onOpenConversation) }) {
            ContinueLearningHub(onClose: { showsLearning = false }, onOpenConversation: { chat in
                shelf.createdChat = chat
                showsLearning = false
            })
            .presentationSizing(.page)
        }
        .sheet(isPresented: $showsProjects, onDismiss: { shelf.finish(onOpenConversation); openSavedDestination() }) {
            ProjectWorkspace(openMessage: { route in
                savedDestination = .message(route)
                showsProjects = false
            }) { chat in
                shelf.createdChat = chat
                showsProjects = false
            }
        }
        .sheet(item: $librarySheet, onDismiss: openSavedDestination) { destination in
            libraryDestination(destination)
                .presentationSizing(.page)
        }
        .modifier(BookshelfSharedModalsModifier(shelf: shelf, providers: providers, open: onOpenConversation))
    }

    @ViewBuilder
    private func libraryDestination(_ destination: LibrarySheet) -> some View {
        let open: (Conversation) -> Void = { chat in
            savedDestination = .conversation(chat)
            librarySheet = nil
        }
        switch destination {
        case .drafts, .references:
            NavigationStack {
                Group {
                    if destination == .drafts { DraftCollection(open: open) }
                    else {
                        SourceRelationships(onMessage: { route in
                            savedDestination = .message(route)
                            librarySheet = nil
                        }, open: open)
                    }
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { librarySheet = nil } } }
            }
        case .search, .saved:
            SavedLibraryView(onOpenMessage: { route in
                savedDestination = .message(route)
                librarySheet = nil
            }, onQuote: { items in
                savedDestination = .conversation(try SavedLibraryDraft.create(for: items, in: modelContext))
                librarySheet = nil
            }, search: destination == .search ? LibrarySearchActions(
                prepareBookQuote: prepareBookQuote, openConversation: open
            ) : nil)
        }
    }

    private func openSavedDestination() {
        let destination = savedDestination
        savedDestination = nil
        switch destination {
        case .message(let route): onOpenSavedMessage(route)
        case .conversation(let chat): onOpenConversation(chat)
        case nil: break
        }
    }
}
