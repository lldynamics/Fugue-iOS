import SwiftData
import SwiftUI

struct AssistantListView: View {
    enum WorkshopSection: String, CaseIterable, Identifiable {
        case friends
        case books
        case presets
        case roundtables
        case study

        var id: String { rawValue }

        var title: String {
            switch self {
            case .friends: return String(localized: "好友")
            case .presets: return String(localized: "助手预设")
            case .roundtables: return String(localized: "圆桌")
            case .books: return String(localized: "书架")
            case .study: return String(localized: "学习")
            }
        }
    }

    @Binding var activeSection: WorkshopSection
    var onClose: (() -> Void)? = nil
    var onOpenSpace: ((WorkspaceNavigation.PadSpace) -> Void)? = nil
    var onStartChatWithPreset: (AssistantPreset) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(WorkspaceNavigation.self) private var workspaceNavigation: WorkspaceNavigation?
    @Query(sort: \AssistantPreset.sortOrder) private var presets: [AssistantPreset]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Query(sort: \PersonaProfile.name) private var profiles: [PersonaProfile]
    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @Query private var readingStates: [ShelfReadingState]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.editMode) private var editMode

    @State private var internalEditMode: EditMode = .inactive
    @State private var inviting: Conversation?
    @State private var invitedProfile: GroupMember?
    @State private var showBookFriends = false
    @State private var preselectedBookID: UUID?
    @State private var editingPreset: AssistantPreset?
    @State private var showCreateSheet = false
    @State private var showGroupSetup = false
    @State private var pickingBookFile = false
    @State private var importingBook = false
    @State private var startingLibraryDiscussion = false
    @State private var createdLibraryChatID: UUID?
    @State private var showingReadingNotes = false
    @State private var bookToRemove: BookVolume?
    @State private var bookError: String?
    @State private var preferences = AppPreferences.shared
    @State private var ocrQueue = BackgroundPDFOCRQueue.shared
    @State private var showEnglishCoach = false
    @State private var activeMemorySubject: FriendMemorySubject?

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var visibleSections: [WorkshopSection] {
        let sections = WorkshopSection.allCases.filter { section in
            switch section {
            case .friends: return onOpenSpace == nil && preferences.showsBookFriends
            case .books: return onOpenSpace == nil
            case .presets: return true
            case .roundtables: return preferences.showsGroupChat
            case .study: return preferences.showsEnglishCoach
            }
        }
        return sections.isEmpty ? [.presets, .books] : sections
    }

    private var effectiveEditMode: Binding<EditMode> {
        editMode ?? $internalEditMode
    }

    private var usesPadCardStage: Bool {
        horizontalSizeClass == .regular
            && effectiveEditMode.wrappedValue.isEditing != true
            && !dynamicTypeSize.isAccessibilitySize
            && (activeSection == .presets || activeSection == .roundtables)
    }

    private func reconcileVisibleSection() {
        if !visibleSections.contains(activeSection), let first = visibleSections.first {
            activeSection = first
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if activeSection == .study && preferences.showsEnglishCoach {
                    VStack(spacing: 0) {
                        adaptiveSectionPicker
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, DS.Spacing.lg)
                            .padding(.vertical, DS.Spacing.xs)
                            .background(DS.Surface.grouped)

                        EnglishCoachHubView(
                            embeddedInSplitWorkspace: true,
                            onOpenConversation: { exported in
                                openConversationInCurrentWindow(exported.id)
                                onOpenSpace?(.chat)
                                onClose?()
                            }
                        )
                    }
                } else if usesPadCardStage {
                    padWorkshopStage
                } else {
                    List {
                        Section {
                            adaptiveSectionPicker
                                .frame(maxWidth: .infinity)
                                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                                .listRowBackground(Color.clear)
                        }

                        if preferences.showsArena && onOpenSpace == nil {
                            NavigationLink { ArenaDecisionLibrary() } label: { Label("模型对比记录", systemImage: "checkmark.bubble") }
                        }
                        switch activeSection {
                        case .friends:
                            if EmptyFriendsView.isNeeded(profiles: profiles, conversations: conversations, showsGroupChat: false) {
                                EmptyFriendsView()
                                    .listRowBackground(Color.clear)
                            }
                            LinkedChatFriendsSection(conversations: conversations) { id in openConversationInCurrentWindow(id) }
                            PersonaDirectorySection(
                                profiles: profiles,
                                invite: { invitedProfile = $0 },
                                allowsGroupInvitations: preferences.showsGroupChat,
                                onOpenMemory: { activeMemorySubject = $0 }
                            )
                            BookFriendsDirectorySection(
                                conversations: conversations,
                                books: books,
                                allowsGroupInvitations: preferences.showsGroupChat,
                                onInviteBookFriend: { inviting = $0 },
                                onOpenMemory: { activeMemorySubject = $0 }
                            )
                        case .presets:
                            WorkshopPresetsListSection(
                                presets: presets,
                                preferences: preferences,
                                onCreatePreset: { showCreateSheet = true },
                                onEditPreset: { editingPreset = $0 },
                                onStartChatWithPreset: onStartChatWithPreset,
                                onError: { bookError = $0 }
                            )
                        case .roundtables:
                            WorkshopRoundtablesListSection(
                                providers: providers,
                                profiles: profiles,
                                preferences: preferences,
                                onNeedGroupSetup: { showGroupSetup = true },
                                onOpenConversation: { openConversationInCurrentWindow($0) }
                            )
                        case .books:
                            WorkshopBookshelfSection(
                                books: books,
                                readingStates: readingStates,
                                ocrQueue: ocrQueue,
                                importingBook: importingBook,
                                theme: theme,
                                onStartLibraryDiscussion: { startingLibraryDiscussion = true },
                                onPickBookFile: { pickingBookFile = true },
                                onShowReadingNotes: { showingReadingNotes = true },
                                onStartKnowledgeChat: { book, newDiscussion in
                                    startKnowledgeChat(with: book, newDiscussion: newDiscussion)
                                },
                                onCreateBookFriend: { book in
                                    preselectedBookID = book.id
                                    showBookFriends = true
                                },
                                onRemoveBook: { bookToRemove = $0 }
                            )
                        case .study:
                            EmptyView()
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .background(DS.Surface.grouped)
            .onAppear { reconcileVisibleSection() }
            .onChange(of: visibleSections) { _, _ in reconcileVisibleSection() }
            .onChange(of: activeSection) { _, next in
                if next != .presets && effectiveEditMode.wrappedValue.isEditing {
                    effectiveEditMode.wrappedValue = .inactive
                }
            }
            .navigationTitle(onOpenSpace != nil ? String(localized: "工作台") : activeSection.title)
            .navigationBarTitleDisplayMode(horizontalSizeClass == .regular ? .inline : .automatic)
            .toolbar {
                PadCompactSpaceToolbarContent()
                if horizontalSizeClass == .regular {
                    ToolbarItem(placement: .topBarTrailing) {
                        OptionalModuleControls(compact: true)
                    }
                }
                if let onClose {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成", action: onClose)
                            .tint(.primary)
                    }
                }
                if activeSection == .presets {
                    ToolbarItem(placement: .topBarTrailing) {
                        EditButton()
                            .accessibilityIdentifier("assistants.editPresets")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if let onOpenSpace {
                        Menu {
                            Button { showCreateSheet = true } label: { Label("新建助手", systemImage: "plus") }
                            Button { startingLibraryDiscussion = true } label: { Label("用一组资料新建对话", systemImage: "books.vertical") }
                                .disabled(books.isEmpty)
                            if preferences.showsGroupChat {
                                Button { showGroupSetup = true } label: { Label("发起圆桌群聊", systemImage: "person.3") }
                            }
                            Divider()
                            Button { onOpenSpace(.bookshelf) } label: { Label("书架", systemImage: "books.vertical") }
                            if preferences.showsBookFriends {
                                Button { onOpenSpace(.friends) } label: { Label("好友", systemImage: "person.2") }
                            }
                        } label: { Label("工作台操作", systemImage: "ellipsis.circle") }
                        .accessibilityIdentifier("workshop.actions")
                    } else {
                        workshopCreationButton
                    }
                }
            }
            .environment(\.editMode, effectiveEditMode)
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
            .friendsSharedSheets(
                showBookFriends: $showBookFriends,
                preselectedBookID: preselectedBookID,
                invitedProfile: $invitedProfile,
                activeMemorySubject: $activeMemorySubject,
                invitingBookChat: $inviting,
                showGroupSetup: $showGroupSetup,
                providers: providers,
                presets: presets,
                onCreatedChat: { createdLibraryChatID = $0.id },
                onDismissCreatedChat: routeCreatedLibraryChatIfNeeded
            )
            .sheet(item: $editingPreset) { preset in
                AssistantEditorSheet(preset: preset)
            }
            .sheet(isPresented: $showCreateSheet) {
                AssistantEditorSheet(preset: nil)
            }
            .sheet(isPresented: $showEnglishCoach) {
                EnglishCoachHubView(onClose: { showEnglishCoach = false })
            }
        }
    }

    @ViewBuilder
    private var workshopCreationButton: some View {
        switch activeSection {
        case .friends:
            FriendsAddMenu(
                providers: providers,
                onCreateBookFriend: {
                    preselectedBookID = books.first?.id
                    showBookFriends = true
                },
                onCreateGroup: preferences.showsGroupChat ? { showGroupSetup = true } : nil
            )
        case .presets:
            Button { showCreateSheet = true } label: { Label("新建助手", systemImage: "plus") }
        case .books:
            Button { pickingBookFile = true } label: { Label("从文件导入书籍", systemImage: "plus") }
                .disabled(importingBook)
        case .roundtables:
            if preferences.showsGroupChat {
                Button { showGroupSetup = true } label: { Label("发起自定义圆桌", systemImage: "plus") }
            }
        case .study:
            EmptyView()
        }
    }

    private var sectionPicker: some View {
        Picker("分类", selection: $activeSection) {
            ForEach(visibleSections) { section in Text(section.title).tag(section) }
        }
    }

    @ViewBuilder
    private var adaptiveSectionPicker: some View {
        if dynamicTypeSize.isAccessibilitySize {
            sectionPicker.pickerStyle(.menu)
        } else {
            ViewThatFits(in: .horizontal) {
                sectionPicker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                sectionPicker.pickerStyle(.menu)
            }
        }
    }

    private var padWorkshopStage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                HStack {
                    Spacer(minLength: 0)
                    adaptiveSectionPicker
                    Spacer(minLength: 0)
                }
                .padding(.top, DS.Spacing.xs)

                switch activeSection {
                case .presets:
                    WorkshopPresetsPadStage(
                        presets: presets,
                        preferences: preferences,
                        onCreatePreset: { showCreateSheet = true },
                        onEditPreset: { editingPreset = $0 },
                        onStartChatWithPreset: onStartChatWithPreset,
                        onError: { bookError = $0 }
                    )
                case .roundtables:
                    WorkshopRoundtablesPadStage(
                        providers: providers,
                        profiles: profiles,
                        preferences: preferences,
                        onNeedGroupSetup: { showGroupSetup = true },
                        onOpenConversation: { openConversationInCurrentWindow($0) }
                    )
                default:
                    EmptyView()
                }
            }
            .padding(.horizontal, DS.Spacing.xl)
            .padding(.vertical, DS.Spacing.lg)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func openConversationInCurrentWindow(_ id: UUID, openOriginal: Bool = false) {
        BookshelfReadingMetrics.openConversationInCurrentWindow(id, openOriginal: openOriginal, navigation: workspaceNavigation)
    }

    private func routeCreatedLibraryChatIfNeeded() {
        guard let id = createdLibraryChatID else { return }
        createdLibraryChatID = nil
        onClose?()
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
            onClose?()
            openConversationInCurrentWindow(chat.id, openOriginal: !newDiscussion)
        } catch {
            bookError = error.localizedDescription
        }
    }

    private func importBookToShelf(_ url: URL) {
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
}
