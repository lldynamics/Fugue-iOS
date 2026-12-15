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
    let onOpenSearch: () -> Void
    let onOpenSettings: () -> Void
    let onOpenUsage: () -> Void
    var usesDedicatedPadBookshelf = false
    var showsSearchShortcut = true

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Query(sort: \ReadingAnnotation.updatedAt, order: .reverse) private var readingAnnotations: [ReadingAnnotation]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(filter: #Predicate<ChatMessage> { $0.isBookmarked && !$0.isContextDivider && $0.conversation != nil }) private var bookmarkedMessages: [ChatMessage]

    @State private var shelf = BookshelfPresentation()
    @State private var preferences = AppPreferences.shared
    @State private var ocrQueue = BackgroundPDFOCRQueue.shared
    @State private var showsSaved = false
    @State private var showsProjects = false
    @State private var showsLearning = false
    @State private var savedDestination: SavedDestination?
    private enum SavedDestination {
        case message(ConversationMessageRoute)
        case draft(Conversation)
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    if showsSearchShortcut {
                        PhoneLibrarySearchButton(onOpenSearch: onOpenSearch)
                    }
                    shelfActions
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
                            Text("继续学习", tableName: "ContinueLearning")
                        } icon: { Image(systemName: "graduationcap") }
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                        .dsCard(fill: DS.Surface.card)
                    }
                    .accessibilityIdentifier("library.learning")
                }
                .buttonStyle(.plain)

                PhoneLibrarySavedSection(
                    readingAnnotationsCount: readingAnnotations.count,
                    bookmarksCount: bookmarkedMessages.count,
                    theme: theme,
                    onOpenSaved: { showsSaved = true },
                    onOpenNotes: { shelf.showingReadingNotes = true },
                    onOpenBookmarks: onOpenBookmarks
                )

                if let highlight = dailyAnnotation {
                    PhoneLibraryDailyHighlightCard(highlight: highlight, theme: theme) {
                        shelf.showingReadingNotes = true
                    }
                }

                NavigationLink { PersonalMemoryView() } label: {
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Label("个人记忆", systemImage: "brain.head.profile").font(.subheadline.weight(.semibold))
                        Text("记忆独立管理，不会混入资料搜索或引用。", tableName: "SavedLibrary")
                            .font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .dsCard(fill: DS.Surface.card)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("library.tile.memory")
            }
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, DS.Spacing.lg)
            .padding(.top, DS.Spacing.xs)
            .padding(.bottom, DS.Spacing.xxl)
        }
        .background(DS.Surface.canvas.ignoresSafeArea())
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
        .sheet(isPresented: $showsLearning, onDismiss: { shelf.finish(onOpenConversation) }) {
            ContinueLearningHub(onClose: { showsLearning = false }, onOpenConversation: { chat in
                shelf.createdChat = chat
                showsLearning = false
            })
            .presentationSizing(.page)
        }
        .sheet(isPresented: $showsProjects, onDismiss: { shelf.finish(onOpenConversation) }) {
            ProjectWorkspace { chat in
                shelf.createdChat = chat
                showsProjects = false
            }
        }
        .sheet(isPresented: $showsSaved, onDismiss: openSavedDestination) {
            SavedLibraryView(onOpenMessage: { route in
                savedDestination = .message(route)
                showsSaved = false
            }, onQuote: { item in
                savedDestination = .draft(try SavedLibraryDraft.create(for: item, in: modelContext))
                showsSaved = false
            })
            .presentationSizing(.page)
        }
        .modifier(BookshelfSharedModalsModifier(shelf: shelf, providers: providers, open: onOpenConversation))
    }

    private func openSavedDestination() {
        let destination = savedDestination
        savedDestination = nil
        switch destination {
        case .message(let route): onOpenSavedMessage(route)
        case .draft(let chat): onOpenConversation(chat)
        case nil: break
        }
    }
}
