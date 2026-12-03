import SwiftUI
import SwiftData
import UIKit

struct ConversationListView: View {
    @Binding var pendingConversationToOpen: Conversation?
    @Binding var pendingMessageRoute: ConversationMessageRoute?

    var selectSection: ((Int) -> Void)?
    var onStartChatWithPreset: ((AssistantPreset) -> Void)?

    init(
        pendingConversationToOpen: Binding<Conversation?>,
        pendingMessageRoute: Binding<ConversationMessageRoute?> = .constant(nil),
        selectSection: ((Int) -> Void)? = nil,
        onStartChatWithPreset: ((AssistantPreset) -> Void)? = nil
    ) {
        self.selectSection = selectSection
        self.onStartChatWithPreset = onStartChatWithPreset
        self._pendingConversationToOpen = pendingConversationToOpen
        self._pendingMessageRoute = pendingMessageRoute
    }

    @Environment(AppEnvironment.self) var injectedAppEnvironment: AppEnvironment?
    @Environment(WorkspaceNavigation.self) var workspaceNavigation: WorkspaceNavigation?
    @Environment(\.modelContext) var modelContext
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.scenePhase) var scenePhase
    @Query(sort: \Conversation.updatedAt, order: .reverse) var conversations: [Conversation]
    @Query(sort: \ProviderConfig.sortOrder) var providers: [ProviderConfig]
    @Query(sort: \AssistantPreset.sortOrder) var presets: [AssistantPreset]
    @Query(sort: \BookVolume.importedAt, order: .reverse) var books: [BookVolume]

    @State var splitSelection: Conversation?
    @State var splitSearchRoute: ConversationMessageRoute?
    @State var columnVisibility: NavigationSplitViewVisibility = .all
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
    @State var showGroupSetup = false
    @State var studySetupChat: Conversation?
    @State var showBookmarksHub = false
    @State var showQuickKeySetup = false
    @State var readyModelCount = 0
    @State var bookmarkedConversationIDs: Set<UUID> = []
    @State var postSaveRefreshTask: Task<Void, Never>?
    @State var isBatchSelecting = false
    @AppStorage("iosbox.pad.workspaceExpanded") var padWorkspaceExpanded = true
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
    @State var phoneTab: PhoneWorkspaceTab = .conversation
    enum PhoneDestination: Hashable { case archive, chat }
    @State var phonePath: [PhoneDestination] = []
    @State var phoneComposeEntry: PhoneComposeEntry?
    @State var historySearchPresented = false
    @State var isPhoneKeyboardVisible = false
    @State var preferredPadColumn: NavigationSplitViewColumn = .detail
    @State var settingsDestination: PadSettingsSplitView.Destination = .overview
    @State var localPadSpace: WorkspaceNavigation.PadSpace = .chat
    @State var localCommandPalettePresented = false
    @State var paletteConversation: Conversation?
    @State var preferences = AppPreferences.shared

    var theme: DS.AccentTheme { preferences.accentTheme }

    var usesPhoneWorkspace: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
    }

    var hasPersistentStore: Bool {
        modelContext.container.configurations.contains { !$0.isStoredInMemoryOnly }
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
        case .settings, .friends:
            return .detailOnly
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

    var showsPhoneTabBar: Bool {
        !isPhoneKeyboardVisible && (phoneTab != .conversation || phonePath.last != .chat)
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
            NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $preferredPadColumn) {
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
            guard !usesPhoneWorkspace, containerWidth > 0, activePadSpace == .chat else { return }
            columnVisibility = preferredColumnVisibility(
                for: containerWidth,
                space: activePadSpace,
                readingVolumeID: bookID
            )
        }
        .onChange(of: splitSelection) { _, selected in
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
                createNewConversation(arenaMode: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueToggleSidebar)) { _ in
            guard !usesPhoneWorkspace,
                  !AppLockController.shared.effectiveIsLocked(),
                  isActiveCommandScene else { return }
            withAnimation(.snappy(duration: 0.22)) {
                if columnVisibility == .detailOnly {
                    preferredPadColumn = .sidebar
                    columnVisibility = .all
                } else {
                    columnVisibility = .detailOnly
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueFocusGlobalSearch)) { _ in
            guard !usesPhoneWorkspace,
                  !AppLockController.shared.effectiveIsLocked(),
                  isActiveCommandScene else { return }
            preferredPadColumn = .sidebar
            columnVisibility = .all
            historySearchPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueSelectAdjacentConversation)) { notification in
            guard !usesPhoneWorkspace,
                  !AppLockController.shared.effectiveIsLocked(),
                  isActiveCommandScene,
                  let delta = notification.object as? Int else { return }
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
                landingDraft = conversations.first {
                    Conversation.isDefaultTitle($0.title) && $0.messageCount == 0 && !$0.isArenaMode &&
                    !$0.isGroupMode && $0.activeBookFriend == nil && $0.assistanceSettings.knowledgeVolumeIDs.isEmpty
                } ?? newDraft(arenaMode: false)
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
            WebDAVAutoSyncCoordinator.shared.markLocalDataChanged()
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
        .onChange(of: preferences.defaultAssistantID) { refreshUntouchedLanding() }
        .onChange(of: SystemIntegration.fingerprint(providers)) { updateReadiness(); refreshUntouchedLanding() }
        .onReceive(NotificationCenter.default.publisher(for: .init("IOSBoxCredentialsChanged"))) { _ in updateReadiness() }
    }

    var body: some View {
        baseWorkspaceView
        .sheet(item: $studySetupChat) { draft in
            StudyCheckpointEditor(chat: draft, original: nil) { entry in
                let chat = try entry.start(in: modelContext) { draft }
                openConversation(chat)
            }
        }
        .sheet(isPresented: $showGroupSetup) {
            GroupCreationFlow(providers: providers, presets: presets) { created in
                openConversation(created)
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
        }) {
            PadCommandPaletteSheet(
                conversations: conversations,
                books: books,
                presets: presets,
                onSelectSpace: { space in
                    selectPadSpace(space)
                },
                onSelectConversation: { conv in
                    paletteConversation = conv
                },
                onOpenBook: { book in
                    openBookFromPalette(book)
                },
                onSelectPreset: { preset in
                    startChatFromWorkshopPreset(preset)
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
                    createNewConversation(arenaMode: false)
                },
                onCreateArenaChat: {
                    activePadSpace = .chat
                    createNewConversation(arenaMode: true)
                },
                onToggleInspector: {
                    activePadSpace = .chat
                    NotificationCenter.default.post(name: .fugueToggleInspector, object: nil)
                },
                onToggleSidebar: {
                    NotificationCenter.default.post(name: .fugueToggleSidebar, object: nil)
                }
            )
            .tint(theme.tintColor)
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
            BookSearchHitReaderSheet(hit: hit) { citation, existing in
                let chat = existing ?? newDraft(arenaMode: false)
                let draft = ChatDraftStore.shared.state(for: chat.id)
                if existing == nil {
                    do {
                        try draft.addReadingCitation(citation)
                        modelContext.insert(chat)
                        try modelContext.save()
                    } catch {
                        if chat.modelContext != nil { modelContext.delete(chat) }
                        try? ChatDraftStore.shared.remove(chat.id)
                        throw error
                    }
                } else { try draft.addReadingCitation(citation) }
                pendingSearchHitRoute = (chat, usesPhoneWorkspace)
                selectedBookSearchHit = nil
            }
        }
        .overlay(alignment: .bottom) {
            if !usesPhoneWorkspace {
                VStack(spacing: DS.Spacing.xs) {
                    if let undo = deletionUndo {
                        HStack(spacing: DS.Spacing.md) {
                            Text("已删除 \(undo.snapshots.count) 段对话")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Spacer(minLength: DS.Spacing.sm)
                            Button("撤销删除") {
                                do {
                                    try undo.restore(in: modelContext, drafts: .shared, summaries: .shared)
                                    deletionUndo = nil
                                } catch { deletionError = error.localizedDescription }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.readableText)
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                            .accessibilityIdentifier("history.undoDeletion")
                        }
                        .padding(.horizontal, DS.Spacing.lg)
                        .padding(.vertical, DS.Spacing.md)
                        .frame(maxWidth: 420)
                        .dsFloatingIsland(cornerRadius: DS.Radius.pill)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .task(id: undo.id) {
                            try? await Task.sleep(for: .seconds(15))
                            if !Task.isCancelled, deletionUndo?.id == undo.id { deletionUndo = nil }
                        }
                    }
                    if let error = SystemIntegration.shared.error {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(DS.StatusText.warning)
                            .padding(.horizontal, DS.Spacing.md)
                            .padding(.vertical, DS.Spacing.xs)
                            .background(.regularMaterial, in: Capsule())
                    }
                }
                .padding(.horizontal, DS.Spacing.lg)
                .padding(.bottom, DS.Spacing.lg)
                .animation(.snappy(duration: 0.22), value: deletionUndo?.id)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if usesPhoneWorkspace {
                if let undo = deletionUndo {
                    HStack {
                        Text("已删除 \(undo.snapshots.count) 段对话")
                        Spacer()
                        Button("撤销删除") {
                            do {
                                try undo.restore(in: modelContext, drafts: .shared, summaries: .shared)
                                deletionUndo = nil
                            } catch { deletionError = error.localizedDescription }
                        }
                        .accessibilityIdentifier("history.undoDeletion")
                    }
                    .padding()
                    .background(.regularMaterial)
                    .task(id: undo.id) {
                        try? await Task.sleep(for: .seconds(15))
                        if !Task.isCancelled, deletionUndo?.id == undo.id { deletionUndo = nil }
                    }
                }
                if let error = SystemIntegration.shared.error {
                    Text(error).font(.caption).foregroundStyle(DS.StatusText.warning).padding(8)
                }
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

    var toggleDrawer: (() -> Void)? {
        guard !usesPhoneWorkspace, horizontalSizeClass == .compact else { return nil }
        return {
            preferredPadColumn = .sidebar
            columnVisibility = .all
        }
    }

    func restoreSceneConversationIfNeeded() {
        guard !didRestoreSceneConversation else { return }
        didRestoreSceneConversation = true
        guard !usesPhoneWorkspace else { return }
        if !hasPersistentStore {
            if splitSelection == nil && pendingConversationToOpen == nil {
                sceneConversationIDRaw = ""
            }
            return
        }
        guard splitSelection == nil,
              pendingConversationToOpen == nil,
              pendingMessageRoute == nil,
              SystemEntryRouter.shared.conversationID == nil,
              SystemEntryRouter.shared.pendingQuickAction == nil,
              let restoredID = UUID(uuidString: sceneConversationIDRaw) else {
            return
        }
        if let match = conversations.first(where: { $0.id == restoredID }) {
            splitSelection = match
        } else {
            let descriptor = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == restoredID })
            if let fetched = try? modelContext.fetch(descriptor).first {
                splitSelection = fetched
            } else {
                sceneConversationIDRaw = ""
            }
        }
    }

    func closeDrawerAnimated() {
        workspaceNavigation?.isDrawerPresented = false
    }

    func syncWorkspaceWindowRegistration(markActive: Bool) {
        guard !usesPhoneWorkspace, let nav = workspaceNavigation else { return }
        let activeChat = splitSearchRoute?.conversation ?? splitSelection
        let windowTitle: String
        let windowSubtitle: String?
        switch activePadSpace {
        case .chat:
            if let activeChat, !activeChat.isDeleted {
                let raw = activeChat.title.trimmingCharacters(in: .whitespacesAndNewlines)
                windowTitle = raw.isEmpty ? String(localized: "新对话") : raw
                windowSubtitle = nil
            } else {
                windowTitle = String(localized: "夜奔")
                windowSubtitle = nil
            }
        case .bookshelf:
            windowTitle = String(localized: "书架")
            windowSubtitle = nil
        case .friends:
            windowTitle = String(localized: "好友")
            windowSubtitle = nil
        case .workshop:
            windowTitle = String(localized: "工作台")
            windowSubtitle = nil
        case .settings:
            windowTitle = String(localized: "设置")
            windowSubtitle = nil
        case .usage:
            windowTitle = String(localized: "用量与测速")
            windowSubtitle = nil
        }

        let convID = activePadSpace == .chat ? activeChat?.id : nil
        let boundVolumes = activePadSpace == .chat
            ? Set(activeChat?.assistanceSettings.knowledgeVolumeIDs ?? [])
            : Set<UUID>()

        SceneWindowCoordinator.shared.registerOrUpdate(
            sceneKey: nav.sceneKey,
            windowScene: nav.windowScene,
            role: .workspace,
            activeConversationID: convID,
            activeBookVolumeID: activePadSpace == .chat ? activeChat?.readingVolumeID : nil,
            boundKnowledgeVolumeIDs: boundVolumes,
            padSpace: activePadSpace,
            title: windowTitle,
            subtitle: windowSubtitle,
            markActive: markActive
        )
    }

    func openBookFromPalette(_ book: BookVolume) {
        do {
            let target = preferences.initialTarget(from: ProviderConfig.readyTargets(in: providers))
            let chat = try BookLibrary.companion(for: book, newDiscussion: false, target: target, in: modelContext)
            if let nav = workspaceNavigation {
                nav.openOriginalForChatID = chat.id
            } else {
                SystemEntryRouter.shared.openOriginalForChatID = chat.id
            }
            openConversation(chat)
        } catch {
            deletionError = error.localizedDescription
        }
    }

    func openSearchConversation(_ chat: Conversation) {
        if !usesPhoneWorkspace && ChatDraftStore.shared.previews[chat.id]?.summary != nil {
            workspaceNavigation?.draftToFocus = chat.id
        }
        openConversation(chat)
    }

    func openConversation(_ conv: Conversation) {
        splitSearchRoute = nil
        splitSelection = conv
        if !usesPhoneWorkspace, conv.modelContext != nil, !conv.isDeleted {
            sceneConversationIDRaw = conv.id.uuidString
        }
        presentSelectedChat()
    }

    func openSearchRoute(_ route: ConversationMessageRoute) {
        splitSelection = route.conversation
        splitSearchRoute = route
        if !usesPhoneWorkspace, route.conversation.modelContext != nil, !route.conversation.isDeleted {
            sceneConversationIDRaw = route.conversation.id.uuidString
        }
        presentSelectedChat()
    }

    func presentSelectedChat() {
        preferredPadColumn = .detail
        if usesPhoneWorkspace {
            phoneComposeEntry = nil
            selectPhoneTab(.conversation)
            if phonePath.last != .chat { phonePath.append(.chat) }
        } else {
            if let workspaceNavigation {
                workspaceNavigation.openChat()
            } else {
                localPadSpace = .chat
            }
            if containerWidth > 0 {
                let target = preferredColumnVisibility(
                    for: containerWidth,
                    space: .chat,
                    readingVolumeID: activeReadingVolumeID
                )
                if target == .detailOnly {
                    columnVisibility = .detailOnly
                }
            }
        }
    }

    func deleteConversations(_ selected: [Conversation], allowUndo: Bool) {
        let ids = Set(selected.map(\.id))
        Task { @MainActor in
            for id in ids { await chatRuntime.stopAndWait(for: id) }
            do {
                try modelContext.save()
                let remaining = try modelContext.fetch(FetchDescriptor<Conversation>())
                let targets = remaining.filter { ids.contains($0.id) }
                guard !targets.isEmpty else { return }
                let undo = allowUndo ? try ConversationDeletionUndo(chats: targets, drafts: .shared, summaries: .shared) : nil
                let removed = targets.map(\.id)
                let removesSelection = splitSelection.map { ids.contains($0.id) } == true
                let replacement = removesSelection ? remaining.first { !ids.contains($0.id) } : nil
                let removesSearch = splitSearchRoute.map { ids.contains($0.conversation.id) } == true
                let removesDraft = landingDraft.map { ids.contains($0.id) } == true
                try PendingConversationDeletion.delete(targets, in: modelContext)
                if removesSelection { splitSelection = replacement }
                if removesSearch { splitSearchRoute = nil }
                if removesDraft { landingDraft = newDraft(arenaMode: false) }
                deletionUndo = undo
                WebDAVAutoSyncCoordinator.shared.markWorkspaceChanged(in: modelContext)
                WidgetSnapshotService.shared.sync(context: modelContext, forceReload: true)
                for id in removed {
                    SearchIndexer.shared.markConversationRemoved(id)
                    LiveActivityCoordinator.shared.dismissForDeletion(id)
                    RollingContextSummaryStore.shared.remove(for: id)
                    SpotlightIndexService.shared.removeConversation(id: id)
                    do { try ChatDraftStore.shared.remove(id, includingQuarantined: !allowUndo) } catch { deletionError = error.localizedDescription }
                }
                do { try PendingSyncDeletions.flush(in: modelContext.container, to: .shared) }
                catch { deletionError = String(localized: "对话已删除。同步删除记录时会重试。") + "\n" + error.localizedDescription }
            } catch {
                modelContext.rollback()
                deletionError = error.localizedDescription
            }
        }
    }

    func refreshUntouchedLanding() {
        if !usesPhoneWorkspace, let draft = landingDraft, draft.modelContext == nil, draft.messageCount == 0, draft.messages.isEmpty {
            landingDraft = newDraft(arenaMode: false)
        }
    }

    func updateReadiness() {
        readyModelCount = ProviderConfig.readyTargets(in: providers).count
    }

    func newDraft(arenaMode: Bool) -> Conversation {
        preferences.newChat(providers: providers, presets: presets, arena: arenaMode)
    }

    var studyEntry: StudyHomeButton {
        let chat = conversations.first { $0.modeRaw == "study" && !$0.isDeleted }
        return StudyHomeButton(conversation: chat) {
            do {
                if let saved = try StudyCheckpoint.active(in: modelContext) { openConversation(saved) }
                else { studySetupChat = newDraft(arenaMode: false) }
            } catch { deletionError = error.localizedDescription }
        }
    }

    func createNewConversation(arenaMode: Bool) {
        let conv = newDraft(arenaMode: arenaMode)
        modelContext.insert(conv)
        do {
            try modelContext.save()
            openConversation(conv)
        } catch { deletionError = error.localizedDescription }
    }

    private var hasActiveLocalSheet: Bool {
        studySetupChat != nil || showGroupSetup || showQuickKeySetup || showBookmarksHub || batchExportItem != nil || selectedBookSearchHit != nil
    }

    private func dismissLocalSheets(keepingBookmarks: Bool = false) {
        studySetupChat = nil
        showGroupSetup = false
        showQuickKeySetup = false
        batchExportItem = nil
        pendingSearchHitRoute = nil
        selectedBookSearchHit = nil
        if !keepingBookmarks {
            showBookmarksHub = false
        }
    }

    func handleQuickActionIfNeeded() {
        guard isActiveCommandScene,
              let action = SystemEntryRouter.shared.pendingQuickAction else { return }
        SystemEntryRouter.shared.pendingQuickAction = nil

        let hadPresentedModal = workspaceNavigation?.activeModal != nil
            || hasActiveLocalSheet
            || ModalPresentationGate.hasActiveOrDismissingModalInWindow()

        workspaceNavigation?.closeModal()
        closeDrawerAnimated()

        switch action {
        case .newChat:
            dismissLocalSheets()
            let openFreshChat = { @MainActor in
                if usesPhoneWorkspace { startPhoneChat(.writing) }
                else { _ = openOrCreateFreshQuickChat() }
            }
            if hadPresentedModal {
                ModalPresentationGate.performWhenClear(
                    extraCheck: { workspaceNavigation?.activeModal != nil || hasActiveLocalSheet },
                    action: openFreshChat
                )
            } else {
                openFreshChat()
            }
        case .voiceNote:
            dismissLocalSheets()
            if let conv = openOrCreateFreshQuickChat() {
                SystemEntryRouter.shared.pendingChatToolRequest = ChatToolLaunchRequest(conversationID: conv.id, tool: .voiceNote)
            }
        case .scanDocument:
            dismissLocalSheets()
            if let conv = openOrCreateFreshQuickChat() {
                SystemEntryRouter.shared.pendingChatToolRequest = ChatToolLaunchRequest(conversationID: conv.id, tool: .scanDocument)
            }
        case .bookmarks:
            if showBookmarksHub && workspaceNavigation?.activeModal == nil {
                dismissLocalSheets(keepingBookmarks: true)
                return
            }
            dismissLocalSheets()
            ModalPresentationGate.performWhenClear(
                extraCheck: {
                    workspaceNavigation?.activeModal != nil
                        || showGroupSetup
                        || showQuickKeySetup
                        || batchExportItem != nil
                        || selectedBookSearchHit != nil
                }
            ) {
                showBookmarksHub = true
            }
        }
    }

    func openOrCreateFreshQuickChat() -> Conversation? {
        let conv: Conversation
        if !usesPhoneWorkspace, let existing = conversations.first(where: {
            Conversation.isDefaultTitle($0.title) && $0.messageCount == 0 && !$0.isArenaMode &&
            !$0.isGroupMode && $0.activeBookFriend == nil && $0.assistanceSettings.knowledgeVolumeIDs.isEmpty
        }) {
            conv = existing
        } else {
            let fresh = newDraft(arenaMode: false)
            modelContext.insert(fresh)
            do {
                try modelContext.save()
            } catch {
                deletionError = error.localizedDescription
                return nil
            }
            conv = fresh
        }
        openConversation(conv)
        return conv
    }
}
