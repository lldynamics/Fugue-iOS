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

    @ViewBuilder var practiceTimeline: some View {
        VStack(spacing: 0) {
            if let checkpoint = conversation.assistanceSettings.studyCheckpoint {
                StudyPracticeHeader(chat: conversation, checkpoint: checkpoint) {
                    let current = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !current.isEmpty { return current }
                    return PromptAssembler.eligiblePromptContext(activeMessages).last { $0.role == .user && !$0.content.isEmpty }?.content
                }
                Divider()
            }
            timelineAndComposer
        }
    }

    var timelineFooter: some View {
        VStack(spacing: 0) {
            if let clearedHistory { undoClearBar(clearedHistory) }
            if let pending = session.pendingApproval { webpageApprovalBar(pending) }
            if conversation.isGroupMode {
                Text(String(localized: "历史圆桌只供查看。可从右上角菜单分享与导出。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, DS.Spacing.md)
                    .padding(.vertical, DS.Spacing.sm)
                    .accessibilityIdentifier("chat.archivedRoundtable")
            } else {
                composer(writingFirst: false)
            }
        }
    }
    func dismissUndoIfRestored() {
        guard let saved = clearedHistory, conversation.messages.count >= saved.messages.count else { return }
        let currentIDs = Set(conversation.messages.map(\.id))
        if saved.messages.allSatisfy({ currentIDs.contains($0.id) }) { clearedHistory = nil }
    }

    func undoClearBar(_ saved: ConversationBackup) -> some View {
        HStack {
            Text("已清空 \(saved.messages.count) 条消息").font(.footnote)
            Spacer()
            Button("撤销清空") {
                do {
                    try BackupService.undoClear(saved, in: modelContext)
                    clearedHistory = nil
                    SpotlightIndexService.shared.indexConversation(conversation)
                } catch { presentHistoryError(error.localizedDescription) }
            }
            .disabled(session.isGenerating)
            Button { clearedHistory = nil } label: { Image(systemName: "xmark") }
                .accessibilityLabel("关闭")
        }
        .padding(.horizontal)
        .padding(.vertical, DS.Spacing.xs)
        .background(.ultraThinMaterial)
    }

    var missingKeyCard: some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "key.fill")
                .foregroundStyle(DS.StatusText.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("尚未连接可用于本次对话的模型")
                    .font(.footnote.weight(.semibold))
                Text(canPickConnectedModel ? String(localized: "请选择用于本次对话的已启用模型。") : String(localized: "选择服务商并验证模型连接，完成后可以继续编辑这份草稿。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(canPickConnectedModel ? String(localized: "选择模型") : String(localized: "去配置")) { beginModelSetup() }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
        }
        .dsCard(cornerRadius: DS.Radius.md, fill: DS.StatusText.warning.opacity(0.10), borderColor: DS.StatusText.warning.opacity(0.22), padding: DS.Spacing.md)
    }

    func partialUnreadyCard(_ warning: String) -> some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DS.StatusText.warning)
            Text(warning)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if !conversation.isGroupMode {
                Button("调整") {
                    beginModelSetup()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .dsCard(cornerRadius: DS.Radius.md, fill: DS.StatusText.warning.opacity(0.08), borderColor: DS.StatusText.warning.opacity(0.20), padding: DS.Spacing.md)
    }

    var emptyWelcomeView: some View {
        let friend = conversation.activeBookFriend
        let compact = usesPhoneWorkspace && inputFocused && friend == nil && !conversation.isGroupMode
        return VStack(spacing: compact ? DS.Spacing.sm : DS.Spacing.lg) {
            if friend == nil && !conversation.isGroupMode && Conversation.isDefaultTitle(conversation.title) {
                FugueSealMark(character: "夜", size: compact ? 40 : 56, theme: theme)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                        .fill(theme.softFill)
                        .frame(width: 64, height: 64)
                    AssistantEmojiIcon(emoji: conversation.assistantEmoji, font: .system(size: 34))
                        .frame(width: 64, height: 64)
                }
                .accessibilityHidden(true)
            }

            VStack(spacing: DS.Spacing.xs) {
                Text(
                    friend?.byline ?? (conversation.isGroupMode
                        ? conversation.title
                        : String(localized: "今晚想推演什么问题？"))
                )
                .font(.system(.title3, design: preferences.literarySerifBody ? .serif : .default).weight(.bold))

                if !compact {
                    Text(
                        friend.map { String(localized: "和《\($0.bookTitle)》中的\($0.name)聊聊天。") }
                            ?? String(localized: "支持随时在底部切换不同服务商的模型接力回答，也可发送图片与 PDF 文档。")
                    )
                    .font(.footnote)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                }
            }

            if conversation.isGroupMode && !conversation.groupMembers.isEmpty {
                FlowGroupRosterPreview(members: conversation.groupMembers)
            }

            VStack(spacing: DS.Spacing.sm) {
                if friend != nil {
                    quickSuggestionButton(String(localized: "你好，可以讲讲你的故事吗？"))
                    quickSuggestionButton(String(localized: "遇到难以决定的事时，你会怎么做？"))
                } else {
                    let examples = welcomeExamples
                    ForEach(examples.prefix(compact ? 2 : examples.count), id: \.self) { example in
                        quickSuggestionButton(example)
                    }
                    if compact {
                        Button {
                            inputFocused = false
                        } label: {
                            Label("更多示例", systemImage: "chevron.down")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(theme.readableText)
                                .frame(minHeight: DS.TouchTarget.minimum)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("chat.welcome.more")
                    }
                }
            }
            .padding(.top, DS.Spacing.xxs)
        }
    }

    private var welcomeExamples: [String] {
        if preferences.simpleDailyMode {
            return [
                String(localized: "帮我把这段零散会议记录整理成结论与待办行动项（含明确日期）"),
                String(localized: "帮我针对这条工作消息起草正式、温和、简短 3 版纯文本回复"),
                String(localized: "把本周工作碎片记录提炼成重点突出、带量化结果的周报"),
                String(localized: "用大白话帮我审一下这份合同/账单里的费用、违约和避坑条款")
            ]
        }
        return [
            String(localized: "帮我把这段学习笔记整理成三个要点"),
            String(localized: "用通俗的话解释这段文字"),
            String(localized: "帮我润色这段文字，保留原意"),
            String(localized: "帮我制定一周学习计划")
        ]
    }

    func quickSuggestionButton(_ prompt: String) -> some View {
        Button {
            guard draft.isLoaded, !draft.isDeleted else { return }
            draft.text = draft.text.isEmpty ? prompt : draft.text + "\n" + prompt
            draft.flushForTransition()
            inputFocused = true
        } label: {
            HStack(spacing: DS.Spacing.sm) {
                Text(prompt)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "arrow.up.left")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}

struct FlowGroupRosterPreview: View {
    let members: [GroupMember]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DS.Spacing.sm) {
                ForEach(members) { member in
                    HStack(spacing: DS.Spacing.xs) {
                        Text(member.avatarEmoji)
                            .font(.subheadline)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(member.displayLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(member.isMuted ? .secondary : .primary)
                            Text(member.target.modelDisplayName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, DS.Spacing.xs)
                    .background(Color(hex: member.accentHex).opacity(0.11), in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                            .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                    )
                }
            }
            .padding(.horizontal, DS.Spacing.lg)
        }
    }
}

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

private struct ChatTopicScrubberOverlay: View {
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
private struct VerticalToolbarAwareScrubberOverlay: View {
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
private struct TimelineMessageRow: View {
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
