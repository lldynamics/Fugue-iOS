import SwiftUI
import SwiftData
import UIKit
import FugueCore
import FuguePersistence

extension Notification.Name {
    static let fugueOpenCommandPalette = Notification.Name("FugueOpenCommandPalette")
    static let fugueToggleInspector = Notification.Name("FugueToggleInspector")
    static let fugueCreateNewChat = Notification.Name("FugueCreateNewChat")
    static let fugueSwitchPadSpace = Notification.Name("FugueSwitchPadSpace")
    static let fugueToggleSidebar = Notification.Name("FugueToggleSidebar")
    static let fugueFocusComposer = Notification.Name("FugueFocusComposer")
    static let fugueFocusGlobalSearch = Notification.Name("FugueFocusGlobalSearch")
    static let fugueFindInConversation = Notification.Name("FugueFindInConversation")
    static let fugueOpenChatSettings = Notification.Name("FugueOpenChatSettings")
    static let fugueOpenModelPicker = Notification.Name("FugueOpenModelPicker")
    static let fugueCopyLastReply = Notification.Name("FugueCopyLastReply")
    static let fugueRegenerateLastReply = Notification.Name("FugueRegenerateLastReply")
    static let fugueStopGeneration = Notification.Name("FugueStopGeneration")
    static let fugueSelectAdjacentConversation = Notification.Name("FugueSelectAdjacentConversation")
}

@MainActor @Observable
final class WorkspaceNavigation {
    nonisolated static let openConversationActivityType = "com.iosbox.openConversation"
    nonisolated static let activityConversationIDKey = "conversationID"
    nonisolated static let activityPadSpaceKey = "padSpace"
    nonisolated static let activityBookVolumeIDKey = "bookVolumeID"

    enum ModalDestination: String, Identifiable {
        case bookshelf, friends
        case settings
        case usage

        var id: String { rawValue }
    }

    enum PadSpace: String, CaseIterable, Hashable, Identifiable {
        case chat
        case bookshelf
        case friends
        case workshop
        case settings
        case usage

        var id: String { rawValue }

        var title: String {
            switch self {
            case .chat: return String(localized: "对话")
            case .bookshelf: return String(localized: "书架")
            case .friends: return String(localized: "好友")
            case .workshop: return String(localized: "资料库")
            case .settings: return String(localized: "设置")
            case .usage: return String(localized: "用量")
            }
        }

        var symbol: String {
            switch self {
            case .chat: return "bubble.left.and.bubble.right"
            case .bookshelf: return "books.vertical"
            case .friends: return "person.2"
            case .workshop: return "square.grid.2x2"
            case .settings: return "gearshape"
            case .usage: return "chart.bar.xaxis"
            }
        }
    }

    let sceneKey = UUID()
    var padSpace: PadSpace = .chat
    var isDrawerPresented = false
    var isCommandPalettePresented = false
    var draftToFocus: UUID?
    var activeModal: ModalDestination?
    var requestedConversationID: UUID?
    var requestedMessageID: UUID?
    var openOriginalForChatID: UUID?
    var focusComposerForChatID: UUID?
    var windowSceneRevision = 0
    @ObservationIgnored weak var windowScene: UIWindowScene?

    func openConversation(
        id: UUID,
        messageID: UUID? = nil,
        openOriginal: Bool = false,
        focusComposer: Bool = false
    ) {
        if openOriginal {
            openOriginalForChatID = id
        }
        if focusComposer {
            focusComposerForChatID = id
        }
        requestedMessageID = messageID
        requestedConversationID = id
        openChat()
    }

    static func makeSceneActivity(
        conversationID: UUID? = nil,
        padSpace: PadSpace? = nil,
        bookVolumeID: UUID? = nil,
        title: String? = nil
    ) -> NSUserActivity {
        let activity = NSUserActivity(activityType: openConversationActivityType)
        if let title, !title.isEmpty {
            activity.title = title
        }
        var info: [AnyHashable: Any] = [:]
        if let conversationID {
            info[activityConversationIDKey] = conversationID.uuidString
            activity.targetContentIdentifier = SceneContentTarget.conversation(conversationID)
        }
        if let padSpace {
            info[activityPadSpaceKey] = padSpace.rawValue
            if activity.targetContentIdentifier == nil {
                activity.targetContentIdentifier = SceneContentTarget.padSpace(padSpace)
            }
        }
        if let bookVolumeID {
            info[activityBookVolumeIDKey] = bookVolumeID.uuidString
            activity.targetContentIdentifier = SceneContentTarget.book(bookVolumeID)
        }
        activity.userInfo = info
        return activity
    }

    static func requestNewWindow(
        conversationID: UUID? = nil,
        padSpace: PadSpace? = nil,
        bookVolumeID: UUID? = nil,
        title: String? = nil
    ) {
        guard UIApplication.shared.supportsMultipleScenes else { return }
        if let bookVolumeID, SceneWindowCoordinator.shared.activateExistingReaderWindow(forBookVolumeID: bookVolumeID) {
            return
        }
        if let conversationID, SceneWindowCoordinator.shared.activateExistingWorkspaceWindow(forConversationID: conversationID) {
            return
        }
        let activity: NSUserActivity? = (conversationID != nil || padSpace != nil || bookVolumeID != nil)
            ? makeSceneActivity(conversationID: conversationID, padSpace: padSpace, bookVolumeID: bookVolumeID, title: title)
            : nil
        UIApplication.shared.requestSceneSessionActivation(
            nil,
            userActivity: activity,
            options: nil,
            errorHandler: nil
        )
    }

    static func isFallbackActiveScene(scenePhase: ScenePhase) -> Bool {
        let allScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard allScenes.count > 1 else { return true }
        return scenePhase == .active
    }

    func isActiveCommandTarget(fallbackScenePhase: ScenePhase) -> Bool {
        let allScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard allScenes.count > 1 else {
            return true
        }
        guard let windowScene else {
            return fallbackScenePhase == .active
        }
        guard windowScene.activationState == .foregroundActive || windowScene.activationState == .foregroundInactive else {
            return false
        }
        if let keyScene = allScenes.first(where: { $0.windows.contains(where: \.isKeyWindow) }) {
            return windowScene === keyScene
        }
        if let primaryActive = allScenes.first(where: { $0.activationState == .foregroundActive }) {
            return windowScene === primaryActive
        }
        return false
    }

    private var usesPadSpaces: Bool {
        UIDevice.current.userInterfaceIdiom != .phone
    }

    func openChat() {
        padSpace = .chat
        isDrawerPresented = false
        activeModal = nil
    }

    private func navigate(pad: PadSpace, phone: ModalDestination) {
        isDrawerPresented = false
        if usesPadSpaces {
            activeModal = nil
            padSpace = pad
        } else {
            activeModal = phone
        }
    }

    func openWorkshop() {
        navigate(pad: .workshop, phone: .bookshelf)
    }

    func openFriends() {
        guard AppPreferences.shared.showsFriendsWorkspace else { openChat(); return }
        navigate(pad: .friends, phone: .friends)
    }

    func openSettings() { navigate(pad: .settings, phone: .settings) }

    func openUsage() { navigate(pad: .usage, phone: .usage) }

    func closeModal() {
        activeModal = nil
        if usesPadSpaces && padSpace != .chat {
            padSpace = .chat
        }
    }

    func openBookshelf() {
        navigate(pad: .bookshelf, phone: .bookshelf)
    }

    func routeLegacySection(_ index: Int) {
        switch index {
        case 1: openWorkshop()
        case 2: openSettings()
        case 3: openUsage()
        default:
            openChat()
        }
    }
}

struct MainTabView: View {
    private struct PendingSceneActivity: Equatable {
        var conversationID: UUID?
        var padSpace: WorkspaceNavigation.PadSpace?
        var bookVolumeID: UUID?
    }

    /// Shown once if the local database had to be rebuilt at launch.
    var startupNotice: String?

    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @SceneStorage("iosbox.scene.padSpace") private var scenePadSpaceRaw: String = WorkspaceNavigation.PadSpace.chat.rawValue
    @SceneStorage("iosbox.scene.detachedBookID") private var sceneDetachedBookIDRaw: String = ""
    @State private var integration = SystemIntegration.shared
    @State private var entryRouter = SystemEntryRouter.shared
    @State private var windowCoordinator = SceneWindowCoordinator.shared
    @State private var preferences = AppPreferences.shared
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @State private var navigation = WorkspaceNavigation()
    @State private var modalSettingsDestination: PadSettingsSplitView.Destination = .overview
    @State private var pendingConversationToOpen: Conversation?
    @State private var pendingMessageRouteToOpen: ConversationMessageRoute?
    @State private var sourceChatMissing = false
    @State private var routedProject: ProjectLocation?
    @State private var showStartupNotice = false
    @State private var hasSyncedSpotlightOnLaunch = false
    @State private var didRestoreScenePadSpace = false
    @State private var didApplySceneActivity = false
    @State private var deferredSceneActivity: PendingSceneActivity?

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom != .phone
    }

    private var canHandlePadCommand: Bool {
        !AppLockController.shared.effectiveIsLocked() && isPad && navigation.isActiveCommandTarget(fallbackScenePhase: scenePhase)
    }

    private var detachedBookID: UUID? {
        guard isPad else { return nil }
        return UUID(uuidString: sceneDetachedBookIDRaw)
    }

    private var rootStageView: some View {
        Group {
            if let detachedBookID {
                DetachedReaderWindowView(payload: ReaderWindowPayload(volumeID: detachedBookID))
            } else {
                ConversationListView(
                    pendingConversationToOpen: $pendingConversationToOpen,
                    pendingMessageRoute: $pendingMessageRouteToOpen,
                    selectSection: { navigation.routeLegacySection($0) }
                )
            }
        }
        .environment(navigation)
        .tint(preferences.accentTheme.tintColor)
        .background {
            WindowSceneObserver { resolved in
                navigation.windowScene = resolved
                navigation.windowSceneRevision &+= 1
            }
            .frame(width: 0, height: 0)
        }
        .background(DS.Surface.canvas.ignoresSafeArea())
        .sheet(item: $navigation.activeModal) { destination in
            Group {
                switch destination {
                case .bookshelf:
                    BookshelfSheet { navigation.closeModal() }
                case .friends:
                    NavigationStack {
                        PhoneFriendsView()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) { Button("完成") { navigation.closeModal() } }
                            }
                    }
                case .settings:
                    if isPad && horizontalSizeClass == .regular {
                        PadSettingsSplitView(
                            selection: $modalSettingsDestination,
                            onClose: { navigation.closeModal() }
                        )
                    } else {
                        ProviderListView(onClose: { navigation.closeModal() })
                    }
                case .usage:
                    RequestLedgerView(onClose: { navigation.closeModal() })
                }
            }
            .environment(navigation)
            .tint(preferences.accentTheme.tintColor)
            .presentationSizing(.page)
        }
        .onChange(of: navigation.activeModal) { _, modal in
            if modal == .settings {
                modalSettingsDestination = .overview
            }
        }
        .onContinueUserActivity(WorkspaceNavigation.openConversationActivityType) { activity in
            handleSceneUserActivity(activity)
        }
    }

    private func handleSceneUserActivity(_ activity: NSUserActivity) {
        let convID = (activity.userInfo?[WorkspaceNavigation.activityConversationIDKey] as? String)
            .flatMap(UUID.init(uuidString:))
        let space = (activity.userInfo?[WorkspaceNavigation.activityPadSpaceKey] as? String)
            .flatMap(WorkspaceNavigation.PadSpace.init(rawValue:))
        let bookID = (activity.userInfo?[WorkspaceNavigation.activityBookVolumeIDKey] as? String)
            .flatMap(UUID.init(uuidString:))
        guard convID != nil || space != nil || bookID != nil else { return }
        let payload = PendingSceneActivity(conversationID: convID, padSpace: space, bookVolumeID: bookID)
        didApplySceneActivity = true
        let locked = AppLockController.shared.evaluatePendingLockIfNeeded() || AppLockController.shared.effectiveIsLocked()
        SystemEntryRouter.shared.setLocked(locked)
        if locked {
            deferredSceneActivity = payload
            return
        }
        applySceneActivity(payload)
    }

    var body: some View {
        rootStageView
        .onChange(of: navigation.padSpace) { _, newSpace in
            if isPad { scenePadSpaceRaw = newSpace.rawValue }
        }
        .onChange(of: navigation.requestedConversationID) { _, _ in
            openLocalRequestedConversation()
        }
        .onChange(of: windowCoordinator.pendingQuoteDispatches[navigation.sceneKey]) { _, dispatch in
            guard let dispatch else { return }
            windowCoordinator.consumeQuoteDispatch(for: navigation.sceneKey, matching: dispatch.id)
            navigation.openConversation(id: dispatch.conversationID, openOriginal: false, focusComposer: true)
        }
        .onDisappear {
            windowCoordinator.unregister(sceneKey: navigation.sceneKey)
        }
        .onChange(of: preferences.showsUsageTab) { _, shows in
            if !shows && navigation.activeModal == .usage { navigation.activeModal = .settings }
            if !shows && navigation.padSpace == .usage { navigation.padSpace = .settings }
        }
        .onChange(of: preferences.showsFriendsWorkspace) { _, shows in
            if !shows && navigation.padSpace == .friends { navigation.padSpace = .chat }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueSwitchPadSpace)) { notification in
            guard canHandlePadCommand,
                  let raw = notification.object as? String,
                  let space = WorkspaceNavigation.PadSpace(rawValue: raw) else { return }
            applyPadSpace(space)
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueOpenCommandPalette)) { _ in
            guard canHandlePadCommand else { return }
            navigation.isCommandPalettePresented.toggle()
        }
        .onAppear {
            restoreScenePadSpaceIfNeeded()
            guard hasPersistentStore else { return }
            DataSeeder.seedIfNeeded(context: modelContext)
            if !AppLockController.shared.effectiveIsLocked() {
                refreshSystemEntries()
            }
            if activeStartupNotice != nil {
                showStartupNotice = true
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !AppLockController.shared.effectiveIsLocked() {
                refreshSystemEntries()
            }
        }
        .onChange(of: AppLockController.shared.isLocked) { wasLocked, isLocked in
            if wasLocked && !isLocked {
                refreshSystemEntries()
                if let pending = deferredSceneActivity {
                    applySceneActivity(pending)
                }
            }
        }
        .onChange(of: SystemIntegration.fingerprint(providers)) { _, _ in
            refreshIntegrationIfUnlocked()
        }
        .onReceive(NotificationCenter.default.publisher(for: .iosBoxCredentialsChanged).receive(on: DispatchQueue.main)) { _ in
            refreshIntegrationIfUnlocked()
        }
        .onChange(of: entryRouter.conversationID) { _, _ in openRoutedConversation() }
        .task(id: scenePhase == .active && !AppLockController.shared.isLocked && navigation.activeModal == nil
              && routedProject == nil ? entryRouter.projectLocation : nil) {
            guard let location = entryRouter.projectLocation, scenePhase == .active,
                  !AppLockController.shared.isLocked, navigation.activeModal == nil, routedProject == nil,
                  navigation.isActiveCommandTarget(fallbackScenePhase: scenePhase) else { return }
            // A reminder may arrive while a document or draft is open. Leave that
            // sheet intact and consume the request only when this window is free.
            for attempt in 0...16 {
                guard navigation.windowScene?.windows.contains(where: {
                    !$0.isHidden && $0.rootViewController?.presentedViewController != nil
                }) == true else { break }
                guard attempt < 16 else { return } // Keep the route pending for the next activation.
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            guard !Task.isCancelled, !AppLockController.shared.effectiveIsLocked(),
                  entryRouter.projectLocation == location else { return }
            entryRouter.projectLocation = nil
            routedProject = location
        }
        .sheet(item: $routedProject) { destination in
            ProjectWorkspace(initialLocation: destination, openMessage: { route in
                routedProject = nil
                presentConversation(route.conversation, messageID: route.messageID)
            }, open: { chat in
                routedProject = nil
                presentConversation(chat)
            })
        }
        .onChange(of: entryRouter.pendingQuickAction, initial: true) { _, action in
            if action != nil, navigation.isActiveCommandTarget(fallbackScenePhase: scenePhase) {
                navigation.openChat()
            }
        }
        .alert(item: Binding(
            get: { navigation.isActiveCommandTarget(fallbackScenePhase: scenePhase) ? entryRouter.externalQuickActionForConfirmation : nil },
            set: { entryRouter.externalQuickActionForConfirmation = $0 }
        )) { action in
            Alert(title: Text(action.title), message: Text("外部链接请求运行此快捷操作。"),
                  primaryButton: .default(Text("继续")) {
                      guard !entryRouter.isLocked, !AppLockController.shared.effectiveIsLocked(),
                            navigation.isActiveCommandTarget(fallbackScenePhase: scenePhase) else { return }
                      entryRouter.pendingQuickAction = action
                  }, secondaryButton: .cancel())
        }
        .alert("这台设备上找不到对应的原文", isPresented: $sourceChatMissing) {
            Button("好", role: .cancel) {}
        }
        .alert("本地存储提示", isPresented: $showStartupNotice) {
            Button("知道了", role: .cancel) {
                PersistenceController.acknowledgePendingRebuildNotice()
            }
        } message: {
            Text(activeStartupNotice ?? "")
        }
    }

    private var activeStartupNotice: String? {
        startupNotice ?? PersistenceController.pendingRebuildNotice()
    }

    // An in-memory scene must not consume pending receipts or publish its temporary records to Spotlight.
    private var hasPersistentStore: Bool {
        modelContext.container.configurations.contains { !$0.isStoredInMemoryOnly }
    }

    private func applyPadSpace(_ space: WorkspaceNavigation.PadSpace) {
        switch space {
        case .chat: navigation.openChat()
        case .bookshelf: navigation.openBookshelf()
        case .friends: navigation.openFriends()
        case .workshop: navigation.openWorkshop()
        case .settings: navigation.openSettings()
        case .usage:
            if preferences.showsUsageTab { navigation.openUsage() } else { navigation.openSettings() }
        }
    }

    private func refreshIntegrationIfUnlocked() {
        if hasPersistentStore && !AppLockController.shared.effectiveIsLocked() {
            integration.refresh(context: modelContext)
        }
    }

    private func fetchConversation(id: UUID) -> Conversation? {
        var descriptor = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    private func presentConversation(_ conversation: Conversation, messageID: UUID? = nil, syncPadSpaceStorage: Bool = false) {
        sceneDetachedBookIDRaw = ""
        navigation.openChat()
        if syncPadSpaceStorage {
            scenePadSpaceRaw = navigation.padSpace.rawValue
        }
        if let messageID {
            pendingMessageRouteToOpen = ConversationMessageRoute(conversation: conversation, messageID: messageID, requestID: UUID())
        } else {
            if syncPadSpaceStorage { pendingMessageRouteToOpen = nil }
            pendingConversationToOpen = conversation
        }
    }

    private func restoreScenePadSpaceIfNeeded() {
        guard !didRestoreScenePadSpace else { return }
        didRestoreScenePadSpace = true
        guard isPad else { return }
        if !hasPersistentStore {
            if !didApplySceneActivity {
                scenePadSpaceRaw = navigation.padSpace.rawValue
            }
            return
        }
        guard !didApplySceneActivity,
              entryRouter.conversationID == nil,
              entryRouter.pendingQuickAction == nil,
              pendingConversationToOpen == nil,
              let restored = WorkspaceNavigation.PadSpace(rawValue: scenePadSpaceRaw) else {
            return
        }
        applyPadSpace(restored)
    }

    private func applySceneActivity(_ payload: PendingSceneActivity) {
        guard !AppLockController.shared.effectiveIsLocked() else {
            deferredSceneActivity = payload
            return
        }
        deferredSceneActivity = nil
        if let bookID = payload.bookVolumeID {
            if isPad {
                sceneDetachedBookIDRaw = bookID.uuidString
                return
            }
            let descriptor = FetchDescriptor<BookVolume>(predicate: #Predicate { $0.id == bookID })
            if let book = try? modelContext.fetch(descriptor).first {
                let target = preferences.initialTarget(from: ProviderConfig.readyTargets(in: providers))
                if let chat = try? BookLibrary.companion(for: book, newDiscussion: false, target: target, in: modelContext) {
                    navigation.openOriginalForChatID = chat.id
                    presentConversation(chat, syncPadSpaceStorage: true)
                    return
                }
            }
        }
        if let convID = payload.conversationID {
            sceneDetachedBookIDRaw = ""
            if let conversation = fetchConversation(id: convID) {
                presentConversation(conversation, syncPadSpaceStorage: true)
                return
            }
        }
        if let space = payload.padSpace {
            sceneDetachedBookIDRaw = ""
            applyPadSpace(space)
            scenePadSpaceRaw = navigation.padSpace.rawValue
        }
    }

    private func openLocalRequestedConversation() {
        guard let id = navigation.requestedConversationID else { return }
        let targetMsgID = navigation.requestedMessageID
        navigation.requestedConversationID = nil
        navigation.requestedMessageID = nil
        if let conversation = fetchConversation(id: id) {
            presentConversation(conversation, messageID: targetMsgID)
        }
    }

    private func refreshSystemEntries() {
        guard !AppLockController.shared.effectiveIsLocked() else { return }
        if navigation.isActiveCommandTarget(fallbackScenePhase: scenePhase) {
            entryRouter.drainPendingInbox()
            if entryRouter.pendingQuickAction != nil {
                sceneDetachedBookIDRaw = ""
                navigation.openChat()
            }
        }
        guard hasPersistentStore else { return }
        integration.refresh(context: modelContext)
        do {
            if let store = try? SystemEntryStore() { try ExternalReceiptImporter.drain(store, context: modelContext) }
        } catch { integration.error = error.localizedDescription }
        if !hasSyncedSpotlightOnLaunch || SpotlightIndexService.shared.needsLegacyPreviewPurge || SpotlightIndexService.shared.hasPendingCleanup {
            hasSyncedSpotlightOnLaunch = true
            SpotlightIndexService.shared.syncRecentConversations(in: modelContext)
        }
        WidgetSnapshotService.shared.sync(context: modelContext)
        openRoutedConversation()
    }

    private func openRoutedConversation() {
        guard !AppLockController.shared.effectiveIsLocked(),
              navigation.isActiveCommandTarget(fallbackScenePhase: scenePhase),
              let id = entryRouter.conversationID else { return }
        let targetMsgID = entryRouter.messageID
        if let conversation = fetchConversation(id: id) {
            presentConversation(conversation, messageID: targetMsgID)
            entryRouter.conversationID = nil
            entryRouter.messageID = nil
        } else if hasPersistentStore {
            if targetMsgID != nil { sourceChatMissing = true }
            entryRouter.conversationID = nil
            entryRouter.messageID = nil
        }
    }
}
