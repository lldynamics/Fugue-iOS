import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension ChatDetailView {
    var chatWithToolbar: some View {
        let title = if !writingFirst {
            conversation.title
        } else if draft.hasSavedContent {
            String(localized: "继续草稿")
        } else {
            String(localized: "新对话")
        }
        let workspace = workspaceContent
                .environment(
                    \.openDockedArtifact,
                    horizontalSizeClass == .regular ? DockedArtifactAction(availability: artifactDock, open: openDockedArtifactPanel) : nil
                )
                .environment(\.activeDockedSource, activeDockedArtifact)
                .environment(
                    \.openDetachedArtifactWindow,
                    supportsDetachedWindows
                        ? DetachedArtifactWindowAction { payload in
                            popOutArtifactToDetachedWindow(payload)
                        }
                        : nil
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

        return HStack(spacing: 0) {
            let available = max(0, stageWidth - (showPadInspector && usesDockedInspector ? dockedInspectorWidth + 1 : 0))
            ReadingWorkspaceLayout(fraction: 1 - artifactSplitFraction,
                                   showBook: true, showChat: activeDockedArtifact != nil && usesDockedInspector) {
                workspace
            } chat: {
                if let artifact = activeDockedArtifact {
                    ArtifactDockedCanvasView(
                        artifact: artifact,
                        onPopOutToWindow: supportsDetachedWindows ? { popOutArtifactToDetachedWindow(artifact) } : nil,
                        onClose: closeDockedArtifactPanel
                    )
                }
            } divider: {
                artifactSplitDivider(availableWidth: available)
            }

            if showPadInspector && usesDockedInspector {
                Divider()
                AnyView(dockedInspectorPanel)
                    .frame(width: dockedInspectorWidth)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .overlay {
            if isStageDropTargeted {
                stageDropOverlay
            }
        }
        .onDrop(
            of: [.json, .fileURL, .url, .pdf, .image, .utf8PlainText, .plainText],
            isTargeted: $isStageDropTargeted
        ) { providers in
            handleStageDrop(providers)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            stageWidth = width
        }
        .onChange(of: canDockPanel, initial: true) { _, fits in
            artifactDock.fits = fits
            if !fits {
                if showPadInspector {
                    showPadInspector = false
                    presentSheet(.inspector)
                }
                if let docked = activeDockedArtifact {
                    activeDockedArtifact = nil
                    if sheetHandoff.active == nil && !sheetHandoff.isPresentingOrDismissing && sendReview == nil && !showsShelfReader {
                        collapsedArtifactSheet = docked
                    }
                }
            }
        }
        .preference(key: ChatSidePanelPreference.self, value: showPadInspector || activeDockedArtifact != nil)
        .dsAnimation(.snappy(duration: 0.22), value: showPadInspector)
        .dsAnimation(.snappy(duration: 0.22), value: activeDockedArtifact != nil)
        .background(DS.Surface.canvas.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(usesPhoneChatColumns ? .visible : .hidden, for: .tabBar)
        .prioritizeChatToolbar()
        .toolbar {
            if phoneHistoryVisible != nil || onToggleDrawer != nil {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        if let phoneHistoryVisible {
                            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) { phoneHistoryVisible.wrappedValue.toggle() }
                        } else {
                            onToggleDrawer?()
                        }
                    } label: {
                        Image(systemName: (usesPhoneWorkspace && phoneHistoryVisible == nil) ? "line.3.horizontal" : "sidebar.left")
                            .font(.body.weight(.semibold))
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .hoverEffect(.highlight)
                    .accessibilityLabel("对话列表")
                    .accessibilityIdentifier("chat.history")
                }
            }
            if !showsModelInReadingHeader {
                ToolbarItem(placement: .principal) {
                    if let friend = conversation.activeBookFriend {
                        BookChatHeading(friend: friend, title: conversation.title) { presentSheet(.bookProgress) }
                            .disabled(session.isGenerating)
                    } else if !conversation.isGroupMode {
                        if (usesPhoneWorkspace && horizontalSizeClass != .regular) || writingFirst {
                            Text(verbatim: title).font(.headline).lineLimit(1)
                        } else {
                            modelPickerButton(title: conversation.title)
                        }
                    } else {
                        VStack(spacing: 2) {
                            Text(verbatim: conversation.title).font(.headline).lineLimit(1)
                            Text(String(localized: "历史圆桌 · 只读"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if (conversation.isGroupMode) && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { knowledgeMenu(compact: true) }
                    .secondaryChatToolbarItem()
            }
            if usesPhoneWorkspace && writingFirst {
                ToolbarItem(placement: .topBarTrailing) { phoneStartModeMenu }
            }
            if showsLiveCallInToolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        inputFocused = false
                        presentSheet(.liveCall)
                    } label: {
                        Image(systemName: "waveform.circle")
                            .accessibilityLabel("实时通话")
                    }
                    .disabled(session.isGenerating)
                    .accessibilityIdentifier("chat.liveCall")
                }
            }
            let hasFriendMemory = !FriendMemorySubject.subjects(in: conversation).isEmpty
            if #available(iOS 27.1, *) {
                VerticalAwareChatTrailingToolbar(
                    showsModelInReadingHeader: showsModelInReadingHeader,
                    hasFriendMemory: hasFriendMemory,
                    inspectorActive: showPadInspector && usesDockedInspector,
                    onToggleInspector: {
                        preferences.triggerSelectionHaptic()
                        togglePadInspector()
                    },
                    onOpenFriendMemory: { presentSheet(.friendMemory) },
                    makeSections: moreMenuSections,
                    nativeMenuItems: { moreMenuNativeItems() }
                )
            } else {
                legacyChatTrailingToolbar(hasFriendMemory: hasFriendMemory)
            }
        }
        .onChange(of: queuedDraftMatches) { _, matches in
            if !matches { queuedFollowUp = nil }
        }
        .onChange(of: session.phase) { previous, phase in
            guard previous.isActive, phase == .idle else {
                queuedFollowUp = nil
                return
            }
            preferences.triggerLightHaptic()
            guard queuedFollowUp != nil else { return }
            let reply = activeMessages.last(where: { $0.role == .assistant })
            let wasStopped = if case .stopping = previous { true } else { false }
            let shouldSend = QueuedFollowUpGuard.shouldAutoSend(
                wasQueued: queuedDraftMatches,
                wasManuallyStopped: wasStopped,
                latestReplyHasError: reply == nil || reply?.errorMessage?.isEmpty == false || session.unsavedTurn != nil,
                canSend: draft.canSend,
                isAppActive: scenePhase == .active,
                isLocked: appEnvironment.lockController.effectiveIsLocked()
            )
            queuedFollowUp = nil
            if shouldSend { handleSend() }
        }
        .onChange(of: workspaceNavigation?.focusComposerForChatID, initial: true) { _, targetID in
            guard targetID == conversation.id else { return }
            workspaceNavigation?.focusComposerForChatID = nil
            focusReadingComposer()
        }
    }

    private var queuedDraftMatches: Bool {
        guard let queuedFollowUp else { return false }
        return queuedFollowUp == PendingComposerSend(conversationID: conversation.id, draft: draft)
    }

    /// On compact phones the title needs the room; live calls stay reachable from the
    /// "more" menu and the composer's microphone menu.
    var showsLiveCallInToolbar: Bool {
        !conversation.isGroupMode && !(usesPhoneWorkspace && horizontalSizeClass != .regular)
    }

    private func moreMenuSections() -> [UIMenuElement] {
        func action(_ title: String, _ symbol: String, disabled: Bool = false,
                    destructive: Bool = false, perform: @escaping () -> Void) -> UIAction {
            var attributes: UIMenuElement.Attributes = []
            if disabled { attributes.insert(.disabled) }
            if destructive { attributes.insert(.destructive) }
            return UIAction(title: title, image: UIImage(systemName: symbol), attributes: attributes) { _ in perform() }
        }

        var call: [UIAction] = []
        if !conversation.isGroupMode && !showsLiveCallInToolbar {
            let live = action(String(localized: "实时通话"), "waveform.circle", disabled: session.isGenerating) {
                inputFocused = false
                presentSheet(.liveCall)
            }
            live.accessibilityIdentifier = "chat.liveCall"
            call.append(live)
        }

        var settings = conversation.isGroupMode ? [] : [action(String(localized: "系统提示词与参数"), "slider.horizontal.3") { presentSheet(.settings) }]
        if !conversation.isGroupMode && !FriendMemorySubject.subjects(in: conversation).isEmpty {
            settings.append(action(String(localized: "好友持续记忆"), "brain.head.profile") { presentSheet(.friendMemory) })
        }
        if canManageLinkedFriend {
            let link = action(linkedFriendMenuTitle, linkedFriendMenuSymbol) { editLinkedFriend() }
            link.accessibilityIdentifier = "chat.linkFriend"
            settings.append(link)
        }

        if !conversation.isGroupMode {
            let scheduled = action(String(localized: "对话定时任务"), "calendar.badge.clock") { presentSheet(.scheduledTasks) }
            scheduled.accessibilityIdentifier = "chat.scheduledTasks"
            settings.append(scheduled)
        }

        var book: [UIAction] = []
        if conversation.activeBookFriend != nil {
            book.append(action(String(localized: "调整阅读进度"), "bookmark", disabled: session.isGenerating) {
                presentSheet(.bookProgress)
            })
        }

        let snapshot = timelineSnapshot
        var history = [action(String(localized: "会话内查找与收藏"), "magnifyingglass") { presentSheet(.search) }]
        if snapshot.latestUserPromptID != nil {
            let directory = action(String(localized: "问题目录"), "list.number") { presentSheet(.questionDirectory) }
            directory.accessibilityIdentifier = "chat.questionDirectory"
            history.append(directory)
        }
        if !conversation.isGroupMode && !snapshot.activeMessages.isEmpty {
            let summary = action(String(localized: "阶段总结"), "text.badge.checkmark", disabled: session.isGenerating) {
                presentSheet(.stageSummary(marking: nil, selection: nil))
            }
            summary.accessibilityIdentifier = "chat.stageSummary"
            history.append(summary)
        }
        history.append(action(String(localized: "重命名对话"), "pencil") {
            renameDraft = conversation.title
            showRenameAlert = true
        })
        history.append(action(String(localized: "AI 智能生成标题"), "sparkles",
                              disabled: conversation.isGroupMode || isGeneratingTitle || snapshot.activeMessages.count < 2) {
            requestManualTitleGeneration()
        })

        let export = action(String(localized: "分享与导出"), "square.and.arrow.up", disabled: snapshot.activeMessages.isEmpty) {
            presentSheet(.conversationExport)
        }
        let clear = action(String(localized: "清空当前消息记录"), "trash", disabled: snapshot.totalMessageCount == 0,
                           destructive: true) { confirmClear = true }
        return [call, settings, book, history, [export], conversation.isGroupMode ? [] : [clear]].filter { !$0.isEmpty }.map {
            UIMenu(options: .displayInline, children: $0)
        }
    }

    private func requestManualTitleGeneration() {
        guard !conversation.isGroupMode,
              let target = SendTargetPlanner.titleTarget(in: conversation, providers: providers),
              let provider = providers.first(where: { $0.id == target.providerID }) else { return }
        let approval = ManualTitleApproval(target: target, validate: provider.transmissionCheck(for: target.modelID))
        authorize([target], isCurrent: {
            SendTargetPlanner.titleTarget(in: conversation, providers: providers) == target && (try? approval.validate()) != nil
        }) {
            isGeneratingTitle = true
            Task {
                defer { isGeneratingTitle = false }
                _ = await chat.jobs.generateSmartTitle(for: conversation, providers: providers, context: modelContext,
                                                       manualApproval: approval)
            }
        }
    }

    @ToolbarContentBuilder
    private func legacyChatTrailingToolbar(hasFriendMemory: Bool) -> some ToolbarContent {
        if showsModelInReadingHeader && !hasFriendMemory {
            ToolbarItem(placement: .topBarTrailing) {
                ReadingNavigationActions(inspectorActive: showPadInspector && usesDockedInspector, inspect: {
                    preferences.triggerSelectionHaptic()
                    togglePadInspector()
                }, makeSections: moreMenuSections)
                .frame(width: 2 * DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    preferences.triggerSelectionHaptic()
                    togglePadInspector()
                } label: {
                    Image(systemName: "sidebar.right")
                        .symbolVariant(showPadInspector && usesDockedInspector ? .fill : .none)
                }
                .hoverEffect(.highlight)
                .accessibilityLabel("会话检视器")
                .accessibilityIdentifier("chat.inspector")
            }
            if hasFriendMemory {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        presentSheet(.friendMemory)
                    } label: {
                        Image(systemName: "brain.head.profile")
                    }
                    .accessibilityLabel("好友持续记忆")
                    .accessibilityIdentifier("chat.friendMemory")
                }
                .secondaryChatToolbarItem()
            }
            ToolbarItem(placement: .topBarTrailing) {
                ChatMoreActionsButton(makeSections: moreMenuSections)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
            }
        }
    }

    @ViewBuilder
    private func moreMenuNativeItems() -> some View {
        let snapshot = timelineSnapshot
        if !conversation.isGroupMode && !showsLiveCallInToolbar {
            Section {
                Button {
                    inputFocused = false
                    presentSheet(.liveCall)
                } label: {
                    Label("实时通话", systemImage: "waveform.circle")
                }
                .disabled(session.isGenerating)
                .accessibilityIdentifier("chat.liveCall")
            }
        }
        Section {
            if !conversation.isGroupMode {
                Button {
                    presentSheet(.scheduledTasks)
                } label: {
                    Label("对话定时任务", systemImage: "calendar.badge.clock")
                }
                .accessibilityIdentifier("chat.scheduledTasks")
            }
            if !conversation.isGroupMode {
                Button {
                    presentSheet(.settings)
                } label: {
                    Label("系统提示词与参数", systemImage: "slider.horizontal.3")
                }
            }
            if !conversation.isGroupMode && !FriendMemorySubject.subjects(in: conversation).isEmpty {
                Button {
                    presentSheet(.friendMemory)
                } label: {
                    Label("好友持续记忆", systemImage: "brain.head.profile")
                }
            }
            if canManageLinkedFriend {
                Button { editLinkedFriend() } label: {
                    Label(linkedFriendMenuTitle, systemImage: linkedFriendMenuSymbol)
                }
                .accessibilityIdentifier("chat.linkFriend")
            }
        }

        if conversation.activeBookFriend != nil {
            Section {
                Button {
                    presentSheet(.bookProgress)
                } label: {
                    Label("调整阅读进度", systemImage: "bookmark")
                }
                .disabled(session.isGenerating)
            }
        }

        Section {
            Button {
                presentSheet(.search)
            } label: {
                Label("会话内查找与收藏", systemImage: "magnifyingglass")
            }
            if snapshot.latestUserPromptID != nil {
                Button {
                    presentSheet(.questionDirectory)
                } label: {
                    Label("问题目录", systemImage: "list.number")
                }
                .accessibilityIdentifier("chat.questionDirectory")
            }
            if !conversation.isGroupMode && !snapshot.activeMessages.isEmpty {
                Button {
                    presentSheet(.stageSummary(marking: nil, selection: nil))
                } label: {
                    Label("阶段总结", systemImage: "text.badge.checkmark")
                }
                .disabled(session.isGenerating)
                .accessibilityIdentifier("chat.stageSummary")
            }
            Button {
                renameDraft = conversation.title
                showRenameAlert = true
            } label: {
                Label("重命名对话", systemImage: "pencil")
            }
            Button {
                requestManualTitleGeneration()
            } label: {
                Label("AI 智能生成标题", systemImage: "sparkles")
            }
            .disabled(conversation.isGroupMode || isGeneratingTitle || snapshot.activeMessages.count < 2)
        }

        Section {
            Button {
                presentSheet(.conversationExport)
            } label: {
                Label("分享与导出", systemImage: "square.and.arrow.up")
            }
            .disabled(snapshot.activeMessages.isEmpty)
        }

        if !conversation.isGroupMode {
            Section {
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Label("清空当前消息记录", systemImage: "trash")
                }
                .disabled(snapshot.totalMessageCount == 0)
            }
        }
    }

    private var canDockPanel: Bool {
        guard horizontalSizeClass == .regular, verticalSizeClass != .compact else { return false }
        // The phone workspace can reclaim its history column when a panel opens.
        // Other presentations must already have enough space inside the chat stage.
        return stageWidth >= 880 || phoneWorkspaceWidth >= 760
    }

    var usesDockedInspector: Bool { canDockPanel }

    var dockedInspectorPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("会话检视器")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
                        showPadInspector = false
                        if activeDockedArtifact == nil {
                            restoreReadingSplitAfterSidePane()
                        }
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("关闭")
            }
            .padding(.leading, DS.Spacing.lg)
            .padding(.trailing, DS.Spacing.xs)
            .frame(minHeight: DS.TouchTarget.minimum)
            .background(DS.Surface.grouped)

            Picker("检视器栏目", selection: $padInspectorTab) {
                ForEach(PadInspectorTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, DS.Spacing.md)
            .padding(.bottom, DS.Spacing.sm)
            .background(DS.Surface.grouped)

            Divider()

            Group {
                switch padInspectorTab {
                case .overview:
                    contextInspector(modal: false)
                case .outline:
                    ChatInspectorOutlineContent(
                        timeline: timelineSnapshot,
                        onJumpToMessage: { messageID in
                            pendingScrollMessageID = messageID
                        },
                        onOpenQuestionDirectory: {
                            presentSheet(.questionDirectory)
                        }
                    )
                case .settings:
                    ChatInspectorSettingsContent(
                        conversation: conversation,
                        onOpenFullSettings: {
                            presentSheet(.settings)
                        }
                    )
                }
            }
        }
        .background(DS.Surface.grouped)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.inspectorPanel")
    }
}

struct ChatMoreActionsButton: UIViewRepresentable {
    let makeSections: () -> [UIMenuElement]

    final class MenuButton: UIButton {
        var makeSections: (() -> [UIMenuElement])?
    }

    func makeUIView(context: Context) -> MenuButton { Self.makeMenuButton() }

    static func makeMenuButton() -> MenuButton {
        let button = MenuButton(type: .system)
        button.setImage(UIImage(systemName: "ellipsis"), for: .normal)
        button.accessibilityLabel = String(localized: "更多操作")
        button.isPointerInteractionEnabled = true
        button.showsMenuAsPrimaryAction = true
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak button] complete in
            complete(button?.makeSections?() ?? [])
        }])
        return button
    }

    func updateUIView(_ button: MenuButton, context: Context) {
        button.makeSections = makeSections
    }
}

@available(iOS 27.1, *)
private struct VerticalAwareChatTrailingToolbar<MenuItems: View>: ToolbarContent {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge

    let showsModelInReadingHeader: Bool
    let hasFriendMemory: Bool
    let inspectorActive: Bool
    let onToggleInspector: () -> Void
    let onOpenFriendMemory: () -> Void
    let makeSections: () -> [UIMenuElement]
    @ViewBuilder let nativeMenuItems: () -> MenuItems

    var body: some ToolbarContent {
        if toolbarVerticalEdge != nil {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: onToggleInspector) {
                    Image(systemName: "sidebar.right")
                        .symbolVariant(inspectorActive ? .fill : .none)
                }
                .hoverEffect(.highlight)
                .accessibilityLabel("会话检视器")
                .accessibilityIdentifier("chat.inspector")
                .accessibilityAddTraits(inspectorActive ? .isSelected : [])
            }
            if hasFriendMemory {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onOpenFriendMemory) {
                        Image(systemName: "brain.head.profile")
                    }
                    .accessibilityLabel("好友持续记忆")
                    .accessibilityIdentifier("chat.friendMemory")
                }
                .secondaryChatToolbarItem()
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    nativeMenuItems()
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("更多操作")
            }
        } else if showsModelInReadingHeader && !hasFriendMemory {
            ToolbarItem(placement: .topBarTrailing) {
                ReadingNavigationActions(
                    inspectorActive: inspectorActive,
                    inspect: onToggleInspector,
                    makeSections: makeSections
                )
                .frame(width: 2 * DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(action: onToggleInspector) {
                    Image(systemName: "sidebar.right")
                        .symbolVariant(inspectorActive ? .fill : .none)
                }
                .hoverEffect(.highlight)
                .accessibilityLabel("会话检视器")
                .accessibilityIdentifier("chat.inspector")
            }
            if hasFriendMemory {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onOpenFriendMemory) {
                        Image(systemName: "brain.head.profile")
                    }
                    .accessibilityLabel("好友持续记忆")
                    .accessibilityIdentifier("chat.friendMemory")
                }
                .secondaryChatToolbarItem()
            }
            ToolbarItem(placement: .topBarTrailing) {
                ChatMoreActionsButton(makeSections: makeSections)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
            }
        }
    }
}

private extension View {
    @ViewBuilder
    func prioritizeChatToolbar() -> some View {
        if #available(iOS 27.1, *) {
            toolbarVerticalCompressionBehavior(.prefersToolbarItems)
        } else {
            self
        }
    }
}

private extension ToolbarContent {
    @ToolbarContentBuilder
    func secondaryChatToolbarItem() -> some ToolbarContent {
        if #available(iOS 27.1, *) {
            visibilityPriority(.low)
        } else {
            self
        }
    }
}

extension ChatDetailView {
    func contextInspector(modal: Bool) -> some View {
        ChatContextInspectorContent(
            conversation: conversation, timeline: timelineSnapshot,
            omitKnowledgeOnce: $draft.requestOptions.omitKnowledge, modal: modal,
            onOpenModelPicker: { beginModelSetup() },
            onOpenKnowledgePicker: { presentSheet(.knowledge) },
            onOpenFullSettings: {
                if modal { presentSheet(.settings) } else { padInspectorTab = .settings }
            },
            onOpenCitation: { openCitation($0) }
        )
    }
}
