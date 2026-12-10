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

    private var readingSession: BookshelfReadingSession? {
        let chapters = savedChapterMap
        let dates = BookshelfReadingMetrics.lastReadDateMap(readingStates: readingStates, conversations: conversations)
        return BookshelfReadingMetrics.activeReadingSession(
            books: books,
            conversations: conversations,
            chapterMap: chapters,
            readDates: dates
        )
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
                PhoneLibrarySearchButton(onOpenSearch: onOpenSearch)

                BookshelfOCRJobsSection(queue: ocrQueue, theme: theme)

                if readingSession != nil || pausedPracticeSession != nil {
                    VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                        if let session = readingSession {
                            PhoneLibraryContinueReadingCard(
                                session: session,
                                theme: theme,
                                onResumeReading: onResumeReading
                            )
                        }
                        if let paused = pausedPracticeSession {
                            PhoneLibraryPausedPracticeRow(paused: paused, theme: theme) {
                                coachSheetRoute = .resume(paused.id)
                            }
                        }
                    }
                }

                PhoneLibraryBookshelfPreviewSection(
                    books: books,
                    savedChapterMap: savedChapterMap,
                    importingBook: importingBook,
                    theme: theme,
                    onOpenAllBooks: { onOpenSection(.books) },
                    onPickBookFile: { pickingBookFile = true },
                    onSelectBook: { startKnowledgeChat(with: $0) }
                )

                PhoneLibraryKnowledgeGridSection(
                    readingAnnotationsCount: readingAnnotations.count,
                    bookmarksCount: counts.bookmarks,
                    enabledMemoryCount: enabledMemoryCount,
                    arenaDecisionsCount: counts.arenaDecisions,
                    booksCount: books.count,
                    showsArena: preferences.showsArena,
                    theme: theme,
                    onOpenNotes: { showingReadingNotes = true },
                    onOpenBookmarks: onOpenBookmarks
                )

                PhoneLibraryAssistantsToolsSection(
                    booksEmpty: books.isEmpty,
                    presetsCount: presets.count,
                    friendCount: friendCount,
                    roundtableCount: roundtableCount,
                    dueCoachCount: preferences.showsEnglishCoach ? coachStore.dueReviewCards(limit: 99).count : 0,
                    preferences: preferences,
                    theme: theme,
                    onOpenSection: onOpenSection,
                    onOpenCoachHub: { coachSheetRoute = .hub }
                )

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
