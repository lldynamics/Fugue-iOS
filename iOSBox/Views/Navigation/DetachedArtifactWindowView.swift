import CryptoKit
import SwiftData
import SwiftUI
import UIKit
import FuguePersistence

extension ArtifactWindowPayload {
    /// Extracts the newest previewable code block from the active message branch (ignoring still-streaming replies).
    @MainActor
    static func latestPreviewableArtifact(in messages: [ChatMessage]) -> DockedArtifactPayload? {
        for message in messages.reversed() {
            guard message.role == .assistant, !message.isStreaming, !message.content.isEmpty else { continue }
            let blocks = MarkdownBlockParser.parseCached(message.content)
            for (blockIndex, block) in blocks.enumerated().reversed() {
                if case .codeBlock(let language, let code) = block,
                   ArtifactDocumentBuilder.isPreviewable(language: language) {
                    let id = stableArtifactID(messageID: message.id, blockIndex: blockIndex, language: language, code: code)
                    return DockedArtifactPayload(id: id, language: language, code: code)
                }
            }
        }
        return nil
    }

    private static func stableArtifactID(messageID: UUID, blockIndex: Int, language: String, code: String) -> UUID {
        var hasher = SHA256()
        hasher.update(data: Data("\(messageID.uuidString)|\(blockIndex)|\(language)|\(code.utf8.count)|".utf8))
        hasher.update(data: Data(code.utf8))
        let digest = Array(hasher.finalize())
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        ))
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

    private var windowTitleText: String {
        let lang = displayedArtifact.language.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let prefix = lang.isEmpty ? String(localized: "画布") : lang
        if let sourceTitle = sourceConversation?.title ?? payload.title, !sourceTitle.isEmpty {
            return "\(prefix) · \(sourceTitle)"
        }
        return "\(prefix) · \(String(localized: "独立画布"))"
    }

    var body: some View {
        ArtifactDockedCanvasView(
            artifact: displayedArtifact,
            isDetachedWindow: true,
            followLatest: payload.sourceConversationID != nil ? $followLatest : nil,
            onPopOutToWindow: nil,
            onClose: { dismiss() }
        )
        .detachedLockMasked(shouldHide: lockController.isLocked || lockController.isPrivacyShieldVisible)
        .detachedWindowLifecycle(
            sceneKey: sceneKey,
            windowScene: $windowScene,
            coordinator: coordinator,
            lockController: lockController,
            shieldCoordinator: shieldCoordinator,
            tintColor: preferences.accentTheme.tintColor,
            scenePhase: scenePhase,
            syncRegistration: syncSceneRegistration(markActive:)
        )
        .onAppear { syncSceneRegistration(markActive: true) }
        .onChange(of: followLatest) { _, _ in syncSceneRegistration(markActive: false) }
        .onChange(of: sourceConversation?.title) { _, _ in syncSceneRegistration(markActive: false) }
        .onChange(of: displayedArtifact.language) { _, _ in syncSceneRegistration(markActive: false) }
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
