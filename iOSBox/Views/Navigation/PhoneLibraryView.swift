import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct PhoneLibraryView: View {
    let books: [BookVolume]
    let onOpenBookshelf: () -> Void
    let onOpenFriends: () -> Void
    let onResumeReading: (Conversation) -> Void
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
    @Query(filter: #Predicate<ChatMessage> { $0.isBookmarked && !$0.isContextDivider }) private var bookmarkedMessages: [ChatMessage]

    @State private var preferences = AppPreferences.shared
    @State private var ocrQueue = BackgroundPDFOCRQueue.shared
    @State private var pickingBookFile = false
    @State private var importingBook = false
    @State private var showingReadingNotes = false
    @State private var startingLibraryDiscussion = false
    @State private var createdLibraryChat: Conversation?
    @State private var bookError: String?
    @State private var showsSaved = false
    @State private var savedDestination: SavedDestination?
    private enum SavedDestination {
        case message(ConversationMessageRoute)
        case draft(Conversation)
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var bookmarkCount: Int {
        bookmarkedMessages.reduce(into: 0) { count, msg in
            if msg.conversation != nil { count += 1 }
        }
    }

    private var dailyAnnotation: ReadingAnnotation? {
        guard !readingAnnotations.isEmpty else { return nil }
        let day = Calendar.current.ordinality(of: .day, in: .year, for: .now) ?? 0
        return readingAnnotations[day % readingAnnotations.count]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                if showsSearchShortcut {
                    PhoneLibrarySearchButton(onOpenSearch: onOpenSearch)
                }

                BookshelfOCRJobsSection(queue: ocrQueue, theme: theme)

                if !usesDedicatedPadBookshelf {
                    Button(action: onOpenBookshelf) {
                        Label("书架", systemImage: "books.vertical")
                            .frame(minHeight: DS.TouchTarget.minimum)
                    }
                    .accessibilityIdentifier("workspace.workshop.books")
                }

                Button { showsSaved = true } label: {
                    VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                        Label { Text("已保存资料", tableName: "SavedLibrary").font(.headline) }
                              icon: { Image(systemName: "bookmark") }
                        Text("查找摘录、批注和收藏，回到出处或引用。", tableName: "SavedLibrary")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("library.saved.open")

                PhoneLibraryKnowledgeGridSection(
                    readingAnnotationsCount: readingAnnotations.count,
                    bookmarksCount: bookmarkCount,
                    booksCount: books.count,
                    theme: theme,
                    onOpenNotes: { showingReadingNotes = true },
                    onOpenBookmarks: onOpenBookmarks
                )

                NavigationLink { PersonalMemoryView() } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("个人记忆", systemImage: "brain.head.profile").font(.subheadline.weight(.semibold))
                        Text("记忆独立管理，不会混入资料搜索或引用。", tableName: "SavedLibrary")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("library.tile.memory")

                // Friends live in their own tab whenever book friends are enabled; no duplicate entry here.

                if let highlight = dailyAnnotation {
                    PhoneLibraryDailyHighlightCard(highlight: highlight, theme: theme) {
                        showingReadingNotes = true
                    }
                }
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
                            pickingBookFile = true
                        } label: {
                            Label("从文件导入书籍", systemImage: "book.badge.plus")
                        }
                        .disabled(importingBook)
                    }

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
                        Label("阅读笔记", systemImage: "book.pages")
                    }
                } label: {
                    if importingBook {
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
    }

    // MARK: - Actions

    private func routeCreatedLibraryChatIfNeeded() {
        guard let chat = createdLibraryChat else { return }
        createdLibraryChat = nil
        onOpenConversation(chat)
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
