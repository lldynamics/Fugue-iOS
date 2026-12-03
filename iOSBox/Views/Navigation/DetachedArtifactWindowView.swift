import SwiftData
import SwiftUI
import UIKit

extension ArtifactWindowPayload {
    /// Extracts the newest previewable code block from the active message branch (ignoring still-streaming replies).
    @MainActor
    static func latestPreviewableArtifact(in messages: [ChatMessage]) -> DockedArtifactPayload? {
        for message in messages.reversed() {
            guard message.role == .assistant, !message.isStreaming, !message.content.isEmpty else { continue }
            let blocks = MarkdownBlockParser.parseCached(message.content)
            for block in blocks.reversed() {
                if case .codeBlock(let language, let code) = block,
                   ArtifactDocumentBuilder.isPreviewable(language: language) {
                    return DockedArtifactPayload(language: language, code: code)
                }
            }
        }
        return nil
    }
}

/// Chrome-free auxiliary iPadOS window dedicated to interactive SVG / HTML / Mermaid / code previews.
/// Defaults to pinning its initial snapshot so users can compare multiple versions side-by-side,
/// with an optional one-tap toggle to follow the newest previewable artifact generated in the source conversation.
struct DetachedArtifactWindowView: View {
    let payload: ArtifactWindowPayload

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Query private var sourceConversations: [Conversation]

    @State private var sceneKey = UUID()
    @State private var windowScene: UIWindowScene?
    @State private var followLatest: Bool
    @State private var coordinator = SceneWindowCoordinator.shared
    @State private var lockController = AppLockController.shared
    @State private var shieldCoordinator = MultiSceneLockShieldCoordinator.shared
    @State private var preferences = AppPreferences.shared

    init(payload: ArtifactWindowPayload) {
        self.payload = payload
        _followLatest = State(initialValue: payload.followLatestByDefault)
        if let sourceID = payload.sourceConversationID {
            _sourceConversations = Query(filter: #Predicate<Conversation> { $0.id == sourceID })
        } else {
            let impossible = UUID()
            _sourceConversations = Query(filter: #Predicate<Conversation> { $0.id == impossible })
        }
    }

    private var sourceConversation: Conversation? {
        guard payload.sourceConversationID != nil else { return nil }
        return sourceConversations.first
    }

    private var pinnedArtifact: DockedArtifactPayload {
        DockedArtifactPayload(id: payload.instanceID, language: payload.language, code: payload.code)
    }

    private var displayedArtifact: DockedArtifactPayload {
        guard followLatest, let sourceConversation else {
            return pinnedArtifact
        }
        let branch = ConversationTree.activeMessages(in: sourceConversation)
        return ArtifactWindowPayload.latestPreviewableArtifact(in: branch) ?? pinnedArtifact
    }

    private var shouldHideForLock: Bool {
        lockController.isLocked || lockController.isPrivacyShieldVisible
    }

    private var windowTitleText: String {
        let lang = displayedArtifact.language.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let prefix = lang.isEmpty ? String(localized: "画布") : lang
        if let sourceTitle = sourceConversation?.title ?? payload.title, !sourceTitle.isEmpty {
            return "\(prefix) · \(sourceTitle)"
        }
        return "\(prefix) · \(String(localized: "独立画布"))"
    }

    var body: some View {
        ZStack {
            ArtifactDockedCanvasView(
                artifact: displayedArtifact,
                isDetachedWindow: true,
                followLatest: payload.sourceConversationID != nil ? $followLatest : nil,
                onPopOutToWindow: nil,
                onClose: { dismiss() }
            )
            .opacity(shouldHideForLock ? 0 : 1)
            .allowsHitTesting(!shouldHideForLock)
            .accessibilityHidden(shouldHideForLock)

            if shouldHideForLock && shieldCoordinator.mountedWindowCount == 0 {
                AppLockOverlayView(controller: lockController)
            }
        }
        .onChange(of: shouldHideForLock, initial: true) { _, visible in
            SceneWindowCoordinator.shared.refreshAllWindowTitles()
            _ = shieldCoordinator.update(visible: visible, controller: lockController)
        }
        .tint(preferences.accentTheme.tintColor)
        .background {
            WindowSceneObserver { resolved in
                windowScene = resolved
                syncSceneRegistration(markActive: true)
            }
            .frame(width: 0, height: 0)
        }
        .onAppear {
            syncSceneRegistration(markActive: true)
        }
        .onDisappear {
            coordinator.unregister(sceneKey: sceneKey)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                coordinator.markSceneActive(sceneKey)
                syncSceneRegistration(markActive: true)
            }
        }
        .onChange(of: followLatest) { _, _ in
            syncSceneRegistration(markActive: false)
        }
        .onChange(of: sourceConversation?.title) { _, _ in
            syncSceneRegistration(markActive: false)
        }
        .onChange(of: displayedArtifact.language) { _, _ in
            syncSceneRegistration(markActive: false)
        }
    }

    private func syncSceneRegistration(markActive: Bool) {
        coordinator.registerOrUpdate(
            sceneKey: sceneKey,
            windowScene: windowScene,
            role: .artifact(instanceID: payload.instanceID, sourceConversationID: payload.sourceConversationID),
            activeConversationID: nil,
            activeBookVolumeID: nil,
            padSpace: nil,
            title: windowTitleText,
            subtitle: followLatest ? String(localized: "跟随源对话最新画布") : nil,
            markActive: markActive
        )
    }
}
