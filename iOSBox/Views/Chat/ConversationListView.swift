import SwiftUI
import SwiftData
import UIKit
import FugueCore
import FuguePersistence

struct ConversationListView: View {
    @Binding var pendingConversationToOpen: Conversation?
    @Binding var pendingMessageRoute: ConversationMessageRoute?

    var selectSection: ((Int) -> Void)?

    init(
        pendingConversationToOpen: Binding<Conversation?>,
        pendingMessageRoute: Binding<ConversationMessageRoute?> = .constant(nil),
        selectSection: ((Int) -> Void)? = nil
    ) {
        self.selectSection = selectSection
        if let raw = UserDefaults.standard.string(forKey: "home.launch"), let tab = PhoneWorkspaceTab(rawValue: raw),
           tab != .friends || AppPreferences.shared.showsFriendsWorkspace {
            _phoneTab = State(initialValue: tab)
        }
        self._pendingConversationToOpen = pendingConversationToOpen
        self._pendingMessageRoute = pendingMessageRoute
    }

    @Environment(AppEnvironment.self) var injectedAppEnvironment: AppEnvironment?
    @Environment(WorkspaceNavigation.self) var workspaceNavigation: WorkspaceNavigation?
    @Environment(\.modelContext) var modelContext
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Environment(\.verticalSizeClass) var verticalSizeClass
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.scenePhase) var scenePhase
    @Query(sort: \Conversation.updatedAt, order: .reverse) var conversations: [Conversation]
    @Query(sort: \ProviderConfig.sortOrder) var providers: [ProviderConfig]
    @Query(sort: \BookVolume.importedAt, order: .reverse) var books: [BookVolume]

    @State var splitSelection: Conversation?
    @State var splitSearchRoute: ConversationMessageRoute?
    @State var columnVisibility: NavigationSplitViewVisibility = .all
    @State var isReadingFocused = false

    // Focus only overrides presentation. Keep the user's normal sidebar choice in scene storage.
    private var presentedColumns: Binding<NavigationSplitViewVisibility> {
        Binding(get: { isReadingFocused ? .detailOnly : columnVisibility }, set: { value in
            if isReadingFocused {
                guard value != .detailOnly else { return }
                isReadingFocused = false
            }
            columnVisibility = value
        })
    }
    @State var historySearch = HistorySearchSession()
    @State var searchRevision = 0

    struct SearchRefresh: Equatable {
        let query: HistorySearchQuery
        let revision: Int
    }

    var chatRuntime: ChatRuntime {
        (injectedAppEnvironment ?? .shared).chat
    }

    var searchQuery: HistorySearchQuery {
        HistorySearchQuery(
            text: searchText.trimmingCharacters(in: .whitespacesAndNewlines),
            tag: selectedFilterTag,
            bookmarkedChatsOnly: showOnlyBookmarked,
            scope: searchScope,
            includeReasoning: searchIncludeReasoning
        )
    }

    @State var searchText: String = ""
    @State var searchScope: GlobalSearchScope = .all
    @State var searchIncludeReasoning = true
    @State var selectedBookSearchHit: BookSearchHit?
    @State var pendingSearchHitRoute: (chat: Conversation, onPhone: Bool)?
    @State var selectedFilterTag: String? = nil
    @State var showOnlyBookmarked = false
    @State var tagEditingConversation: Conversation?
    @State var tagDraft: String = ""
    @State var pendingDeletion: Conversation?
    @State var deletionError: String?
    @State var deletionUndo: ConversationDeletionUndo?
    @State var studySetupChat: Conversation?
    @State var showDailyReview = false
    @State var showBookmarksHub = false
    @State var showQuickKeySetup = false
    @State var readyModelCount = 0
    @State var bookmarkedConversationIDs: Set<UUID> = []
    @State var postSaveRefreshTask: Task<Void, Never>?
    @State var isBatchSelecting = false
    @SceneStorage("iosbox.scene.conversationID") var sceneConversationIDRaw: String = ""
    @SceneStorage("iosbox.scene.columnVisibility") var sceneColumnVisibilityRaw: String = ""
    @SceneStorage("iosbox.scene.settingsDestination") var sceneSettingsDestinationRaw: String = ""
    @State var didRestoreSceneConversation = false
    @State var didRestoreSceneColumnVisibility = false
    @State var containerWidth: CGFloat = 0
    @State var batchSelectedIDs: Set<UUID> = []
    @State var showBatchDeleteConfirm = false
    @State var showBatchTagAlert = false
    @State var batchTagDraft = ""
    @State var batchExportItem: BatchExportSelection?
    @State var landingDraft: Conversation?
    @State var phoneHistoryOverride: Bool?
    @State var phoneDetailPanelOpen = false
    @State var phoneWindowWidth: CGFloat = 0
    @State var phoneFriendChat: Conversation?
    @State var phoneTab: PhoneWorkspaceTab = .conversation
    enum PhoneDestination: Hashable { case archive, find, chat }
    @State var phonePath: [PhoneDestination] = []
    @State var phoneComposeEntry: PhoneComposeEntry?
    @State var historySearchPresented = false
    @State var globalQuery = ""
    @State var isPhoneKeyboardVisible = false
    @State var preferredPadColumn: NavigationSplitViewColumn = .detail
    @State var settingsDestination: PadSettingsSplitView.Destination = .overview
    @State var localPadSpace: WorkspaceNavigation.PadSpace = .chat
    @State var localCommandPalettePresented = false
    @State var paletteConversation: Conversation?
    @State var pendingPaletteAction: (() -> Void)?
    @State var preferences = AppPreferences.shared

    var theme: DS.AccentTheme { preferences.accentTheme }

    var usesPhoneWorkspace: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
    }

    var hasPersistentStore: Bool {
        modelContext.container.configurations.contains { !$0.isStoredInMemoryOnly }
    }

    private var canHandlePadCommand: Bool {
        !usesPhoneWorkspace && !AppLockController.shared.effectiveIsLocked() && isActiveCommandScene
    }

    var isActiveCommandScene: Bool {
        if let workspaceNavigation {
            return workspaceNavigation.isActiveCommandTarget(fallbackScenePhase: scenePhase)
        }
        return WorkspaceNavigation.isFallbackActiveScene(scenePhase: scenePhase)
    }

    var activeReadingVolumeID: UUID? {
        splitSearchRoute?.conversation.readingVolumeID ?? splitSelection?.readingVolumeID
    }

    func preferredColumnVisibility(
        for width: CGFloat,
        space: WorkspaceNavigation.PadSpace,
        readingVolumeID: UUID?
    ) -> NavigationSplitViewVisibility {
        switch space {
        case .settings:
            return .detailOnly
        case .friends:
            return width >= 1180 ? .all : .detailOnly
        case .chat:
            if readingVolumeID != nil {
                return width >= 1280 ? .all : .detailOnly
            }
            return width >= 900 ? .all : .detailOnly
        case .bookshelf, .workshop, .usage:
            return width >= 900 ? .all : .detailOnly
        }
    }

    var activePadSpace: WorkspaceNavigation.PadSpace {
        get { workspaceNavigation?.padSpace ?? localPadSpace }
        nonmutating set {
            if let workspaceNavigation {
                workspaceNavigation.padSpace = newValue
            } else {
                localPadSpace = newValue
            }
        }
    }

    var commandPaletteBinding: Binding<Bool> {
        Binding(
            get: { workspaceNavigation?.isCommandPalettePresented ?? localCommandPalettePresented },
            set: { value in
                if let workspaceNavigation {
                    workspaceNavigation.isCommandPalettePresented = value
                } else {
                    localCommandPalettePresented = value
                }
            }
        )
    }

    var usesPhoneChatColumns: Bool {
        horizontalSizeClass == .regular && verticalSizeClass == .regular && phoneWindowWidth >= 640
    }

    var phoneShowsChat: Bool {
        (phoneTab == .conversation && phonePath.last == .chat) || (phoneTab == .friends && phoneFriendChat != nil)
    }

    var showsPhoneTabBar: Bool {
        !isPhoneKeyboardVisible && (usesPhoneChatColumns || !phoneShowsChat)
    }

    var availableTags: [String] {
        let tags = Set(conversations.compactMap { conv -> String? in
            let t = conv.folderTag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? nil : t
        })
        return tags.sorted()
    }

    var filteredConversations: [Conversation] {
        conversations.filter { conv in
            if showOnlyBookmarked && !bookmarkedConversationIDs.contains(conv.id) {
                return false
            }
            if let selectedFilterTag {
                if conv.folderTag?.trimmingCharacters(in: .whitespacesAndNewlines) != selectedFilterTag {
                    return false
                }
            }
            return true
        }
    }

    var readyProviderCount: Int {
        providers.filter(\.isReadyForChat).count
    }

    @discardableResult
    func refreshBookmarkedIndex() -> Int {
        bookmarkedConversationIDs = Set(conversations.filter { $0.bookmarkedCount > 0 }.map(\.id))
        return conversations.reduce(0) { $0 + $1.bookmarkedCount }
    }

    func schedulePostSaveRefresh(immediate: Bool = false) {
        postSaveRefreshTask?.cancel()
        postSaveRefreshTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
            }
            guard chatRuntime.sessions.activeConversationIDs.isEmpty else { return }
            let count = refreshBookmarkedIndex()
            WidgetSnapshotService.shared.sync(context: modelContext, bookmarkedCount: count)
            if !searchQuery.text.isEmpty { searchRevision += 1 }
        }
    }

    private var padSplitWorkspace: some View {
        GeometryReader { proxy in
            NavigationSplitView(columnVisibility: presentedColumns, preferredCompactColumn: $preferredPadColumn) {
                padSidebarColumn
                    .navigationSplitViewColumnWidth(min: 256, ideal: 296, max: 350)
            } detail: {
                padDetailColumn
            }
            .navigationSplitViewStyle(.balanced)
            .onChange(of: proxy.size.width, initial: true) { oldWidth, newWidth in
                handlePadWidthChange(oldWidth: oldWidth, newWidth: newWidth)
            }
            .onChange(of: columnVisibility) { _, newValue in
                guard !usesPhoneWorkspace, hasPersistentStore, activePadSpace == .chat else { return }
                sceneColumnVisibilityRaw = (newValue == .detailOnly) ? "detailOnly" : "all"
            }
            .onChange(of: settingsDestination) { _, newDest in
                guard !usesPhoneWorkspace, hasPersistentStore else { return }
                sceneSettingsDestinationRaw = newDest.storageKey
            }
            .onChange(of: activePadSpace) { _, newSpace in
                isReadingFocused = false
                preferredPadColumn = .detail
                syncWorkspaceWindowRegistration(markActive: false)
                guard containerWidth > 0 else { return }
                columnVisibility = preferredColumnVisibility(
                    for: containerWidth,
                    space: newSpace,
                    readingVolumeID: activeReadingVolumeID
                )
            }
        }
    }

    private func handlePadWidthChange(oldWidth: CGFloat, newWidth: CGFloat) {
        guard newWidth > 0 else { return }
        containerWidth = newWidth
        let target = preferredColumnVisibility(
            for: newWidth,
            space: activePadSpace,
            readingVolumeID: activeReadingVolumeID
        )
        if target == .detailOnly {
            preferredPadColumn = .detail
        }
        let previousTarget = oldWidth > 0
            ? preferredColumnVisibility(
                for: oldWidth,
                space: activePadSpace,
                readingVolumeID: activeReadingVolumeID
            )
            : nil
        if previousTarget != target {
            if oldWidth == 0,
               hasPersistentStore,
               !didRestoreSceneColumnVisibility,
               !sceneColumnVisibilityRaw.isEmpty,
               activePadSpace == .chat,
               target == .all {
                didRestoreSceneColumnVisibility = true
                columnVisibility = sceneColumnVisibilityRaw == "detailOnly" ? .detailOnly : .all
            } else {
                columnVisibility = target
            }
        }
    }

    private var workspaceShellWithSceneTracking: some View {
        Group {
            if usesPhoneWorkspace {
                phoneWorkspace
            } else {
                padSplitWorkspace
            }
        }
        .background(DS.Surface.canvas.ignoresSafeArea())
        .onChange(of: activeReadingVolumeID) { _, bookID in
            isReadingFocused = false
            guard !usesPhoneWorkspace, containerWidth > 0, activePadSpace == .chat else { return }
            columnVisibility = preferredColumnVisibility(
                for: containerWidth,
                space: activePadSpace,
                readingVolumeID: bookID
            )
        }
        .onChange(of: splitSelection) { _, selected in
            isReadingFocused = false
            guard !usesPhoneWorkspace, didRestoreSceneConversation else { return }
            if let selected, selected.modelContext != nil, !selected.isDeleted {
                sceneConversationIDRaw = selected.id.uuidString
            } else if selected == nil {
                sceneConversationIDRaw = ""
            }
            syncWorkspaceWindowRegistration(markActive: false)
        }
        .onChange(of: splitSelection?.title) { _, _ in
            syncWorkspaceWindowRegistration(markActive: false)
        }
        .onChange(of: splitSearchRoute?.conversation.id) { _, _ in
            isReadingFocused = false
            syncWorkspaceWindowRegistration(markActive: false)
        }
        .onChange(of: workspaceNavigation?.windowSceneRevision) { _, _ in
            syncWorkspaceWindowRegistration(markActive: true)
        }
        .onChange(of: scenePhase) { _, phase in
            guard !usesPhoneWorkspace else { return }
            if phase == .active {
                if let key = workspaceNavigation?.sceneKey {
                    SceneWindowCoordinator.shared.markSceneActive(key)
                }
                syncWorkspaceWindowRegistration(markActive: true)
            }
        }
    }

    private var baseWorkspaceView: some View {
        workspaceShellWithSceneTracking
        .onReceive(NotificationCenter.default.publisher(for: .fugueCreateNewChat)) { _ in
            guard !AppLockController.shared.effectiveIsLocked(),
                  isActiveCommandScene else { return }
            if usesPhoneWorkspace {
                startPhoneChat(.writing)
            } else {
                activePadSpace = .chat
                createNewConversation()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueToggleSidebar)) { _ in
            guard canHandlePadCommand else { return }
            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
                if isReadingFocused || columnVisibility == .detailOnly {
                    isReadingFocused = false
                    preferredPadColumn = .sidebar
                    columnVisibility = .all
                } else {
                    columnVisibility = .detailOnly
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueFocusGlobalSearch)) { _ in
            guard canHandlePadCommand else { return }
            isReadingFocused = false
            preferredPadColumn = .sidebar
            columnVisibility = .all
            historySearchPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueSelectAdjacentConversation)) { notification in
            guard canHandlePadCommand, let delta = notification.object as? Int else { return }
            let list = filteredConversations
            guard !list.isEmpty else { return }
            if let current = splitSelection, let idx = list.firstIndex(where: { $0.id == current.id }) {
                let nextIndex = min(max(0, idx + delta), list.count - 1)
                if nextIndex != idx {
                    openConversation(list[nextIndex])
                }
            } else {
                openConversation(list[0])
            }
        }
        .onAppear {
            updateReadiness()
            refreshBookmarkedIndex()
            restoreSceneConversationIfNeeded()
            if !usesPhoneWorkspace, hasPersistentStore,
               let restoredSettings = PadSettingsSplitView.Destination(storageKey: sceneSettingsDestinationRaw) {
                settingsDestination = restoredSettings
            }
            if !usesPhoneWorkspace && landingDraft == nil {
                landingDraft = reusableEmptyConversation() ?? newDraft()
            }
            handleQuickActionIfNeeded()
            syncWorkspaceWindowRegistration(markActive: true)
        }
        .onChange(of: SystemEntryRouter.shared.pendingQuickAction, initial: true) { _, action in
            if action != nil {
                handleQuickActionIfNeeded()
            }
        }
        .onChange(of: preferences.defaultTargetID) { refreshUntouchedLanding() }
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave, object: modelContext)) { _ in
            if usesPhoneWorkspace && landingDraft?.modelContext != nil { landingDraft = nil }
            if chatRuntime.sessions.activeConversationIDs.isEmpty {
                schedulePostSaveRefresh()
            }
        }
        .onChange(of: chatRuntime.sessions.activeConversationIDs.isEmpty) { _, isIdle in
            if isIdle {
                schedulePostSaveRefresh(immediate: true)
            }
        }
        .onDisappear {
            postSaveRefreshTask?.cancel()
            postSaveRefreshTask = nil
        }
        .onChange(of: SystemIntegration.fingerprint(providers)) { updateReadiness(); refreshUntouchedLanding() }
        .onReceive(NotificationCenter.default.publisher(for: .iosBoxCredentialsChanged)) { _ in updateReadiness() }
    }

    var body: some View {
        baseWorkspaceView
        .sheet(item: $studySetupChat) { draft in
            StudyCheckpointEditor(chat: draft, original: nil) { entry in
                let chat = try entry.start(in: modelContext) { draft }
                openConversation(chat)
            }
        }
        .sheet(isPresented: $showQuickKeySetup) {
            QuickKeySetupSheet()
        }
        .sheet(isPresented: commandPaletteBinding, onDismiss: {
            if let chat = paletteConversation {
                paletteConversation = nil
                openSearchConversation(chat)
            }
            if let action = pendingPaletteAction {
                pendingPaletteAction = nil
                action()
            }
        }) {
            PadCommandPaletteSheet(
                conversations: conversations,
                books: books,
                onSelectSpace: { space in
                    selectPadSpace(space)
                },
                onSelectConversation: { conv in
                    paletteConversation = conv
                },
                onOpenBook: { book in
                    openBookFromPalette(book)
                },
                onSelectPersona: { profile in
                    if let chat = try? PersonaLibrary.privateChat(with: profile, in: modelContext) {
                        paletteConversation = chat
                    }
                },
                onSelectSettingsDestination: { dest in
                    settingsDestination = dest
                    selectPadSpace(.settings)
                },
                onCreateNewChat: {
                    activePadSpace = .chat
                    createNewConversation()
                },
                onToggleInspector: {
                    activePadSpace = .chat
                    NotificationCenter.default.post(name: .fugueToggleInspector, object: nil)
                },
                onToggleSidebar: {
                    NotificationCenter.default.post(name: .fugueToggleSidebar, object: nil)
                },
                onSwitchModel: {
                    activePadSpace = .chat
                    pendingPaletteAction = {
                        NotificationCenter.default.post(name: .fugueOpenModelPicker, object: nil)
                    }
                },
                onCopyLastReply: {
                    activePadSpace = .chat
                    pendingPaletteAction = {
                        NotificationCenter.default.post(name: .fugueCopyLastReply, object: nil)
                    }
                },
                onRegenerateLastReply: {
                    activePadSpace = .chat
                    pendingPaletteAction = {
                        NotificationCenter.default.post(name: .fugueRegenerateLastReply, object: nil)
                    }
                }
            )
            .tint(theme.tintColor)
        }
        .sheet(isPresented: $showDailyReview) {
            NavigationStack { DailyReview().toolbar { Button("完成") { showDailyReview = false } } }
        }
        .sheet(isPresented: $showBookmarksHub) {
            BookmarksHubSheet(
                onJumpToRoute: openSearchRoute,
                onBookmarksChanged: {
                    let count = refreshBookmarkedIndex()
                    WidgetSnapshotService.shared.sync(context: modelContext, bookmarkedCount: count)
                }
            )
            .presentationSizing(.page)
        }
        .sheet(item: $batchExportItem) { item in
            BatchExportPreviewSheet(selection: item)
        }
        .sheet(item: $selectedBookSearchHit, onDismiss: {
            guard let route = pendingSearchHitRoute else { return }
            pendingSearchHitRoute = nil
            if route.onPhone { openPhoneChat(route.chat, entry: .writing) }
            else { openConversation(route.chat) }
        }) { hit in
            NavigationStack {
                BookSearchHitReader(hit: hit) { citation, existing in
                    let chat = try prepareBookQuote(hit, citation: citation, existing: existing)
                    pendingSearchHitRoute = (chat, usesPhoneWorkspace)
                    selectedBookSearchHit = nil
                }
            }
        }
        .overlay(alignment: .bottom) {
            if !usesPhoneWorkspace {
                VStack(spacing: DS.Spacing.xs) {
                    if let undo = deletionUndo { undoDeletionBanner(undo, floating: true) }
                    integrationErrorBanner(floating: true)
                }
                .padding(.horizontal, DS.Spacing.lg)
                .padding(.bottom, DS.Spacing.lg)
                .dsAnimation(.snappy(duration: 0.22), value: deletionUndo?.id)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if usesPhoneWorkspace {
                if let undo = deletionUndo { undoDeletionBanner(undo, floating: false) }
                integrationErrorBanner(floating: false)
            }
        }
        .alert("删除这段对话？", isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
               presenting: pendingDeletion) { chat in
            Button("取消", role: .cancel) { }
            Button("删除", role: .destructive) { deleteConversations([chat], allowUndo: true) }
            Button("立即永久删除", role: .destructive) { deleteConversations([chat], allowUndo: false) }
        } message: { chat in
            Text("将删除「\(chat.title)」及其所有消息和草稿。")
        }
        .alert("无法更新对话记录", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("确定", role: .cancel) { }
        } message: { Text(deletionError ?? "") }
        .alert("设置分组标签", isPresented: Binding(
            get: { tagEditingConversation != nil },
            set: { if !$0 { tagEditingConversation = nil } }
        )) {
            TextField("标签名称（留空清除）", text: $tagDraft)
            Button("取消", role: .cancel) { tagEditingConversation = nil }
            Button("保存") {
                if let conv = tagEditingConversation {
                    let cleaned = tagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    conv.setFolderTag(cleaned.isEmpty ? nil : cleaned)
                    try? modelContext.save()
                }
                tagEditingConversation = nil
            }
        }
        .onChange(of: pendingConversationToOpen, initial: true) { _, newValue in
            if let conv = newValue {
                openConversation(conv)
                pendingConversationToOpen = nil
            }
        }
        .onChange(of: pendingMessageRoute, initial: true) { _, route in
            if let route {
                openSearchRoute(route)
                pendingMessageRoute = nil
            }
        }
    }
}
