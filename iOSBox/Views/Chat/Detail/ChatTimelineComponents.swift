import SwiftData
import SwiftUI
import UIKit
import FugueCore

struct StreamingAutoScroller: View {
    let session: ConversationSession
    let proxy: ScrollViewProxy
    let isEnabled: Bool

    @State private var lastScrollTime: ContinuousClock.Instant = .now - .seconds(1)
    @State private var trailingTask: Task<Void, Never>?

    var body: some View {
        Color.clear
            .onChange(of: session.activeStreamLength) { _, newValue in
                guard isEnabled else {
                    trailingTask?.cancel()
                    return
                }
                let now = ContinuousClock.now
                if newValue == 0 || lastScrollTime.duration(to: now) >= .milliseconds(75) {
                    trailingTask?.cancel()
                    lastScrollTime = now
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                } else if trailingTask == nil {
                    trailingTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(75))
                        defer { trailingTask = nil }
                        guard !Task.isCancelled, isEnabled else { return }
                        lastScrollTime = .now
                        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                    }
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { trailingTask?.cancel() }
            }
            .onDisappear { trailingTask?.cancel() }
    }
}

struct ChatTopicScrubberOverlay: View {
    let milestones: [ChatTopicScrubberView.PromptMilestone]
    let hidesWhenAdjacentToVerticalToolbar: Bool
    let openDirectory: () -> Void
    let onSelectMilestone: (UUID) -> Void

    var body: some View {
        if #available(iOS 27.1, *) {
            VerticalToolbarAwareScrubberOverlay(
                milestones: milestones,
                hidesWhenAdjacentToVerticalToolbar: hidesWhenAdjacentToVerticalToolbar,
                openDirectory: openDirectory,
                onSelectMilestone: onSelectMilestone
            )
        } else {
            ChatTopicScrubberView(
                milestones: milestones,
                openDirectory: openDirectory,
                onSelectMilestone: onSelectMilestone
            )
            .frame(maxHeight: .infinity, alignment: .center)
            .padding(.trailing, 2)
        }
    }
}

@available(iOS 27.1, *)
struct VerticalToolbarAwareScrubberOverlay: View {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge
    let milestones: [ChatTopicScrubberView.PromptMilestone]
    let hidesWhenAdjacentToVerticalToolbar: Bool
    let openDirectory: () -> Void
    let onSelectMilestone: (UUID) -> Void

    var body: some View {
        let adjacentToTrailingToolbar = toolbarVerticalEdge == .trailing
        if !(adjacentToTrailingToolbar && hidesWhenAdjacentToVerticalToolbar) {
            ChatTopicScrubberView(
                milestones: milestones,
                openDirectory: openDirectory,
                onSelectMilestone: onSelectMilestone
            )
            .frame(maxHeight: .infinity, alignment: .center)
            .padding(.trailing, adjacentToTrailingToolbar ? 10 : 2)
        }
    }
}

/// Keep new action closures outside the content that builds the Markdown tree.
/// Each mounted row owns its callbacks and one immutable set of rendering inputs.
struct TimelineMessageRow: View {
    let message: ChatMessage
    var branchSiblings: [ChatMessage] = []
    var availableRegenerationTargets: [ResolvedModelTarget] = []
    let actions: MessageRowActions
    let conversationID: UUID
    var showsPromptActions = true
    @State private var relay = TimelineActionRelay()

    var body: some View {
        Content(input: relay.input(
            message: message,
            siblings: branchSiblings,
            targets: availableRegenerationTargets,
            actions: actions,
            conversationID: conversationID,
            showsPromptActions: showsPromptActions
        ))
    }

    private struct Content: View {
        let input: TimelineActionRelay.Input

        var body: some View {
            MessageRowView(
                message: input.message,
                branchSiblings: input.siblings,
                availableRegenerationTargets: input.targets,
                actions: input.actions,
                conversationID: input.conversationID,
                showsPromptActions: input.showsPromptActions
            )
        }
    }
}

@MainActor
final class TimelineActionRelay {
    final class Input {
        let message: ChatMessage
        let siblings: [ChatMessage]
        let targets: [ResolvedModelTarget]
        let actions: MessageRowActions
        let conversationID: UUID
        let showsPromptActions: Bool

        init(message: ChatMessage, siblings: [ChatMessage], targets: [ResolvedModelTarget],
             actions: MessageRowActions, conversationID: UUID, showsPromptActions: Bool) {
            self.message = message
            self.siblings = siblings
            self.targets = targets
            self.actions = actions
            self.conversationID = conversationID
            self.showsPromptActions = showsPromptActions
        }
    }

    // Cache references, not rendered text. SwiftData changes still invalidate the
    // message view directly, and a replacement model with the same ID must rebind.
    private var lastInput: Input?

    func input(message: ChatMessage, siblings: [ChatMessage], targets: [ResolvedModelTarget],
               actions: MessageRowActions, conversationID: UUID, showsPromptActions: Bool) -> Input {
        let handlers = bind(actions)
        if let lastInput, lastInput.message === message,
           lastInput.conversationID == conversationID, lastInput.showsPromptActions == showsPromptActions,
           lastInput.siblings.elementsEqual(siblings, by: { $0 === $1 }), lastInput.targets == targets {
            return lastInput
        }
        let input = Input(message: message, siblings: siblings, targets: targets,
                          actions: handlers, conversationID: conversationID, showsPromptActions: showsPromptActions)
        lastInput = input
        return input
    }

    private var current = MessageRowActions()
    private var forwarded = MessageRowActions()
    private(set) var availability: UInt = 0

    func bind(_ actions: MessageRowActions) -> MessageRowActions {
        let previous = availability
        current = actions
        bind(\.onPresentSheet)
        bind(\.onPresentAlert)
        bind(\.onOpenQuoteOrigin)
        bind(\.onOpenCitation)
        bind(\.onSwitchBranch)
        bind(\.onSelectRevision)
        bind(\.onRegenerate)
        bind(\.onRegenerateWithCurrentModel)
        bind(\.onRegenerateWithOverride)
        bind(\.onContinueGeneration)
        bind(\.onEditAndResend)
        bind(\.onQuote)
        bind(\.onToggleBookmark)
        bind(\.onMarkStageConclusion)
        bind(\.onToggleExcludeFromContext)
        bind(\.onForkConversation)
        bind(\.onMentionMember)
        bind(\.onDeleteMessage)
        bind(\.onToggleSpeak)
        if previous != availability { lastInput = nil }
        return forwarded
    }

    private func bind(_ key: WritableKeyPath<MessageRowActions, (@MainActor () -> Void)?>) {
        guard (current[keyPath: key] == nil) != (forwarded[keyPath: key] == nil) else { return }
        availability &+= 1
        if current[keyPath: key] == nil {
            forwarded[keyPath: key] = nil
        } else {
            forwarded[keyPath: key] = { [weak self] in self?.current[keyPath: key]?() }
        }
    }

    private func bind<Value>(_ key: WritableKeyPath<MessageRowActions, (@MainActor (Value) -> Void)?>) {
        guard (current[keyPath: key] == nil) != (forwarded[keyPath: key] == nil) else { return }
        availability &+= 1
        if current[keyPath: key] == nil {
            forwarded[keyPath: key] = nil
        } else {
            forwarded[keyPath: key] = { [weak self] value in self?.current[keyPath: key]?(value) }
        }
    }
}
