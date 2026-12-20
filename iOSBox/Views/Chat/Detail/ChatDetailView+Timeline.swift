import SwiftData
import SwiftUI
import UIKit
import FugueCore

/// Read when opening search or rebuilding the message window. Moving the viewport alone
/// does not change any row, so recording its position must not invalidate the timeline.
@MainActor
final class TimelineReadingPosition {
    var messageID: UUID?
    var compactOpening = false
    var viewportHeight: CGFloat = 0
    private var visibleRows = Set<UUID>()
    private var recoveredRequest: Int?

    func setVisible(_ id: UUID, _ visible: Bool) {
        if visible { visibleRows.insert(id) }
        else { visibleRows.remove(id) }
    }

    func rememberTopRow(in items: ArraySlice<ChatMessage>) {
        if let first = items.first(where: { visibleRows.contains($0.id) }) {
            messageID = first.id
        }
    }

    /// A lazy stack can finish resizing a split pane with a valid offset but no
    /// visible rows. Recreate it once at its settled width, never in a loop.
    func recoverBlankOpening(after request: Int) -> Int? {
        guard viewportHeight > 0, visibleRows.isEmpty, recoveredRequest != request else { return nil }
        let next = request &+ 1
        guard recoveredRequest != next else { return nil }
        recoveredRequest = next
        return next
    }
}

private struct TimelineTailKey: Equatable {
    let request: Int
    let width: UserInterfaceSizeClass?
}

enum LatestButtonPlacement: PreferenceKey {
    case timeline(Anchor<CGRect>)
    case suggestions(Anchor<CGPoint>)

    static var defaultValue: Self? { nil }

    static func reduce(value: inout Self?, nextValue: () -> Self?) {
        if let next = nextValue() { value = next }
    }
}

extension ChatDetailView {
    @ViewBuilder var timelineAndComposer: some View {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-ui-test-workspaces"),
           ProcessInfo.processInfo.arguments.contains("-ui-test-long-timeline"),
           let kind = TimelineOutputKind(arguments: ProcessInfo.processInfo.arguments) {
            TimelineOutputFixture(kind: kind, chat: conversation) { voice in
                conversationTimeline(voice: voice)
            }
        } else { conversationTimeline() }
        #else
        conversationTimeline()
        #endif
    }

    func conversationTimeline(voice: LiveVoiceRuntime? = nil) -> some View {
        // Completed turns are already in SwiftData while their live captions are still visible.
        let callIDs = Set(voice?.transcript.lines.map(\.id) ?? [])
        let snapshot = session.snapshot(for: conversation, hiddenCallIDs: callIDs)
        let page = pendingScrollMessageID.map(ConversationTimelineSnapshot.Page.startingAt) ?? timelinePage
        let pageItems = snapshot.windowedEntries(page, openingLimit: openingPageLimit)
        let longTimeline = !usesPhoneWorkspace && voice == nil && snapshot.activeMessages.count > ConversationTimelineSnapshot.pageSize
        let isOpeningTail = openingPageLimit < ConversationTimelineSnapshot.pageSize && longTimeline && page == .latest
        let prepareReplies = longTimeline && UIDevice.current.userInterfaceIdiom == .pad
        let items = isOpeningTail ? pageItems.suffix(openingPageLimit) : pageItems
        // Keep the layout chosen on the first drag even if a stream finishes mid-gesture.
        let measureTogether = prepareReplies && items.count <= ConversationTimelineSnapshot.openingPageSize &&
            (isOpeningTail ? ConversationTimelineSnapshot.hasCompactOpening(items) : timelineReadingPosition.compactOpening)
        let canPrepare = prepareReplies && !measureTogether && !isUserScrolling && !inputFocused && scenePhase == .active
        let hiddenEarlier = items.startIndex
        let hiddenLater = snapshot.activeMessages.endIndex - items.endIndex
        let bottomMargin: CGFloat = usesPhoneWorkspace ? 10 : 24
        let anchorMargin = prepareReplies && hiddenLater == 0 ? bottomMargin : 0
        let promptMilestones = snapshot.promptMilestones

        // Returning to a rich iPad conversation can land on the bottom marker with
        // no rows mounted. On a rebuilt opening page, measure the last two rows
        // alongside the marker. Keep the same partition through the first drag.
        let measureTail = prepareReplies && latestRequest != 0 && !measureTogether &&
            items.count <= ConversationTimelineSnapshot.openingPageSize
        let fixedRows = items.suffix(measureTail ? 2 : 0)
        let tail = TimelineTailKey(request: latestRequest, width: horizontalSizeClass)
        let rows = timelineRows(items.dropLast(fixedRows.count), snapshot: snapshot)
        return ScrollViewReader { proxy in
            let timeline = ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    timelineStack(measureTogether: measureTogether, measureTail: measureTail) {
                        if hiddenEarlier > 0, let edge = items.first {
                            timelinePageButton(Text("加载更早的 \(hiddenEarlier) 条消息"), icon: "arrow.up", identifier: "chat.earlierPage") {
                                turnTimelinePage(.endingAt(edge.id), edge: edge, anchor: .bottom, proxy: proxy)
                            }
                            // At the bottom anchor, the top paging button is visible if the whole
                            // opening page fits. The lazy stack's initial height can be an underestimate.
                            .onScrollVisibilityChange(threshold: 1) { visible in
                                if visible && isOpeningTail && !isUserScrolling && isPinnedToBottom {
                                    openingPageLimit = snapshot.extendingOpeningPage(items).count
                                }
                            }
                        }

                        if voice == nil && needsAPIKeyBanner && conversation.readingVolumeID == nil && (!usesPhoneWorkspace || conversation.isGroupMode) {
                            missingKeyCard
                        } else if let unreadyPeerSummary {
                            partialUnreadyCard(unreadyPeerSummary)
                        }

                        if items.isEmpty && (voice != nil || conversation.assistanceSettings.studyCheckpoint != nil) {
                            EmptyView()
                        } else if items.isEmpty && conversation.readingVolumeID != nil {
                            Text("可以就原文提问，也可以长按段落引用。")
                                .foregroundStyle(.secondary).padding()
                        } else if items.isEmpty {
                            emptyWelcomeView
                                .padding(.top, 36)
                        } else {
                            rows
                                .environment(\.replyTextReserve, prepareReplies ? replyTextReserve : nil)
                                .disabled(voice != nil)
                        }
                    } tail: {
                        if !fixedRows.isEmpty {
                            timelineRows(fixedRows, snapshot: snapshot)
                                .environment(\.replyTextReserve, replyTextReserve)
                        }
                        if hiddenLater > 0, let edge = items.last {
                            timelinePageButton(Text("加载更晚的 \(hiddenLater) 条消息"), icon: "arrow.down", identifier: "chat.laterPage") {
                                turnTimelinePage(.startingAt(edge.id), edge: edge, anchor: .top, proxy: proxy)
                            }
                        } else {
                            if let voice {
                                LiveTranscriptSection(transcript: voice.transcript)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Color.clear
                                .frame(height: 4)
                                // Include the reading margin in the destination of scrollTo.
                                .padding(.bottom, anchorMargin)
                                .id("BOTTOM_ANCHOR")
                        }
                    }
                    .scrollTargetLayout()
                    .frame(maxWidth: horizontalSizeClass == .regular ? 820 : .infinity)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, DS.Spacing.lg)
                    .padding(.top, DS.Spacing.md)
                    .padding(.bottom, bottomMargin - anchorMargin)
                }
                // An explicit return from a different page must discard its old offset.
                .id(latestRequest)
                // A linked page starts near its target. Avoid a full bottom-to-top jump as lazy rows settle.
                .defaultScrollAnchor(pendingScrollMessageID == nil ? .bottom : .top, for: .initialOffset)
                .defaultScrollAnchor(isPinnedToBottom ? .bottom : nil, for: .sizeChanges)
                .defaultScrollAnchor(voice == nil ? .top : .bottom, for: .alignment)
                .accessibilityIdentifier("chat.timeline")
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: voice?.transcript.lines.last?.text, initial: true) {
                    if voice != nil && isPinnedToBottom && !isUserScrolling { proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom) }
                }
                .onChange(of: horizontalSizeClass) { old, new in
                    // With the keyboard up, folding can leave the lazy list's visible
                    // replies out of the accessibility tree. Refresh only the pinned
                    // list, keeping the focused composer and any reading position intact.
                    guard old == .regular, new == .compact, UIDevice.current.userInterfaceIdiom == .phone,
                          voice == nil, inputFocused, isPinnedToBottom, !isUserScrolling,
                          timelinePage == .latest, pendingScrollMessageID == nil, !items.isEmpty else { return }
                    latestRequest &+= 1
                }
                .task(id: horizontalSizeClass) {
                    // A fold can replace the active display after the first width change.
                    guard UIDevice.current.userInterfaceIdiom == .phone, !isPinnedToBottom,
                          !isUserScrolling, pendingScrollMessageID == nil,
                          let id = timelineReadingPosition.messageID,
                          let anchor = snapshot.scrollAnchor(for: id) else { return }
                    for delay in [80, 200, 280] {
                        do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                        guard !isPinnedToBottom, !isUserScrolling, pendingScrollMessageID == nil,
                              timelineReadingPosition.messageID == id else { return }
                        proxy.scrollTo(anchor, anchor: .top)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { old, new in
                    guard old > 0, new > 0, abs(old - new) > 1,
                          !isUserScrolling, pendingScrollMessageID == nil else { return }
                    if isPinnedToBottom && hiddenLater == 0 {
                        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                    } else if let id = timelineReadingPosition.messageID, let anchor = snapshot.scrollAnchor(for: id) {
                        proxy.scrollTo(anchor, anchor: .top)
                    }
                }
                .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { old, new in
                    timelineReadingPosition.viewportHeight = new
                    // Keep the tail visible when a keyboard or suggestions reduce the viewport.
                    guard voice == nil, new > 0, new < old, isPinnedToBottom, !isUserScrolling,
                          pendingScrollMessageID == nil, hiddenLater == 0 else { return }
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.visibleRect.maxY >= geometry.contentSize.height - 4
                } action: { _, nearBottom in
                    if isUserScrolling { isPinnedToBottom = nearBottom && hiddenLater == 0 }
                }
                .onScrollPhaseChange { _, newPhase, context in
                    if newPhase == .interacting {
                        if isPinnedToBottom || timelinePage == .latest, let id = items.first?.id {
                            // Keep the same rows under the finger, including if a reply arrives mid-drag.
                            timelineReadingPosition.compactOpening = measureTogether
                            timelinePage = isOpeningTail ? .readingOpeningPage(id) : .startingAt(id)
                        }
                        isPinnedToBottom = false
                    } else if newPhase == .idle && isUserScrolling {
                        timelineReadingPosition.rememberTopRow(in: items)
                        let geometry = context.geometry
                        isPinnedToBottom = hiddenLater == 0 && geometry.visibleRect.maxY >= geometry.contentSize.height - 4
                        if case .readingOpeningPage = timelinePage, !isPinnedToBottom,
                           pendingScrollMessageID == nil, hiddenEarlier > 0,
                           geometry.visibleRect.minY <= 44, let first = items.first {
                            let expanded = snapshot.extendingOpeningPage(items)
                            if let start = expanded.first {
                                let next: ConversationTimelineSnapshot.Page = expanded.count == ConversationTimelineSnapshot.pageSize
                                    ? .startingAt(start.id) : .readingOpeningPage(start.id)
                                turnTimelinePage(next, edge: first, anchor: .top, proxy: proxy, limit: expanded.count)
                            }
                        }
                    }
                    isUserScrolling = newPhase == .tracking || newPhase == .interacting || newPhase == .decelerating
                }
                .background {
                    StreamingAutoScroller(session: session, proxy: proxy, isEnabled: isPinnedToBottom && !isUserScrolling)
                }
                .onChange(of: isPinnedToBottom) { _, pinned in
                    if pinned { timelinePage = .latest }
                }
                .onChange(of: openingPageLimit) { old, new in
                    guard new > old, isPinnedToBottom, !isUserScrolling,
                          pendingScrollMessageID == nil, timelinePage == .latest else { return }
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
                .onChange(of: snapshot.totalMessageCount) { _, _ in
                    dismissUndoIfRestored()
                    guard isPinnedToBottom, !isUserScrolling, pendingScrollMessageID == nil else { return }
                    DS.Motion.withAccessibleAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                    }
                }
                .task(id: isPinnedToBottom && hiddenLater == 0 ? tail : nil) {
                    // A lazy stack revises its estimated height as rows become visible.
                    // Stop correcting immediately on a drag or a jump to a source.
                    for delay in [0, 80, 200, 280] {
                        try? await Task.sleep(for: .milliseconds(delay))
                        guard !Task.isCancelled, isPinnedToBottom, !isUserScrolling,
                              hiddenLater == 0, pendingScrollMessageID == nil,
                              timelinePage == .latest, !items.isEmpty else { return }
                        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                    }
                    // The normal anchor passes have finished. A blank lazy opening
                    // needs a fresh layout, not a larger page of expensive replies.
                    if prepareReplies && isOpeningTail && !measureTogether,
                       !inputFocused, scenePhase == .active, !session.isGenerating,
                       let next = timelineReadingPosition.recoverBlankOpening(after: latestRequest) {
                        latestRequest = next
                    }
                }
                .task(id: canPrepare ? items.first?.id : nil) {
                    guard canPrepare else { return }
                    // Let the initial bottom anchor and any ongoing gesture settle.
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    await replyTextReserve.prepare()
                    guard !Task.isCancelled else { return }
                    let anchor = isPinnedToBottom ? nil : timelineReadingPosition.messageID
                    let sources = MarkdownHistoryPreparation.sources(in: items, through: anchor)
                    await MarkdownHistoryPreparation.prepare(sources, bodySize: replyBodySize * preferences.fontScale,
                                                             colorScheme: colorScheme)
                }
                // External links can arrive before the foreground transition restores the scroll insets.
                .task(id: scenePhase == .active ? pendingScrollMessageID : nil) {
                    guard scenePhase == .active, let id = pendingScrollMessageID else { return }
                    openingPageLimit = ConversationTimelineSnapshot.pageSize
                    guard let anchor = snapshot.scrollAnchor(for: id) else {
                        pendingScrollMessageID = nil
                        if timelinePage == .latest { isPinnedToBottom = true }
                        return
                    }
                    timelinePage = .startingAt(id)
                    timelineReadingPosition.messageID = id
                    isPinnedToBottom = false
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(anchor, anchor: .top)
                    pendingScrollMessageID = nil
                }

                if voice == nil && !inputFocused && promptMilestones.count >= 3 {
                    ChatTopicScrubberOverlay(
                        milestones: promptMilestones,
                        hidesWhenAdjacentToVerticalToolbar: hasInlineBook && readingSplitLayout == .split,
                        openDirectory: { presentSheet(.questionDirectory) },
                        onSelectMilestone: { targetMessageID in
                            timelineReadingPosition.messageID = targetMessageID
                            isPinnedToBottom = false
                            pendingScrollMessageID = targetMessageID
                        }
                    )
                }
            }

            // Keep a single return button and position it in the suggestion strip when available.
            VStack(spacing: 0) {
                timeline
                    .anchorPreference(key: LatestButtonPlacement.self, value: .bounds) { .timeline($0) }
                if voice == nil {
                    timelineFooter
                        .background(DS.Surface.canvas)
                        .overlay(alignment: .top) { Divider().accessibilityHidden(true) }
                }
            }
            .overlayPreferenceValue(LatestButtonPlacement.self) { placement in
                if !isPinnedToBottom && !items.isEmpty, let placement {
                    GeometryReader { proxy in
                        switch placement {
                        case .suggestions(let anchor):
                            let center = proxy[anchor]
                            latestButton.position(center)
                        case .timeline(let anchor):
                            latestButton
                                .padding(.trailing, 30)
                                .padding(.bottom, 14)
                                .frame(width: proxy.size.width, height: proxy[anchor].height, alignment: .bottomTrailing)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func timelineStack<Content: View, Tail: View>(
        measureTogether: Bool, measureTail: Bool,
        @ViewBuilder content: () -> Content, @ViewBuilder tail: () -> Tail
    ) -> some View {
        if measureTogether {
            VStack(spacing: 18) {
                content()
                tail()
            }
        } else if measureTail {
            VStack(spacing: 18) {
                LazyVStack(spacing: 18, content: content)
                tail()
            }
        } else {
            LazyVStack(spacing: 18) {
                content()
                tail()
            }
        }
    }

    private var latestButton: some View {
        Button {
            pendingScrollMessageID = nil
            timelinePage = .latest
            timelineReadingPosition.messageID = nil
            openingPageLimit = ConversationTimelineSnapshot.openingPageSize
            isPinnedToBottom = true
            latestRequest &+= 1
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.down")
                    .font(.caption.weight(.bold))
                if session.isGenerating {
                    Text("最新输出")
                        .font(.caption.weight(.semibold))
                }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.sm)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
        .contentShape(Rectangle())
        .accessibilityLabel("最新输出")
        .accessibilityIdentifier("chat.latest")
    }

    private func timelinePageButton(_ title: Text, icon: String, identifier: String,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { title } icon: { Image(systemName: icon) }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.vertical, 6)
                .background(DS.Surface.subtle, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    private func turnTimelinePage(_ page: ConversationTimelineSnapshot.Page, edge: ChatMessage,
                                  anchor: UnitPoint, proxy: ScrollViewProxy,
                                  limit: Int = ConversationTimelineSnapshot.pageSize) {
        openingPageLimit = limit
        isPinnedToBottom = false
        timelinePage = page
        timelineReadingPosition.messageID = edge.id
        Task { @MainActor in
            await Task.yield()
            guard timelinePage == page, !isPinnedToBottom, pendingScrollMessageID == nil else { return }
            proxy.scrollTo(edge.id.uuidString, anchor: anchor)
        }
    }

    private func timelineRows(_ items: ArraySlice<ChatMessage>, snapshot: ConversationTimelineSnapshot) -> some View {
        let siblingsByID = snapshot.branchSiblingsByID
        let latestPromptID = snapshot.latestUserPromptID
        let targets = items.isEmpty ? [] : availableTargets
        let generating = session.isGenerating
        // The lazy stack must be able to find a row that is no longer mounted.
        // Use the same ID type for the collection, the row and the scroll proxy.
        return ForEach(items, id: \.id.uuidString) { message in
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                let comparison = message.comparisonGroupID != nil
                if comparison && message.role == .assistant {
                    historicalComparisonBadge(selected: message.isSelectedInGroup)
                }
                TimelineMessageRow(
                    message: message,
                    branchSiblings: comparison ? [] : siblingsByID[message.id] ?? [message],
                    availableRegenerationTargets: comparison ? [] : targets,
                    actions: messageActions(for: message, isGenerating: generating),
                    conversationID: conversation.id,
                    showsPromptActions: comparison || message.role != .user || message.id == latestPromptID
                )
                if comparison {
                    ForEach(message.assistanceMetadata.arenaDecisions?.filter { $0.isDeleted != true } ?? []) { decision in
                        if !decision.reason.isEmpty { Text(verbatim: decision.reason).textSelection(.enabled) }
                        if !decision.tags.isEmpty { Text(verbatim: decision.tags.joined(separator: " · ")).font(.caption) }
                    }
                }
            }
            .id(message.id.uuidString)
            .onScrollVisibilityChange(threshold: 0.05) { visible in
                timelineReadingPosition.setVisible(message.id, visible)
            }
            .onDisappear { timelineReadingPosition.setVisible(message.id, false) }
        }
    }

    private func historicalComparisonBadge(selected: Bool) -> some View {
        Label {
            if selected {
                Text("历史对比 · 已标记采纳")
            } else {
                Text("历史对比 · 未标记采纳")
            }
        } icon: {
            Image(systemName: selected ? "checkmark.circle" : "circle")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier(selected ? "chat.comparisonSelected" : "chat.comparisonAlternative")
    }

}
