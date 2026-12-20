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
    @Query(sort: \ReadingAnnotation.updatedAt, order: .reverse) private var readingAnnotations: [ReadingAnnotation]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(filter: #Predicate<ChatMessage> { $0.isBookmarked && !$0.isContextDivider && $0.conversation != nil },
           sort: \ChatMessage.createdAt, order: .reverse) private var bookmarkedMessages: [ChatMessage]

    @State private var shelf = BookshelfPresentation()
    @State private var preferences = AppPreferences.shared
    @State private var ocrQueue = BackgroundPDFOCRQueue.shared
    @State private var librarySheet: LibrarySheet?
    @State private var wide = false
    @State private var selectedHighlight: ReadingAnnotation?

    private enum LibrarySheet: String, Identifiable {
        case search, saved
        var id: Self { self }
    }
    @State private var showsProjects = false
    @State private var finding = false
    @State private var showsLearning = false
    @State private var savedDestination: SavedDestination?
    private enum SavedDestination {
        case message(ConversationMessageRoute)
        case conversation(Conversation)
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var dailyAnnotation: ReadingAnnotation? {
        guard !readingAnnotations.isEmpty else { return nil }
        let day = Calendar.current.ordinality(of: .day, in: .year, for: .now) ?? 0
        return readingAnnotations[day % readingAnnotations.count]
    }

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

    private var directory: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                PhoneLibrarySearchButton { librarySheet = .search }
                shelfActions
            }

            if !usesDedicatedPadBookshelf {
                LibraryResumeReading(books: books, theme: theme) { book in
                    shelf.start(book, newDiscussion: false, providers: providers, in: modelContext, navigation: navigation)
                }
            }

            BookshelfOCRJobsSection(queue: ocrQueue, theme: theme)

            let shortcuts = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: DS.Spacing.xs))
                : AnyLayout(HStackLayout(spacing: DS.Spacing.sm))
            shortcuts {
                Button { showsProjects = true } label: {
                    Label("我的项目", systemImage: "folder")
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                        .dsCard(fill: DS.Surface.card)
                }
                .accessibilityIdentifier("library.projects")
                Button { showsLearning = true } label: {
                    Label {
                        Text("继续学习")
                    } icon: { Image(systemName: "graduationcap") }
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .dsCard(fill: DS.Surface.card)
                }
                .accessibilityIdentifier("library.learning")
            }
            .buttonStyle(.plain)

            HStack(spacing: DS.Spacing.lg) {
                Button { finding = true } label: {
                    Label("跨资料搜索", systemImage: "text.magnifyingglass")
                }.accessibilityIdentifier("library.find")
                NavigationLink { WorkDocumentShelf() } label: {
                    Label("成果文档", systemImage: "doc.text")
                }.accessibilityIdentifier("library.documents")
            }
            .font(.subheadline.weight(.semibold))
            .frame(minHeight: DS.TouchTarget.minimum)
            PhoneLibrarySavedSection(
                readingAnnotationsCount: readingAnnotations.count,
                bookmarksCount: bookmarkedMessages.count,
                theme: theme,
                onOpenSaved: { librarySheet = .saved },
                onOpenNotes: { shelf.showingReadingNotes = true },
                onOpenBookmarks: onOpenBookmarks
            )

            if let highlight = dailyAnnotation {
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

    private var previewSnapshot: SavedLibrarySnapshot? {
        guard wide, !dynamicTypeSize.isAccessibilitySize else { return nil }
        var combined = bookmarkedMessages.compactMap(SavedLibraryItem.init(message:))
        combined.append(contentsOf: readingAnnotations.prefix(3).map { SavedLibraryItem(note: $0.snapshot) })
        guard !combined.isEmpty else { return nil }
        combined.sort { lhs, rhs in
            lhs.date == rhs.date ? lhs.id < rhs.id : lhs.date > rhs.date
        }
        return SavedLibrarySnapshot(Array(combined.prefix(3)))
    }

    var body: some View {
        let recent = previewSnapshot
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
        .onGeometryChange(for: Bool.self) { $0.size.width >= 900 } action: { wide = $0 }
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
        .sheet(isPresented: $finding, onDismiss: openSavedDestination) {
            NavigationStack {
                KnowledgeFinder(onMessage: { savedDestination = .message($0); finding = false },
                                open: { savedDestination = .conversation($0); finding = false })
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { finding = false } } }
            }
        }
        .sheet(item: $selectedHighlight) { note in
            NavigationStack {
                SourceReader(source: note.snapshot.citation)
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
            SavedLibraryView(onOpenMessage: { route in
                savedDestination = .message(route)
                librarySheet = nil
            }, onQuote: { items in
                savedDestination = .conversation(try SavedLibraryDraft.create(for: items, in: modelContext))
                librarySheet = nil
            }, search: destination == .search ? LibrarySearchActions(
                prepareBookQuote: prepareBookQuote,
                openConversation: { chat in
                    savedDestination = .conversation(chat)
                    librarySheet = nil
                }
            ) : nil)
            .presentationSizing(.page)
        }
        .modifier(BookshelfSharedModalsModifier(shelf: shelf, providers: providers, open: onOpenConversation))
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
