import SwiftData
import SwiftUI
import UIKit
import FuguePersistence

/// Chrome-free auxiliary iPadOS window dedicated to book reading, notes, and bidirectional
/// cross-window collaboration with companion chat windows.
struct DetachedReaderWindowView: View {
    let payload: ReaderWindowPayload

    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Query private var books: [BookVolume]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @State private var sceneKey = UUID()
    @State private var resolvedCompanionID: UUID?
    @State private var windowScene: UIWindowScene?
    @State private var readingRequest: ReadingRequest?
    @State private var readingPlace = BookReadingPlace()
    @State private var didSeedInitialChapter = false
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var coordinator = SceneWindowCoordinator.shared
    @State private var lockController = AppLockController.shared
    @State private var shieldCoordinator = MultiSceneLockShieldCoordinator.shared
    @State private var preferences = AppPreferences.shared

    init(payload: ReaderWindowPayload) {
        self.payload = payload
        let targetID = payload.volumeID
        _books = Query(filter: #Predicate<BookVolume> { $0.id == targetID })
    }

    private var book: BookVolume? { books.first }

    private func fetchCompanionConversation() -> Conversation? {
        if let sourceID = payload.sourceConversationID {
            var direct = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == sourceID })
            direct.fetchLimit = 1
            if let match = (try? modelContext.fetch(direct))?.first, !match.isDeleted {
                return match
            }
        }
        let descriptor = FetchDescriptor<Conversation>(
            predicate: #Predicate { !$0.isArenaMode },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        let candidates = (try? modelContext.fetch(descriptor)) ?? []
        return candidates.first { !$0.isDeleted && $0.isCompanion(for: payload.volumeID) }
    }

    private var currentChapterTitle: String? {
        guard let book, book.chapterTitles.indices.contains(readingPlace.chapter) else { return nil }
        let title = book.chapterTitles[readingPlace.chapter].trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? String(localized: "第 \(readingPlace.chapter + 1) 章") : title
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                if let book {
                    BookOriginalView(
                        volumeID: book.id,
                        throughChapter: payload.throughChapter,
                        request: $readingRequest,
                        place: $readingPlace,
                        companionID: resolvedCompanionID ?? payload.sourceConversationID,
                        showsInlineFollowUp: true,
                        openShelf: nil,
                        onPopOutToWindow: nil,
                        onOpenCompanion: openOrFocusCompanionWindow,
                        quote: handleQuoteFromDetachedReader
                    )
                    .background(DS.Surface.canvas.ignoresSafeArea())
                } else {
                    ContentUnavailableView {
                        Label("未找到这本书", systemImage: "books.vertical")
                    } description: {
                        Text("该书可能已从书架移除。")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(DS.Surface.canvas.ignoresSafeArea())
                }
            }
            .detachedLockMasked(shouldHide: lockController.isLocked || lockController.isPrivacyShieldVisible)

            if let toastMessage, !(lockController.isLocked || lockController.isPrivacyShieldVisible) {
                Text(verbatim: toastMessage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, DS.Spacing.md)
                    .padding(.vertical, DS.Spacing.xs)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                    .shadow(color: Color.black.opacity(0.08), radius: 8, y: 3)
                    .padding(.bottom, DS.Spacing.lg)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .detachedWindowLifecycle(
            sceneKey: sceneKey,
            windowScene: $windowScene,
            coordinator: coordinator,
            lockController: lockController,
            shieldCoordinator: shieldCoordinator,
            tintColor: preferences.accentTheme.tintColor,
            scenePhase: scenePhase,
            syncRegistration: syncSceneRegistration(markActive:),
            onBecameActive: consumePendingCitationCommandIfNeeded
        )
        .onAppear {
            if !didSeedInitialChapter {
                didSeedInitialChapter = true
                if let initial = payload.initialChapter {
                    readingRequest = ReadingRequest(chapter: initial)
                }
            }
            syncSceneRegistration(markActive: true)
            resolvedCompanionID = fetchCompanionConversation()?.id
            consumePendingCitationCommandIfNeeded()
        }
        .onChange(of: readingPlace.chapter) { _, _ in syncSceneRegistration(markActive: false) }
        .onChange(of: book?.title) { _, _ in syncSceneRegistration(markActive: false) }
        .onChange(of: coordinator.pendingReaderCommands[payload.volumeID]) { _, _ in consumePendingCitationCommandIfNeeded() }
    }

    private func syncSceneRegistration(markActive: Bool) {
        let title = book.map { "《\($0.title)》" } ?? String(localized: "阅读器")
        coordinator.registerOrUpdate(
            sceneKey: sceneKey,
            windowScene: windowScene,
            role: .reader(volumeID: payload.volumeID),
            activeConversationID: nil,
            activeBookVolumeID: payload.volumeID,
            padSpace: nil,
            title: title,
            subtitle: currentChapterTitle,
            markActive: markActive
        )
    }

    private func consumePendingCitationCommandIfNeeded() {
        guard let command = coordinator.pendingReaderCommands[payload.volumeID] else { return }
        readingRequest = command.request
        coordinator.consumeReaderCommand(for: payload.volumeID, matching: command.id)
        showToast(String(localized: "已定位至引用段落"))
    }

    private func ensureCompanionConversation() -> Conversation? {
        if let existing = fetchCompanionConversation() {
            resolvedCompanionID = existing.id
            return existing
        }
        guard let book else { return nil }
        let target = preferences.initialTarget(from: ProviderConfig.readyTargets(in: providers))
        let created = try? BookLibrary.companion(for: book, newDiscussion: false, target: target, in: modelContext)
        resolvedCompanionID = created?.id
        return created
    }

    private func handleQuoteFromDetachedReader(_ citation: ReadingCitation) {
        let companion = ensureCompanionConversation()
        let resolution = coordinator.dispatchQuoteFromDetachedReader(
            citation: citation,
            companionConversationID: companion?.id,
            preferredSourceConversationID: payload.sourceConversationID
        )
        if resolution.targetSceneKey == nil, let convID = resolution.targetConversationID ?? companion?.id {
            WorkspaceNavigation.requestNewWindow(
                conversationID: convID,
                padSpace: .chat,
                title: companion?.title
            )
        }
        showToast(String(localized: "已发送引用至对话窗口"))
    }

    private func openOrFocusCompanionWindow() {
        guard let companion = ensureCompanionConversation() else { return }
        if !coordinator.activateExistingWorkspaceWindow(forConversationID: companion.id) {
            WorkspaceNavigation.requestNewWindow(
                conversationID: companion.id,
                padSpace: .chat,
                title: companion.title
            )
        }
    }

    private func showToast(_ message: String) {
        let token = UUID()
        toastToken = token
        DS.Motion.withAccessibleAnimation(.snappy(duration: 0.2)) {
            toastMessage = message
        }
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            await MainActor.run {
                if toastToken == token {
                    DS.Motion.withAccessibleAnimation(.easeOut(duration: 0.2)) {
                        toastMessage = nil
                    }
                }
            }
        }
    }
}

extension View {
    func detachedLockMasked(shouldHide: Bool) -> some View {
        opacity(shouldHide ? 0 : 1)
            .allowsHitTesting(!shouldHide)
            .accessibilityHidden(shouldHide)
    }

    func detachedWindowLifecycle(
        sceneKey: UUID,
        windowScene: Binding<UIWindowScene?>,
        coordinator: SceneWindowCoordinator,
        lockController: AppLockController,
        shieldCoordinator: MultiSceneLockShieldCoordinator,
        tintColor: Color,
        scenePhase: ScenePhase,
        syncRegistration: @escaping (Bool) -> Void,
        onBecameActive: @escaping () -> Void = {}
    ) -> some View {
        let shouldHideForLock = lockController.isLocked || lockController.isPrivacyShieldVisible
        return overlay {
            if shouldHideForLock && shieldCoordinator.mountedWindowCount == 0 {
                AppLockOverlayView(controller: lockController)
            }
        }
        .onChange(of: shouldHideForLock, initial: true) { _, visible in
            coordinator.refreshAllWindowTitles()
            _ = shieldCoordinator.update(visible: visible, controller: lockController)
        }
        .tint(tintColor)
        .background {
            WindowSceneObserver { resolved in
                windowScene.wrappedValue = resolved
                syncRegistration(true)
            }
            .frame(width: 0, height: 0)
        }
        .onDisappear { coordinator.unregister(sceneKey: sceneKey) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                coordinator.markSceneActive(sceneKey)
                syncRegistration(true)
                onBecameActive()
            }
        }
    }
}
