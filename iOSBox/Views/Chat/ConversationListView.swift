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
    @State var showBookmarksHub = false
    @State var showQuickKeySetup = false
    @State var readyModelCount = 0
    @State var usageSummaryRevision = 0
    @State var bookmarkedConversationIDs: Set<UUID> = []
    @State var postSaveRefreshTask: Task<Void, Never>?
    @State var isBatchSelecting = false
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
    @State var hasAppliedInitialPadVisibility = false
    @State var localPadSpace: WorkspaceNavigation.PadSpace = .chat
    @State var localCommandPalettePresented = false
    @State var preferences = AppPreferences.shared

    var theme: DS.AccentTheme { preferences.accentTheme }

    var usesPhoneWorkspace: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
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

    var monthlySpendSummary: String? {
        _ = usageSummaryRevision
        let snapshot = UsageSummaryStore.shared.currentSnapshot()
        guard let overview = RequestLedger.summaryOverviewText(from: snapshot) else { return nil }
        return String(localized: "本月 \(overview)")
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
            usageSummaryRevision &+= 1
            guard ChatEngine.shared.activeConversationIDs.isEmpty else { return }
            let count = refreshBookmarkedIndex()
            WidgetSnapshotService.shared.sync(context: modelContext, bookmarkedCount: count)
            if !searchQuery.text.isEmpty { searchRevision += 1 }
        }
    }

    private var baseWorkspaceView: some View {
        Group {
            if usesPhoneWorkspace {
                phoneWorkspace
            } else {
                GeometryReader { proxy in
                    NavigationSplitView(columnVisibility: $columnVisibility) {
                        padSidebarColumn
                            .navigationSplitViewColumnWidth(min: 256, ideal: 296, max: 350)
                    } detail: {
                        padDetailColumn
                    }
                    .navigationSplitViewStyle(.balanced)
                    .onAppear {
                        if !hasAppliedInitialPadVisibility {
                            hasAppliedInitialPadVisibility = true
                            columnVisibility = proxy.size.width >= 900 ? .all : .detailOnly
                        }
                    }
                }
            }
        }
        .background(DS.Surface.canvas.ignoresSafeArea())
        .onChange(of: splitSearchRoute?.conversation.readingVolumeID ?? splitSelection?.readingVolumeID) { _, bookID in
            if bookID != nil && !usesPhoneWorkspace {
                columnVisibility = .detailOnly
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueCreateNewChat)) { _ in
            if usesPhoneWorkspace {
                startPhoneChat(.writing)
            } else {
                activePadSpace = .chat
                createNewConversation(arenaMode: false)
            }
        }
        .task {
            if !UsageSummaryStore.shared.currentSnapshot().isBootstrapped {
                await RequestLedger.bootstrapUsageSummaryIfNeeded(in: modelContext.container)
                usageSummaryRevision &+= 1
            }
        }
        .onAppear {
            updateReadiness()
            refreshBookmarkedIndex()
            if !usesPhoneWorkspace && landingDraft == nil {
                landingDraft = conversations.first {
                    Conversation.isDefaultTitle($0.title) && $0.messageCount == 0 && !$0.isArenaMode &&
                    !$0.isGroupMode && $0.activeBookFriend == nil && $0.assistanceSettings.knowledgeVolumeIDs.isEmpty
                } ?? newDraft(arenaMode: false)
            }
            handleQuickActionIfNeeded()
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
            usageSummaryRevision &+= 1
            if ChatEngine.shared.activeConversationIDs.isEmpty {
                schedulePostSaveRefresh()
            }
        }
        .onChange(of: ChatEngine.shared.activeConversationIDs.isEmpty) { _, isIdle in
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
        .sheet(isPresented: $showGroupSetup) {
            GroupCreationFlow(providers: providers, presets: presets) { created in
                openConversation(created)
            }
        }
        .sheet(isPresented: $showQuickKeySetup) {
            QuickKeySetupSheet()
        }
        .sheet(isPresented: commandPaletteBinding) {
            PadCommandPaletteSheet(
                conversations: conversations,
                books: books,
                onSelectSpace: { space in
                    selectPadSpace(space)
                },
                onSelectConversation: { conv in
                    openConversation(conv)
                },
                onOpenBook: { book in
                    openBookFromPalette(book)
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
        .safeAreaInset(edge: .bottom) {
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
        .onChange(of: pendingConversationToOpen) { _, newValue in
            if let conv = newValue {
                openConversation(conv)
                pendingConversationToOpen = nil
            }
        }
        .onChange(of: pendingMessageRoute) { _, route in
            if let route {
                openSearchRoute(route)
                pendingMessageRoute = nil
            }
        }
    }

    var toggleDrawer: (() -> Void)? { nil }

    func closeDrawerAnimated() {
        workspaceNavigation?.isDrawerPresented = false
    }

    func openBookFromPalette(_ book: BookVolume) {
        do {
            let target = preferences.initialTarget(from: ProviderConfig.readyTargets(in: providers))
            let chat = try BookLibrary.companion(for: book, newDiscussion: false, target: target, in: modelContext)
            SystemEntryRouter.shared.openOriginalForChatID = chat.id
            openConversation(chat)
        } catch {
            deletionError = error.localizedDescription
        }
    }

    func openConversation(_ conv: Conversation) {
        splitSearchRoute = nil
        splitSelection = conv
        presentSelectedChat()
    }

    func openSearchRoute(_ route: ConversationMessageRoute) {
        splitSelection = route.conversation
        splitSearchRoute = route
        presentSelectedChat()
    }

    func presentSelectedChat() {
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
        }
    }

    func deleteConversations(_ selected: [Conversation], allowUndo: Bool) {
        let ids = Set(selected.map(\.id))
        Task { @MainActor in
            for id in ids { await ChatEngine.shared.stopGenerationAndWait(for: id) }
            do {
                try modelContext.save()
                let remaining = try modelContext.fetch(FetchDescriptor<Conversation>())
                let targets = remaining.filter { ids.contains($0.id) }
                guard !targets.isEmpty else { return }
                let undo = allowUndo ? try ConversationDeletionUndo(chats: targets, drafts: .shared, summaries: .shared) : nil
                if let current = splitSelection, ids.contains(current.id) {
                    splitSelection = remaining.first { !ids.contains($0.id) }
                }
                if let id = splitSearchRoute?.conversation.id, ids.contains(id) { splitSearchRoute = nil }
                if let id = landingDraft?.id, ids.contains(id) { landingDraft = newDraft(arenaMode: false) }
                let removed = targets.map(\.id)
                try modelContext.transaction {
                    for chat in targets { modelContext.delete(chat) }
                    try modelContext.save()
                }
                deletionUndo = undo
                if !modelContext.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
                    SyncTombstoneStore.shared.recordDeletions(kind: .conversation, ids: removed)
                }
                WebDAVAutoSyncCoordinator.shared.markWorkspaceChanged(in: modelContext)
                WidgetSnapshotService.shared.sync(context: modelContext, forceReload: true)
                for id in removed {
                    SearchIndexer.shared.markConversationRemoved(id)
                    LiveActivityCoordinator.shared.dismissForDeletion(id)
                    RollingContextSummaryStore.shared.remove(for: id)
                    SpotlightIndexService.shared.removeConversation(id: id)
                    do { try ChatDraftStore.shared.remove(id, includingQuarantined: !allowUndo) } catch { deletionError = error.localizedDescription }
                }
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

    func createNewConversation(arenaMode: Bool) {
        let conv = newDraft(arenaMode: arenaMode)
        modelContext.insert(conv)
        do {
            try modelContext.save()
            openConversation(conv)
        } catch { deletionError = error.localizedDescription }
    }

    private var hasActiveLocalSheet: Bool {
        showGroupSetup || showQuickKeySetup || showBookmarksHub || batchExportItem != nil || selectedBookSearchHit != nil
    }

    private func dismissLocalSheets(keepingBookmarks: Bool = false) {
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
        guard let action = SystemEntryRouter.shared.pendingQuickAction else { return }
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
