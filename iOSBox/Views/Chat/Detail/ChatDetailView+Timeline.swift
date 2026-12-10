import SwiftData
import SwiftUI
import UIKit

/// Read when opening search or rebuilding the message window. Moving the viewport alone
/// does not change any row, so recording its position must not invalidate the timeline.
@MainActor
final class TimelineReadingPosition {
    var messageID: UUID?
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
        let pageItems = snapshot.windowedEntries(page)
        let isOpeningTail = !expandedOpeningPage && !usesPhoneWorkspace && voice == nil &&
            page == .latest && snapshot.allEntries.count > ConversationTimelineSnapshot.pageSize
        let items = isOpeningTail ? pageItems.suffix(ConversationTimelineSnapshot.openingPageSize) : pageItems
        let hiddenEarlier = items.startIndex
        let hiddenLater = snapshot.allEntries.endIndex - items.endIndex
        let promptMilestones = snapshot.promptMilestones

        let rows = timelineRows(items, snapshot: snapshot)
        return ScrollViewReader { proxy in
            let timeline = ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(spacing: 18) {
                        if hiddenEarlier > 0, let edge = items.first, let id = edge.firstMessageID {
                            timelinePageButton(Text("加载更早的 \(hiddenEarlier) 条消息"), icon: "arrow.up", identifier: "chat.earlierPage") {
                                turnTimelinePage(.endingAt(id), edge: edge, anchor: .bottom, proxy: proxy)
                            }
                            // At the bottom anchor, the top paging button is visible if the whole
                            // opening page fits. The lazy stack's initial height can be an underestimate.
                            .onScrollVisibilityChange(threshold: 1) { visible in
                                if visible && isOpeningTail && !isUserScrolling {
                                    expandedOpeningPage = true
                                }
                            }
                        }

                        if voice == nil && needsAPIKeyBanner && conversation.readingVolumeID == nil && (!usesPhoneWorkspace || conversation.isGroupMode || conversation.isArenaMode) {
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
                                .disabled(voice != nil)
                        }
                        if hiddenLater > 0, let edge = items.last, let id = edge.firstMessageID {
                            timelinePageButton(Text("加载更晚的 \(hiddenLater) 条消息"), icon: "arrow.down", identifier: "chat.laterPage") {
                                turnTimelinePage(.startingAt(id), edge: edge, anchor: .top, proxy: proxy)
                            }
                        } else {
                            if let voice {
                                LiveTranscriptSection(transcript: voice.transcript)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Color.clear
                                .frame(height: 4)
                                .id("BOTTOM_ANCHOR")
                        }
                    }
                    .scrollTargetLayout()
                    .frame(maxWidth: horizontalSizeClass == .regular && !conversation.isArenaMode ? 820 : .infinity)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, DS.Spacing.lg)
                    .padding(.top, DS.Spacing.md)
                    .padding(.bottom, usesPhoneWorkspace ? 10 : 24)
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(isPinnedToBottom ? .bottom : nil, for: .sizeChanges)
                .defaultScrollAnchor(voice == nil ? .top : .bottom, for: .alignment)
                .accessibilityIdentifier("chat.timeline")
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: voice?.transcript.lines.last?.text, initial: true) {
                    if voice != nil && isPinnedToBottom && !isUserScrolling { proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom) }
                }
                .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.1) { ids in
                    guard isUserScrolling else { return }
                    let visible = Set(ids)
                    if let first = items.first(where: { visible.contains($0.id) }) {
                        timelineReadingPosition.messageID = first.firstMessageID
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { old, new in
                    guard old > 0, new > 0, abs(old - new) > 1,
                          !isPinnedToBottom, !isUserScrolling,
                          let id = timelineReadingPosition.messageID,
                          let focus = snapshot.searchFocus(for: id) else { return }
                    proxy.scrollTo(focus.anchorID, anchor: .top)
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.visibleRect.maxY >= geometry.contentSize.height - 4
                } action: { _, nearBottom in
                    if isUserScrolling { isPinnedToBottom = nearBottom && hiddenLater == 0 }
                }
                .onScrollPhaseChange { _, newPhase, context in
                    if newPhase == .interacting {
                        if isPinnedToBottom || timelinePage == .latest, let id = items.first?.firstMessageID {
                            // Keep the same rows under the finger, including if a reply arrives mid-drag.
                            timelinePage = isOpeningTail ? .readingOpeningPage(id) : .startingAt(id)
                        }
                        isPinnedToBottom = false
                    } else if newPhase == .idle && isUserScrolling {
                        let geometry = context.geometry
                        isPinnedToBottom = hiddenLater == 0 && geometry.visibleRect.maxY >= geometry.contentSize.height - 4
                        if case .readingOpeningPage = timelinePage, !isPinnedToBottom,
                           geometry.visibleRect.minY <= 44, let first = items.first, let last = items.last?.firstMessageID {
                            turnTimelinePage(.endingAt(last), edge: first, anchor: .top, proxy: proxy)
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
                .onChange(of: snapshot.totalMessageCount) { _, _ in
                    dismissUndoIfRestored()
                    guard isPinnedToBottom, !isUserScrolling, pendingScrollMessageID == nil else { return }
                    DS.Motion.withAccessibleAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                    }
                }
                .onChange(of: hiddenLater > 0) { wasShowingHistory, isShowingHistory in
                    if wasShowingHistory && !isShowingHistory && isPinnedToBottom {
                        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                    }
                }
                .task(id: pendingScrollMessageID) {
                    guard let id = pendingScrollMessageID else { return }
                    expandedOpeningPage = true
                    guard let focus = snapshot.searchFocus(for: id) else {
                        pendingScrollMessageID = nil
                        if timelinePage == .latest { isPinnedToBottom = true }
                        return
                    }
                    timelinePage = .startingAt(id)
                    arenaSearchFocus = focus
                    timelineReadingPosition.messageID = id
                    isPinnedToBottom = false
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(focus.anchorID, anchor: .top)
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

                if !isPinnedToBottom && !items.isEmpty {
                    Button {
                        pendingScrollMessageID = nil
                        timelinePage = .latest
                        timelineReadingPosition.messageID = nil
                        isPinnedToBottom = true
                        if hiddenLater == 0 {
                            DS.Motion.withAccessibleAnimation(.easeOut(duration: 0.25)) {
                                proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                            }
                        }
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
                    .accessibilityLabel("最新输出")
                    .accessibilityIdentifier("chat.latest")
                    .padding(.trailing, DS.Spacing.lg)
                    .padding(.bottom, 14)
                }
            }
            if voice != nil {
                timeline
            } else if usesPhoneWorkspace && horizontalSizeClass != .regular {
                VStack(spacing: 0) {
                    timeline
                    timelineFooter
                        .background(DS.Surface.canvas)
                        .overlay(alignment: .top) { Divider().accessibilityHidden(true) }
                }
            } else {
                timeline.safeAreaInset(edge: .bottom, spacing: 0) {
                    timelineFooter
                        .background(alignment: .bottom) {
                            LinearGradient(
                                stops: [
                                    .init(color: DS.Surface.canvas.opacity(0), location: 0),
                                    .init(color: DS.Surface.canvas.opacity(0.88), location: 0.28),
                                    .init(color: DS.Surface.canvas, location: 1)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .allowsHitTesting(false)
                        }
                }
            }
        }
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

    private func turnTimelinePage(_ page: ConversationTimelineSnapshot.Page, edge: ChatTimelineEntry,
                                  anchor: UnitPoint, proxy: ScrollViewProxy) {
        expandedOpeningPage = true
        isPinnedToBottom = false
        timelinePage = page
        timelineReadingPosition.messageID = edge.firstMessageID
        Task { @MainActor in
            await Task.yield()
            guard timelinePage == page, !isPinnedToBottom, pendingScrollMessageID == nil else { return }
            proxy.scrollTo(edge.id, anchor: anchor)
        }
    }

    private func timelineRows(_ items: ArraySlice<ChatTimelineEntry>, snapshot: ConversationTimelineSnapshot) -> some View {
        let siblingsByID = snapshot.branchSiblingsByID
        let latestPromptID = snapshot.latestUserPromptID
        let compareTargets = items.isEmpty ? [] : availableTargets
        return ForEach(items) { entry in
            // Both message types occupy one scroll target.
            VStack(spacing: 0) {
                switch entry {
                case .single(let msg):
                    MessageRowView(
                        message: msg,
                        branchSiblings: siblingsByID[msg.id] ?? [msg],
                        availableCompareTargets: compareTargets,
                        actions: messageActions(for: msg),
                        conversationID: conversation.id,
                        showsPromptActions: msg.role != .user || msg.id == latestPromptID
                    )

                case .arenaGroup(let gid, let groupMsgs):
                    ArenaComparisonGroupView(
                        groupID: gid,
                        selectedTabID: SceneStorage("iosbox.arena.selectedTab.\(gid.uuidString)"),
                        messages: groupMsgs,
                        isGenerating: session.isGenerating,
                        searchFocus: arenaSearchFocus?.groupID == gid ? arenaSearchFocus : nil,
                        onFollowUp: { reply in
                            do {
                                try chat.arena.selectContextReply(reply, in: conversation, context: modelContext)
                                inputFocused = true
                            } catch { presentHistoryError(error.localizedDescription) }
                        },
                        onRegenerateSingle: { retry($0) },
                        onContinueSingle: { continueReply($0) },
                        onSelectRevision: { single, idx in
                            chat.mutations.selectRevision(index: idx, for: single, context: modelContext)
                        },
                        onQuote: { quoteAndFocus($0) },
                        onToggleBookmark: { single in
                            chat.mutations.toggleBookmark(for: single, context: modelContext)
                        },
                        onForkConversation: { single in
                            let forked = chat.mutations.forkConversation(upTo: single, in: conversation, context: modelContext)
                            onOpenConversation?(forked)
                        },
                        onSynthesize: {
                            presentSheet(.synthesis(gid))
                        },
                        availableCompareTargets: compareTargets,
                        onOpenCitation: { openCitation($0) },
                        onToggleSpeak: { toggleSpeechWithOptionalCloud(for: $0) },
                        onRegenerateWithOverride: { single, chosen in
                            retry(single, override: chosen)
                        },
                        onDeleteMessage: { single in
                            messageActions(for: single).onDeleteMessage?()
                        }
                    )
                }
            }
            .id(entry.id)
        }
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
            if conversation.isGroupMode { groupSpeakerStatus }
            composer(writingFirst: false)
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
        .dsCard(cornerRadius: DS.Radius.md, fill: Color.orange.opacity(0.10), borderColor: Color.orange.opacity(0.22), padding: DS.Spacing.md)
    }

    func partialUnreadyCard(_ warning: String) -> some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DS.StatusText.warning)
            Text(warning)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("调整") {
                if conversation.isGroupMode {
                    presentSheet(.groupSetup)
                } else {
                    beginModelSetup()
                }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .dsCard(cornerRadius: DS.Radius.md, fill: Color.orange.opacity(0.08), borderColor: Color.orange.opacity(0.20), padding: DS.Spacing.md)
    }

    var emptyWelcomeView: some View {
        let friend = conversation.activeBookFriend
        return VStack(spacing: DS.Spacing.lg) {
            if friend == nil && !conversation.isGroupMode && Conversation.isDefaultTitle(conversation.title) {
                FugueSealMark(character: "夜", size: 56, theme: theme)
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
                        : (conversation.isArenaMode ? String(localized: "复调多模型对比已开启") : String(localized: "今晚想推演什么问题？")))
                )
                .font(.system(.title3, design: preferences.literarySerifBody ? .serif : .default).weight(.bold))

                Text(
                    friend.map { String(localized: "和《\($0.bookTitle)》中的\($0.name)聊聊天。") } ?? (conversation.isGroupMode
                        ? String(localized: "像真人群聊一样抛出一句话，不同模型扮演的角色会互相接话、挑刺反驳或向你反问；你也可以随时输入 @ 点名或插话打断。")
                        : (conversation.isArenaMode
                            ? String(localized: "发送一条提问，同时请求多个服务商模型并排比对思考链与答案质量。")
                            : String(localized: "支持随时在底部切换不同服务商的模型接力回答，也可发送图片与 PDF 文档。")))
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            }

            if conversation.isGroupMode && !conversation.groupMembers.isEmpty {
                VStack(spacing: DS.Spacing.sm) {
                    FlowGroupRosterPreview(members: conversation.groupMembers)
                    Button {
                        presentSheet(.groupSetup)
                    } label: {
                        Label("调整群成员与发言规则", systemImage: "person.3.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            VStack(spacing: DS.Spacing.sm) {
                if friend != nil {
                    quickSuggestionButton(String(localized: "你好，可以讲讲你的故事吗？"))
                    quickSuggestionButton(String(localized: "遇到难以决定的事时，你会怎么做？"))
                } else if conversation.isGroupMode {
                    quickSuggestionButton(String(localized: "我想做一个面向独立开发者的订阅记账工具，大家觉得有戏吗？"))
                    quickSuggestionButton(String(localized: "手里有两个 Offer：大厂边缘部门涨薪 30% vs 明星创业公司早期期权，怎么选？"))
                    quickSuggestionButton(String(localized: "@所有人 帮我从各自角度挑一下这套新方案最容易翻车的风险点"))
                } else if preferences.simpleDailyMode {
                    quickSuggestionButton(String(localized: "帮我把这段零散会议记录整理成结论与待办行动项（含明确日期）"))
                    quickSuggestionButton(String(localized: "帮我针对这条工作消息起草正式、温和、简短 3 版纯文本回复"))
                    quickSuggestionButton(String(localized: "把本周工作碎片记录提炼成重点突出、带量化结果的周报"))
                    quickSuggestionButton(String(localized: "用大白话帮我审一下这份合同/账单里的费用、违约和避坑条款"))
                } else {
                    quickSuggestionButton(String(localized: "帮我对比一下 Swift Actor 和传统锁的性能与适用场景"))
                    quickSuggestionButton(String(localized: "用通俗生动的语言解释 Transformer 的自注意力机制"))
                    quickSuggestionButton(String(localized: "帮我写一段高质量的 Python 异步并发请求模板"))
                }
            }
            .padding(.top, DS.Spacing.xxs)
        }
    }

    func quickSuggestionButton(_ prompt: String) -> some View {
        Button {
            draft.text = prompt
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
