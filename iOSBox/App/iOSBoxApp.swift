import CoreSpotlight
import SwiftUI
import SwiftData
import UIKit
import FugueCore
import FugueExtensionShared

@MainActor
@Observable
final class MultiSceneLockShieldCoordinator {
    static let shared = MultiSceneLockShieldCoordinator()

    @ObservationIgnored private var sceneWindows: [ObjectIdentifier: UIWindow] = [:]
    @ObservationIgnored private var resigningScenes = Set<ObjectIdentifier>()
    private(set) var mountedWindowCount = 0
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private weak var activeController: AppLockController?

    private init() {
        observeScene(UIScene.willConnectNotification) { [weak self] scene in
            self?.syncWindow(for: scene)
        }
        observeScene(UIScene.willDeactivateNotification) { [weak self] scene in
            self?.resigningScenes.insert(ObjectIdentifier(scene))
            self?.syncWindow(for: scene)
        }
        observeScene(UIScene.didActivateNotification) { [weak self] scene in
            self?.resigningScenes.remove(ObjectIdentifier(scene))
            self?.syncWindow(for: scene)
        }
        observeScene(UIScene.didDisconnectNotification) { [weak self] scene in
            self?.removeWindow(for: scene)
        }
    }

    private func observeScene(_ name: Notification.Name, action: @escaping @MainActor (UIWindowScene) -> Void) {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { notification in
            guard let windowScene = notification.object as? UIWindowScene else { return }
            MainActor.assumeIsolated { action(windowScene) }
        }
    }

    private func refreshMountedCount() {
        mountedWindowCount = sceneWindows.values.filter { !$0.isHidden }.count
    }

    @discardableResult
    func update(visible: Bool, controller: AppLockController) -> Bool {
        isVisible = visible
        activeController = controller

        let connectedWindowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let validSceneIDs = Set(connectedWindowScenes.map(ObjectIdentifier.init))
        resigningScenes.formIntersection(validSceneIDs)
        for staleID in sceneWindows.keys where !validSceneIDs.contains(staleID) {
            if let old = sceneWindows.removeValue(forKey: staleID) {
                old.isHidden = true
                old.rootViewController = nil
            }
        }

        for scene in connectedWindowScenes {
            syncWindow(for: scene)
        }
        refreshMountedCount()
        return mountedWindowCount > 0
    }

    private func syncWindow(for scene: UIWindowScene) {
        let key = ObjectIdentifier(scene)
        let sceneIsInactive = resigningScenes.contains(key) || scene.activationState != .foregroundActive
        let shouldBlurInactive = (AppPreferences.shared.appLockEnabled || AppPreferences.shared.privacyBlurOnBackground) && sceneIsInactive
        if (isVisible || shouldBlurInactive), let controller = activeController {
            let overlay: UIWindow
            if let existing = sceneWindows[key], existing.windowScene === scene {
                overlay = existing
                if let hosting = overlay.rootViewController as? UIHostingController<AppLockOverlayView> {
                    hosting.rootView = AppLockOverlayView(controller: controller)
                }
            } else {
                let hosting = UIHostingController(rootView: AppLockOverlayView(controller: controller))
                hosting.view.backgroundColor = .clear
                let created = UIWindow(windowScene: scene)
                created.rootViewController = hosting
                created.windowLevel = .alert + 5
                created.backgroundColor = .clear
                sceneWindows[key] = created
                overlay = created
            }
            overlay.accessibilityViewIsModal = true
            setSiblingWindowsHidden(true, excluding: overlay, in: scene)
            overlay.isHidden = false
            if !sceneIsInactive {
                overlay.makeKeyAndVisible()
            }
        } else if let existing = sceneWindows[key] {
            setSiblingWindowsHidden(false, excluding: existing, in: scene)
            let wasKey = existing.isKeyWindow
            existing.isHidden = true
            if wasKey {
                existing.resignKey()
                scene.windows.first(where: { $0 !== existing && !$0.isHidden })?.makeKey()
            }
        }
        refreshMountedCount()
    }

    private func setSiblingWindowsHidden(_ hidden: Bool, excluding overlay: UIWindow, in scene: UIWindowScene) {
        for win in scene.windows where win !== overlay {
            win.accessibilityElementsHidden = hidden
        }
    }

    private func removeWindow(for scene: UIWindowScene) {
        let key = ObjectIdentifier(scene)
        resigningScenes.remove(key)
        if let existing = sceneWindows.removeValue(forKey: key) {
            setSiblingWindowsHidden(false, excluding: existing, in: scene)
            existing.isHidden = true
            existing.rootViewController = nil
        }
        refreshMountedCount()
    }
}

@main
struct iOSBoxApp: App {
    @UIApplicationDelegateAdaptor(QuickActionAppDelegate.self) private var quickActionDelegate
    @Environment(\.scenePhase) private var scenePhase

    @State private var runtime: AppRuntime
    @State private var lockController = AppLockController.shared
    @State private var appEnvironment = AppEnvironment.shared
    @State private var casMaintenanceTask: Task<Void, Never>?

    #if DEBUG && targetEnvironment(simulator)
    private let testingWorkspaces = ProcessInfo.processInfo.arguments.contains("-ui-test-workspaces")
    private let testingPicker = ProcessInfo.processInfo.arguments.contains("-ui-test-model-picker")
    #endif

    init() {
        #if DEBUG && targetEnvironment(simulator)
        if testingPicker || testingWorkspaces {
            let schema = Schema(versionedSchema: CurrentSchema.self)
            let configuration: ModelConfiguration
            if let directory = WorkspaceTestContent.persistentDirectory {
                try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appendingPathComponent("workspace.store")
                configuration = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
            } else {
                configuration = ModelConfiguration(isStoredInMemoryOnly: true)
            }
            let container = try! ModelContainer(for: schema, configurations: configuration)
            _runtime = State(initialValue: AppRuntime(store: .init(container: container, startupNotice: nil)))
            if testingWorkspaces, let question = ProcessInfo.processInfo.environment["UI_TEST_STUDY_QUESTION"] {
                OnDeviceAssistantService.setTestHooks(availability: .available) { _, _ in question }
            }
            if testingWorkspaces && !ProcessInfo.processInfo.arguments.contains("-ui-test-empty-workspace") {
                try! WorkspaceTestContent.insert(in: container.mainContext)
            }
            if let rawPort = ProcessInfo.processInfo.environment["UI_TEST_MODEL_PORT"], let port = UInt16(rawPort) {
                var model = ModelSpec(id: "fixture-chat")
                model.catalogStatus = .manual
                let provider = ProviderConfig(name: "Local Fixture", protocolType: .openAICompatible,
                                              baseURL: "http://127.0.0.1:\(port)/v1", isEnabled: false, models: [model])
                container.mainContext.insert(provider)
                try! container.mainContext.save()
            }
            return
        }
        #endif
        _runtime = State(initialValue: AppRuntime.shared)
        AppRuntime.shared.startWorkspaceObservers()
        AppLockController.shared.handleLaunch()
        SystemEntryRouter.shared.setLocked(AppLockController.shared.isLocked)
        LiveActivityCoordinator.shared.reconcileOnLaunch()
        Task.detached(priority: .utility) {
            Self.cleanupExpiredTemporaryExports()
        }
    }

    /// Removes temporary backup, Markdown, diagram, and image export files left in `tmp/` after prior share sheets.
    nonisolated static func cleanupExpiredTemporaryExports(
        in directory: URL = FileManager.default.temporaryDirectory,
        maxAge: TimeInterval = 2 * 3600,
        now: Date = Date()
    ) {
        let managedPrefixes = [
            "Fugue_Backup_", "Fugue-EncryptedBackup-", "Fugue-Artifact-", "Fugue-Diagram-", "Fugue-", "Fugue_",
            "iOSBox_Backup_", "iOSBox-EncryptedBackup-", "iOSBox-Artifact-", "iOSBox_",
            "fugue-import-", "webdav-upload-"
        ]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls {
            let name = url.lastPathComponent
            guard managedPrefixes.contains(where: { name.hasPrefix($0) }) else { continue }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .isDirectoryKey]),
                  values.isRegularFile == true || (values.isDirectory == true && name.hasPrefix("Fugue-ShelfDrop-")),
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) >= maxAge else { continue }
            try? FileManager.default.removeItem(at: url)
        }

        let exportsDir = directory.appendingPathComponent(ConversationExporter.exportsSubdirectoryName, isDirectory: true)
        if let exportedFiles = try? FileManager.default.contentsOfDirectory(
            at: exportsDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in exportedFiles {
                guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]),
                      values.isSymbolicLink != true,
                      values.isRegularFile == true || (values.isDirectory == true && UUID(uuidString: url.lastPathComponent) != nil),
                      let modified = values.contentModificationDate,
                      now.timeIntervalSince(modified) >= maxAge else { continue }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
            #if DEBUG && targetEnvironment(simulator)
                if testingPicker {
                    ConversationListView(pendingConversationToOpen: .constant(nil))
                } else if testingWorkspaces {
                    MainTabView()
                        .preferredColorScheme(ProcessInfo.processInfo.arguments.contains("-ui-test-dark-appearance") ? .dark : nil)
                } else { appContent }
            #else
                appContent
            #endif
            }
            .environment(appEnvironment)
            .modelContainer(runtime.store.container)
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                SystemEntryRouter.shared.setLocked(lockController.evaluatePendingLockIfNeeded())
                if let raw = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                   let parsed = SpotlightIndexService.parseIdentifier(raw) {
                    _ = SceneWindowCoordinator.shared.activateExistingWorkspaceWindow(forConversationID: parsed.conversationID)
                    SystemEntryRouter.shared.routeSpotlight(
                        conversationID: parsed.conversationID,
                        messageID: parsed.messageID
                    )
                }
            }
            .onOpenURL { url in
                SystemEntryRouter.shared.setLocked(lockController.evaluatePendingLockIfNeeded())
                SystemEntryRouter.shared.route(url)
            }
            .onReceive(NotificationCenter.default.publisher(for: QuickEntryInbox.didReceiveActionNotification)) { _ in
                SystemEntryRouter.shared.setLocked(lockController.evaluatePendingLockIfNeeded())
                SystemEntryRouter.shared.drainPendingInbox()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                runtime.retryStorageIfAvailable()
            }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                commandButton("新对话", key: "n", post: .fugueCreateNewChat)
                if UIApplication.shared.supportsMultipleScenes {
                    commandButton("新窗口", key: "n", modifiers: [.command, .shift]) {
                        WorkspaceNavigation.requestNewWindow(padSpace: .chat)
                    }
                }
            }
            CommandGroup(after: .toolbar) {
                commandButton("快速跳转", key: "k", post: .fugueOpenCommandPalette)
                commandButton("切换边栏", key: "\\", post: .fugueToggleSidebar)
                commandButton("会话检视器", key: "i", modifiers: [.command, .option], post: .fugueToggleInspector)
                commandButton("聚焦输入栏", key: "l", post: .fugueFocusComposer)
                commandButton("切换对话模型", key: "m", post: .fugueOpenModelPicker)
                commandButton("复制最新回复", key: "c", modifiers: [.command, .shift], post: .fugueCopyLastReply)
                commandButton("重答最新回复", key: "r", post: .fugueRegenerateLastReply)
                commandButton("会话内查找", key: "f", post: .fugueFindInConversation)
                commandButton("搜索对话与书架", key: "f", modifiers: [.command, .shift], post: .fugueFocusGlobalSearch)
                commandButton("系统提示词与参数", key: ",", modifiers: [.command, .shift], post: .fugueOpenChatSettings)
                commandButton("停止生成", key: ".", post: .fugueStopGeneration)
                Divider()
                commandButton("上一段对话", key: .upArrow, modifiers: [.command, .option], post: .fugueSelectAdjacentConversation, object: -1)
                commandButton("下一段对话", key: .downArrow, modifiers: [.command, .option], post: .fugueSelectAdjacentConversation, object: 1)
                Divider()
                commandButton("对话", key: "1", post: .fugueSwitchPadSpace, object: WorkspaceNavigation.PadSpace.chat.rawValue)
                commandButton("书架", key: "2", post: .fugueSwitchPadSpace, object: WorkspaceNavigation.PadSpace.bookshelf.rawValue)
                if AppPreferences.shared.showsFriendsWorkspace {
                    commandButton("好友", key: "3", post: .fugueSwitchPadSpace, object: WorkspaceNavigation.PadSpace.friends.rawValue)
                }
                commandButton("资料库", key: "4", post: .fugueSwitchPadSpace, object: WorkspaceNavigation.PadSpace.workshop.rawValue)
                if AppPreferences.shared.showsUsageTab {
                    commandButton("用量", key: "5", post: .fugueSwitchPadSpace, object: WorkspaceNavigation.PadSpace.usage.rawValue)
                }
            }
            CommandGroup(replacing: .appSettings) {
                commandButton("设置", key: ",", post: .fugueSwitchPadSpace, object: WorkspaceNavigation.PadSpace.settings.rawValue)
            }
        }
        .onChange(of: scenePhase, initial: true) { _, newPhase in
            #if DEBUG && targetEnvironment(simulator)
            if testingPicker || testingWorkspaces { return }
            #endif
            lockController.handleScenePhaseChange(newPhase)
            SystemEntryRouter.shared.setLocked(lockController.isLocked)
            if newPhase == .active {
                runtime.retryStorageIfAvailable()
                SystemEntryRouter.shared.drainPendingInbox()
                if !lockController.isLocked {
                    let context = runtime.store.container.mainContext
                    guard PersistenceController.canCommitUserData(in: context) else { return }
                    let container = runtime.store.container
                    try? LedgerPriceRecovery.prepareForRead(in: container)
                    Task {
                        await CloudSyncRuntime.shared.syncAllIfNeeded(trigger: .foreground, context: context)
                    }
                    casMaintenanceTask?.cancel()
                    casMaintenanceTask = Task.detached(priority: .background) {
                        await ForegroundCASMaintenance.shared.runIfNeeded(in: container)
                    }
                }
            } else if newPhase == .background {
                casMaintenanceTask?.cancel()
                casMaintenanceTask = nil
                let context = runtime.store.container.mainContext
                BackgroundPDFOCRQueue.shared.suspend(in: context.container)
                CoachRuntime.shared.flushVoiceCheckpoint()
                let flush = BackgroundExecutionLease(taskName: "iOSBox.FlushSidecars")
                let lease = flush.acquire {}
                DispatchQueue.global(qos: .utility).async {
                    BackgroundFilePersistenceQueue.shared.flush()
                    DispatchQueue.main.async { flush.release(lease) }
                }
                guard PersistenceController.canCommitUserData(in: context) else { return }
                do {
                    try context.save()
                } catch {
                    FugueLog.persistence.error("Background context save failed (code \((error as NSError).code))")
                }
                WidgetSnapshotService.shared.sync(context: context)
                Task {
                    await CloudSyncRuntime.shared.syncAllIfNeeded(trigger: .background, context: context)
                }
            }
        }
        .onChange(of: lockController.isLocked, initial: true) { wasLocked, isLocked in
            SceneWindowCoordinator.shared.refreshAllWindowTitles()
            #if DEBUG && targetEnvironment(simulator)
            if testingPicker || testingWorkspaces { return }
            #endif
            SystemEntryRouter.shared.setLocked(isLocked)
            if wasLocked && !isLocked && scenePhase == .active {
                let context = runtime.store.container.mainContext
                try? LedgerPriceRecovery.prepareForRead(in: context.container)
                Task {
                    await CloudSyncRuntime.shared.syncAllIfNeeded(trigger: .foreground, context: context)
                }
            }
        }
        .onChange(of: AppPreferences.shared.appLockEnabled, initial: true) { previous, lockEnabled in
            SceneWindowCoordinator.shared.refreshAllWindowTitles()
            #if DEBUG && targetEnvironment(simulator)
            if testingPicker || testingWorkspaces { return }
            #endif
            AppLockController.syncSharedAppLockState(lockEnabled)
            let context = runtime.store.container.mainContext
            SpotlightIndexService.shared.handleAppLockChange(
                lockEnabled: lockEnabled,
                in: PersistenceController.canCommitUserData(in: context) ? context : nil
            )
            LiveActivityCoordinator.shared.handleAppLockChange(lockEnabled: lockEnabled)
            // MainTabView publishes the unlocked initial snapshot. Always redact on lock.
            if (lockEnabled || previous != lockEnabled), PersistenceController.canCommitUserData(in: context) {
                WidgetSnapshotService.shared.sync(context: context, forceReload: true)
            }
        }

        WindowGroup(id: SceneWindowID.reader, for: ReaderWindowPayload.self) { $payload in
            if let payload {
                DetachedReaderWindowView(payload: payload)
                    .environment(appEnvironment)
                    .modelContainer(runtime.store.container)
            }
        }

        WindowGroup(id: SceneWindowID.artifact, for: ArtifactWindowPayload.self) { $payload in
            if let payload {
                DetachedArtifactWindowView(payload: payload)
                    .environment(appEnvironment)
                    .modelContainer(runtime.store.container)
            }
        }
    }

    @State private var shieldCoordinator = MultiSceneLockShieldCoordinator.shared

    @MainActor
    private var shortcutsBlocked: Bool {
        lockController.isLocked || lockController.isPrivacyShieldVisible
    }

    @MainActor
    private func runIfUnlocked(_ action: () -> Void) {
        guard !lockController.effectiveIsLocked() && !lockController.isPrivacyShieldVisible else { return }
        action()
    }

    @MainActor
    private func commandButton(
        _ title: LocalizedStringKey,
        key: KeyEquivalent,
        modifiers: EventModifiers = .command,
        action: @escaping () -> Void
    ) -> some View {
        Button(title) { runIfUnlocked(action) }
            .keyboardShortcut(key, modifiers: modifiers)
            .disabled(shortcutsBlocked)
    }

    @MainActor
    private func commandButton(
        _ title: LocalizedStringKey,
        key: KeyEquivalent,
        modifiers: EventModifiers = .command,
        post name: Notification.Name,
        object: Any? = nil
    ) -> some View {
        commandButton(title, key: key, modifiers: modifiers) {
            NotificationCenter.default.post(name: name, object: object)
        }
    }

    @ViewBuilder
    private var appContent: some View {
        let store = runtime.store
        let shouldShowLockOverlay = lockController.isLocked || lockController.isPrivacyShieldVisible
        ZStack {
            Group {
                if PersistenceController.canCommitUserData(in: store.container.mainContext) {
                    MainTabView(startupNotice: store.startupNotice)
                        .task(id: "\(scenePhase)-\(lockController.isLocked)") {
                            guard scenePhase == .active, !lockController.isLocked else { return }
                            await BackgroundPDFOCRQueue.shared.resumePending(in: store.container.mainContext)
                        }
                } else {
                    ContentUnavailableView {
                        Label("本地数据库暂不可用", systemImage: "lock")
                    } description: {
                        Text(verbatim: store.startupNotice ?? "")
                    } actions: {
                        Button("重试") { runtime.retryStorageIfAvailable() }
                    }
                }
            }
            .opacity(shouldShowLockOverlay ? 0 : 1)
            .allowsHitTesting(!shouldShowLockOverlay)
            .accessibilityHidden(shouldShowLockOverlay)

            // Only render inline fallback if no UIWindowScene shield window is currently attached,
            // avoiding duplicate interactive Face ID overlays in the same scene.
            if shouldShowLockOverlay && shieldCoordinator.mountedWindowCount == 0 {
                AppLockOverlayView(controller: lockController)
            }
        }
        .onChange(of: shouldShowLockOverlay, initial: true) { _, visible in
            SceneWindowCoordinator.shared.refreshAllWindowTitles()
            _ = shieldCoordinator.update(
                visible: visible,
                controller: lockController
            )
        }
    }
}
