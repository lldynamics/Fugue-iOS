import Foundation
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum SceneWindowID {
    static let main = "main"
    static let reader = "reader"
    static let artifact = "artifact"
}

enum SceneContentTarget {
    static func conversation(_ id: UUID) -> String {
        "fugue://conversation/\(id.uuidString)"
    }

    static func book(_ id: UUID) -> String {
        "fugue://book/\(id.uuidString)"
    }

    static func padSpace(_ space: WorkspaceNavigation.PadSpace) -> String {
        "fugue://space/\(space.rawValue)"
    }

    static func artifact(_ instanceID: UUID) -> String {
        "fugue://artifact/\(instanceID.uuidString)"
    }
}

struct ReaderWindowPayload: Codable, Hashable, Sendable {
    let volumeID: UUID
    var initialChapter: Int? = nil
    var sourceConversationID: UUID? = nil
    var throughChapter: Int? = nil

    var targetContentIdentifier: String {
        SceneContentTarget.book(volumeID)
    }
}

struct ArtifactWindowPayload: Codable, Hashable, Sendable {
    let instanceID: UUID
    let language: String
    let code: String
    var title: String?
    var sourceConversationID: UUID?
    var followLatestByDefault: Bool

    init(
        instanceID: UUID = UUID(),
        language: String,
        code: String,
        title: String? = nil,
        sourceConversationID: UUID? = nil,
        followLatestByDefault: Bool = false
    ) {
        self.instanceID = instanceID
        self.language = language
        self.code = code
        self.title = title
        self.sourceConversationID = sourceConversationID
        self.followLatestByDefault = followLatestByDefault
    }
}

struct SceneWindowTitle: Equatable, Sendable {
    let title: String
    let subtitle: String?

    static var redactedFallback: SceneWindowTitle {
        SceneWindowTitle(title: String(localized: "夜奔"), subtitle: nil)
    }
}

@MainActor
@Observable
final class SceneWindowCoordinator {
    static let shared = SceneWindowCoordinator()

    enum WindowRole: Equatable, Sendable {
        case workspace
        case reader(volumeID: UUID)
        case artifact(instanceID: UUID, sourceConversationID: UUID?)
    }

    struct SceneSnapshot: Equatable, Sendable {
        let sceneKey: UUID
        var role: WindowRole
        var activeConversationID: UUID?
        var activeBookVolumeID: UUID?
        var boundKnowledgeVolumeIDs: Set<UUID> = []
        var padSpace: WorkspaceNavigation.PadSpace?
        var rawTitle: String = ""
        var rawSubtitle: String?
        var lastActiveAt: Date = .distantPast
    }

    struct DetachedReaderNavigationCommand: Equatable {
        let id: UUID
        let volumeID: UUID
        let request: ReadingRequest

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.volumeID == rhs.volumeID
        }
    }

    struct CrossWindowQuoteDispatch: Equatable {
        let id: UUID
        let targetSceneKey: UUID
        let conversationID: UUID
        let citation: ReadingCitation
    }

    struct QuoteRoutingResolution: Equatable, Sendable {
        let targetSceneKey: UUID?
        let targetConversationID: UUID?
    }

    @ObservationIgnored private var records: [UUID: SceneSnapshot] = [:]
    @ObservationIgnored private var scenes: [UUID: WeakWindowSceneBox] = [:]

    var pendingReaderCommands: [UUID: DetachedReaderNavigationCommand] = [:]
    var pendingQuoteDispatches: [UUID: CrossWindowQuoteDispatch] = [:]

    private final class WeakWindowSceneBox {
        weak var scene: UIWindowScene?
        init(_ scene: UIWindowScene?) { self.scene = scene }
    }

    /// Pure title resolution helper supporting privacy-lock redaction.
    static func resolvedWindowTitle(
        rawTitle: String,
        rawSubtitle: String? = nil,
        privacyRedacted: Bool
    ) -> SceneWindowTitle {
        guard !privacyRedacted else { return .redactedFallback }
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSubtitle = rawSubtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = trimmedTitle.isEmpty ? String(localized: "夜奔") : trimmedTitle
        let resolvedSubtitle = (trimmedSubtitle?.isEmpty == false) ? trimmedSubtitle : nil
        return SceneWindowTitle(title: resolvedTitle, subtitle: resolvedSubtitle)
    }

    var shouldRedactWindowTitles: Bool {
        AppPreferences.shared.appLockEnabled
            || AppLockController.shared.isLocked
            || AppLockController.shared.isPrivacyShieldVisible
    }

    func registerOrUpdate(
        sceneKey: UUID,
        windowScene: UIWindowScene?,
        role: WindowRole,
        activeConversationID: UUID? = nil,
        activeBookVolumeID: UUID? = nil,
        boundKnowledgeVolumeIDs: Set<UUID> = [],
        padSpace: WorkspaceNavigation.PadSpace? = nil,
        title: String,
        subtitle: String? = nil,
        markActive: Bool = false
    ) {
        var snapshot = records[sceneKey] ?? SceneSnapshot(sceneKey: sceneKey, role: role)
        snapshot.role = role
        snapshot.activeConversationID = activeConversationID
        snapshot.activeBookVolumeID = activeBookVolumeID
        snapshot.boundKnowledgeVolumeIDs = boundKnowledgeVolumeIDs
        snapshot.padSpace = padSpace
        snapshot.rawTitle = title
        snapshot.rawSubtitle = subtitle
        if markActive || snapshot.lastActiveAt == .distantPast {
            snapshot.lastActiveAt = Date()
        }
        records[sceneKey] = snapshot
        if let windowScene {
            scenes[sceneKey] = WeakWindowSceneBox(windowScene)
        }
        applySystemSceneMetadata(for: sceneKey)
    }

    func markSceneActive(_ sceneKey: UUID) {
        guard var snapshot = records[sceneKey] else { return }
        snapshot.lastActiveAt = Date()
        records[sceneKey] = snapshot
    }

    func unregister(sceneKey: UUID) {
        records.removeValue(forKey: sceneKey)
        scenes.removeValue(forKey: sceneKey)
        pendingQuoteDispatches.removeValue(forKey: sceneKey)
    }

    func refreshAllWindowTitles() {
        pruneDeadScenes()
        for key in records.keys {
            applySystemSceneMetadata(for: key)
        }
    }

    func hasOpenDetachedReader(for volumeID: UUID) -> Bool {
        activeReaderSceneKey(for: volumeID) != nil
    }

    @discardableResult
    private func activateScene(_ sceneKey: UUID) -> Bool {
        guard let uiScene = scenes[sceneKey]?.scene else { return false }
        UIApplication.shared.requestSceneSessionActivation(uiScene.session, userActivity: nil, options: nil, errorHandler: nil)
        return true
    }

    @discardableResult
    func activateExistingWorkspaceWindow(forConversationID conversationID: UUID) -> Bool {
        pruneDeadScenes()
        guard let match = Self.matchingWorkspaceSceneKey(forConversationID: conversationID, in: Array(records.values)) else {
            return false
        }
        return activateScene(match)
    }

    @discardableResult
    func activateExistingReaderWindow(forBookVolumeID volumeID: UUID) -> Bool {
        pruneDeadScenes()
        guard let match = activeReaderSceneKey(for: volumeID) else {
            return false
        }
        return activateScene(match)
    }

    /// Routes a citation tap from a chat window to an already-open Detached Reader window for that book.
    /// Returns `true` if handled by an open reader window, or `false` so the caller can fall back to inline reading.
    @discardableResult
    func routeCitationToDetachedReaderIfOpen(_ citation: ReadingCitation) -> Bool {
        pruneDeadScenes()
        guard let readerKey = activeReaderSceneKey(for: citation.volumeID),
              scenes[readerKey]?.scene != nil else {
            return false
        }
        pendingReaderCommands[citation.volumeID] = DetachedReaderNavigationCommand(
            id: UUID(),
            volumeID: citation.volumeID,
            request: ReadingRequest(citation: citation)
        )
        return activateScene(readerKey)
    }

    func consumeReaderCommand(for volumeID: UUID, matching id: UUID) {
        if pendingReaderCommands[volumeID]?.id == id {
            pendingReaderCommands.removeValue(forKey: volumeID)
        }
    }

    /// Pure routing resolution for cross-window "Quote & Ask" from a Detached Reader window.
    static func resolveQuoteTarget(
        volumeID: UUID,
        companionConversationID: UUID?,
        preferredSourceConversationID: UUID?,
        snapshots: [SceneSnapshot]
    ) -> QuoteRoutingResolution {
        let workspaces = snapshots
            .filter { $0.role == .workspace }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }

        // 1. Prefer a workspace window already showing the companion chat (or the source chat that detached this reader).
        if let preferredID = companionConversationID ?? preferredSourceConversationID,
           let direct = workspaces.first(where: { $0.activeConversationID == preferredID }) {
            return QuoteRoutingResolution(targetSceneKey: direct.sceneKey, targetConversationID: preferredID)
        }
        if let sourceID = preferredSourceConversationID,
           let directSource = workspaces.first(where: { $0.activeConversationID == sourceID }) {
            return QuoteRoutingResolution(targetSceneKey: directSource.sceneKey, targetConversationID: sourceID)
        }

        // 2. Next prefer an open workspace window whose current chat is reading or has this book bound as knowledge.
        if let bookAware = workspaces.first(where: {
            $0.activeConversationID != nil &&
            ($0.activeBookVolumeID == volumeID || $0.boundKnowledgeVolumeIDs.contains(volumeID))
        }), let convID = bookAware.activeConversationID {
            return QuoteRoutingResolution(targetSceneKey: bookAware.sceneKey, targetConversationID: convID)
        }

        // 3. Fall back to the most recently active workspace window, routing it to the book's companion chat.
        if let recent = workspaces.first {
            return QuoteRoutingResolution(
                targetSceneKey: recent.sceneKey,
                targetConversationID: companionConversationID ?? preferredSourceConversationID ?? recent.activeConversationID
            )
        }

        // 4. No workspace window is currently open -> caller should spawn a new workspace window.
        return QuoteRoutingResolution(
            targetSceneKey: nil,
            targetConversationID: companionConversationID ?? preferredSourceConversationID
        )
    }

    static func matchingWorkspaceSceneKey(forConversationID conversationID: UUID, in snapshots: [SceneSnapshot]) -> UUID? {
        snapshots
            .filter { $0.role == .workspace && $0.activeConversationID == conversationID }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }
            .first?
            .sceneKey
    }

    /// Dispatches a reading citation from a Detached Reader window to the best workspace chat window.
    /// Returns `true` if delivered to an existing open workspace window, or `false` if no workspace window exists.
    @discardableResult
    func dispatchQuoteFromDetachedReader(
        citation: ReadingCitation,
        companionConversationID: UUID?,
        preferredSourceConversationID: UUID?
    ) -> QuoteRoutingResolution {
        pruneDeadScenes()
        let liveSnapshots = records.values.filter { scenes[$0.sceneKey]?.scene != nil }
        let resolution = Self.resolveQuoteTarget(
            volumeID: citation.volumeID,
            companionConversationID: companionConversationID,
            preferredSourceConversationID: preferredSourceConversationID,
            snapshots: liveSnapshots
        )
        if let convID = resolution.targetConversationID {
            try? ChatDraftStore.shared.state(for: convID).addReadingCitation(citation)
        }
        if let sceneKey = resolution.targetSceneKey,
           let convID = resolution.targetConversationID {
            pendingQuoteDispatches[sceneKey] = CrossWindowQuoteDispatch(
                id: UUID(),
                targetSceneKey: sceneKey,
                conversationID: convID,
                citation: citation
            )
            activateScene(sceneKey)
        }
        return resolution
    }

    func consumeQuoteDispatch(for sceneKey: UUID, matching id: UUID) {
        if pendingQuoteDispatches[sceneKey]?.id == id {
            pendingQuoteDispatches.removeValue(forKey: sceneKey)
        }
    }

    private func activeReaderSceneKey(for volumeID: UUID) -> UUID? {
        records.values
            .filter {
                if case .reader(let openID) = $0.role {
                    return openID == volumeID && scenes[$0.sceneKey]?.scene != nil
                }
                return false
            }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }
            .first?
            .sceneKey
    }

    private func pruneDeadScenes() {
        let dead = scenes.compactMap { key, box in box.scene == nil ? key : nil }
        for key in dead {
            scenes.removeValue(forKey: key)
            records.removeValue(forKey: key)
            pendingQuoteDispatches.removeValue(forKey: key)
        }
    }

    private func applySystemSceneMetadata(for sceneKey: UUID) {
        guard let snapshot = records[sceneKey],
              let windowScene = scenes[sceneKey]?.scene else { return }

        let resolved = Self.resolvedWindowTitle(
            rawTitle: snapshot.rawTitle,
            rawSubtitle: snapshot.rawSubtitle,
            privacyRedacted: shouldRedactWindowTitles
        )
        windowScene.title = resolved.title
        windowScene.subtitle = resolved.subtitle ?? ""

        let conditions = windowScene.activationConditions
        switch snapshot.role {
        case .workspace:
            conditions.canActivateForTargetContentIdentifierPredicate = NSPredicate(value: true)
            if let convID = snapshot.activeConversationID {
                conditions.prefersToActivateForTargetContentIdentifierPredicate = NSPredicate(
                    format: "SELF == %@",
                    SceneContentTarget.conversation(convID)
                )
            } else if let space = snapshot.padSpace {
                conditions.prefersToActivateForTargetContentIdentifierPredicate = NSPredicate(
                    format: "SELF == %@",
                    SceneContentTarget.padSpace(space)
                )
            } else {
                conditions.prefersToActivateForTargetContentIdentifierPredicate = NSPredicate(value: false)
            }
        case .reader(let volumeID):
            configureSingleTarget(conditions, windowScene: windowScene, targetID: SceneContentTarget.book(volumeID), minSize: CGSize(width: 390, height: 480))
        case .artifact(let instanceID, _):
            configureSingleTarget(conditions, windowScene: windowScene, targetID: SceneContentTarget.artifact(instanceID), minSize: CGSize(width: 420, height: 360))
        }
    }

    private func configureSingleTarget(_ conditions: UISceneActivationConditions, windowScene: UIWindowScene, targetID: String, minSize: CGSize) {
        let predicate = NSPredicate(format: "SELF == %@", targetID)
        conditions.canActivateForTargetContentIdentifierPredicate = predicate
        conditions.prefersToActivateForTargetContentIdentifierPredicate = predicate
        windowScene.sizeRestrictions?.minimumSize = minSize
    }
}

/// Reusable lightweight UIViewRepresentable that resolves the enclosing `UIWindowScene` for any SwiftUI scene.
struct WindowSceneObserver: UIViewRepresentable {
    let onResolve: @MainActor (UIWindowScene?) -> Void

    func makeUIView(context: Context) -> ResolverView {
        let view = ResolverView()
        view.onResolve = onResolve
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: ResolverView, context: Context) {
        uiView.onResolve = onResolve
        uiView.reportIfNeeded()
    }

    final class ResolverView: UIView {
        var onResolve: (@MainActor (UIWindowScene?) -> Void)?
        private weak var lastReportedScene: UIWindowScene?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportIfNeeded()
        }

        func reportIfNeeded() {
            let current = window?.windowScene
            guard current !== lastReportedScene else { return }
            lastReportedScene = current
            onResolve?(current)
        }
    }
}

/// Cross-window drag payload for dragging reading passages or assistant replies into another
/// window's composer as structured citations/quotes, while preserving plain text for external apps.
enum CrossWindowDragPayload: Codable, Equatable, Sendable {
    case readingCitation(ReadingCitation)
    case quotedReply(text: String, speaker: String?, origin: QuoteOrigin? = nil)

    static let jsonEnvelopeMagic = "fugue.crossWindowDrag.v1"

    private struct Envelope: Codable {
        let magic: String
        let payload: CrossWindowDragPayload
    }

    // The structured representation is only needed inside this process. Resolve a
    // random capability against bounded local state instead of loading arbitrary
    // JSON bytes supplied by another app through NSItemProvider.
    @MainActor private static var localPayloads: [String: (payload: CrossWindowDragPayload, expires: Date)] = [:]
    private static let localPayloadPrefix = "fugue-drag-"
    private static let maximumLocalPayloads = 64
    private static let localPayloadLifetime: TimeInterval = 10 * 60

    @MainActor
    private static func pruneLocalPayloads(now: Date = Date()) {
        localPayloads = localPayloads.filter { $0.value.expires > now }
        while localPayloads.count >= maximumLocalPayloads,
              let oldest = localPayloads.min(by: { $0.value.expires < $1.value.expires })?.key {
            localPayloads.removeValue(forKey: oldest)
        }
    }

    var plainTextFallback: String {
        switch self {
        case .readingCitation(let citation):
            return citation.excerpt
        case .quotedReply(let text, _, _):
            return text
        }
    }

    func encodeEnvelope() throws -> Data {
        try JSONEncoder().encode(Envelope(magic: Self.jsonEnvelopeMagic, payload: self))
    }

    static func decodeEnvelope(from data: Data) -> CrossWindowDragPayload? {
        guard let decoded = try? JSONDecoder().decode(Envelope.self, from: data),
              decoded.magic == jsonEnvelopeMagic else {
            return nil
        }
        return decoded.payload
    }

    @MainActor
    func makeItemProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        Self.pruneLocalPayloads()
        let token = Self.localPayloadPrefix + UUID().uuidString
        Self.localPayloads[token] = (self, Date().addingTimeInterval(Self.localPayloadLifetime))
        provider.suggestedName = token
        provider.registerDataRepresentation(forTypeIdentifier: UTType.json.identifier, visibility: .ownProcess) { completion in
            completion(Data(), nil)
            return nil
        }
        let text = plainTextFallback
        if !text.isEmpty {
            provider.registerObject(text as NSString, visibility: .all)
        }
        return provider
    }

    @MainActor
    static func hasLocalPayload(from provider: NSItemProvider) -> Bool {
        guard provider.hasItemConformingToTypeIdentifier(UTType.json.identifier),
              let token = provider.suggestedName, token.hasPrefix(localPayloadPrefix),
              let entry = localPayloads[token] else { return false }
        guard entry.expires > Date() else {
            localPayloads.removeValue(forKey: token)
            return false
        }
        return true
    }

    @MainActor
    static func loadIfPresent(from provider: NSItemProvider) async -> CrossWindowDragPayload? {
        guard hasLocalPayload(from: provider), let token = provider.suggestedName else { return nil }
        return localPayloads[token]?.payload
    }
}
