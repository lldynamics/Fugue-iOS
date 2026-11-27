import SwiftData
import SwiftUI
import UIKit

extension ChatDetailView {
    @ViewBuilder
    var workspaceContent: some View {
        if let volumeID = conversation.readingVolumeID {
            GeometryReader { geometry in
                let wide = geometry.size.width >= 720
                let showBook = wide && readingSplitLayout != .chatOnly
                let showChat = !wide || readingSplitLayout != .bookOnly

                HStack(spacing: 0) {
                    if showBook {
                        VStack(spacing: 0) {
                            if readingSplitLayout == .bookOnly {
                                HStack {
                                    Spacer()
                                    readingLayoutPicker
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: DS.TouchTarget.minimum)
                                Divider()
                            }
                            originalBook(defaultID: volumeID)
                        }
                        .frame(
                            width: readingSplitLayout == .bookOnly
                                ? geometry.size.width
                                : max(300, min(geometry.size.width - 300, geometry.size.width * readingSplitFraction))
                        )
                    }

                    if showBook && showChat {
                        readingSplitDivider(totalWidth: geometry.size.width)
                    }

                    if showChat {
                        VStack(spacing: 0) {
                            HStack(spacing: DS.Spacing.sm) {
                                if !usesPhoneWorkspace && conversation.activeBookFriend != nil {
                                    modelPickerButton()
                                }
                                if !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty {
                                    knowledgeMenu(compact: conversation.activeBookFriend != nil && !wide)
                                }
                                Spacer(minLength: 0)
                                if wide {
                                    readingLayoutPicker
                                } else {
                                    Button {
                                        citationVolumeID = nil
                                        readingRequest = nil
                                        presentSheet(.originalBook)
                                    } label: {
                                        Label(dynamicTypeSize.isAccessibilitySize ? String(localized: "原文") : String(localized: "查看原文"),
                                              systemImage: "book")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                                    }
                                    .accessibilityLabel("查看原文")
                                        .tint(.primary)
                                        .accessibilityIdentifier("reading.open")
                                }
                            }
                            .padding(.horizontal, 16).frame(minHeight: DS.TouchTarget.minimum)
                            Divider()
                            timelineAndComposer
                        }
                    }
                }
                .onChange(of: SystemEntryRouter.shared.openOriginalForChatID, initial: true) { _, id in
                    guard id == conversation.id else { return }
                    SystemEntryRouter.shared.openOriginalForChatID = nil
                    citationVolumeID = nil
                    readingRequest = nil
                    if wide {
                        if readingSplitLayout == .chatOnly { readingSplitLayout = .split }
                        return
                    }
                    ModalPresentationGate.performWhenClear(
                        extraCheck: {
                            workspaceNavigation?.activeModal != nil || sheetHandoff.isPresentingOrDismissing
                        }
                    ) {
                        guard !hasInlineBook, !conversation.isDeleted, conversation.readingVolumeID != nil else { return }
                        showsShelfReader = true
                    }
                }
                .onChange(of: wide, initial: true) { _, value in
                    hasInlineBook = value
                    if value { showsShelfReader = false }
                }
            }
            .onDisappear { hasInlineBook = false }
        } else if writingFirst {
            if usesPhoneWorkspace { phoneWritingWorkspace } else { writingWorkspace }
        } else {
            timelineAndComposer
        }
    }

    var readingLayoutPicker: some View {
        Picker("阅读布局", selection: $readingSplitLayout) {
            ForEach(ReadingSplitLayout.allCases) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 250)
        .accessibilityIdentifier("reading.layoutMode")
    }

    func readingSplitDivider(totalWidth: CGFloat) -> some View {
        ZStack {
            Divider()
            Capsule()
                .fill(DS.Surface.strongBorder)
                .frame(width: 4, height: 36)
        }
        .frame(width: 14)
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    let start = readingDragStartFraction ?? readingSplitFraction
                    if readingDragStartFraction == nil { readingDragStartFraction = start }
                    let delta = value.translation.width / max(totalWidth, 1)
                    readingSplitFraction = min(max(start + delta, 0.36), 0.72)
                }
                .onEnded { _ in
                    readingDragStartFraction = nil
                }
        )
        .accessibilityLabel("调节原文与对话分栏宽度")
    }

    func openCitation(_ citation: ReadingCitation) {
        if let friend = conversation.activeBookFriend, citation.volumeID != friend.bookID { return }
        citationVolumeID = citation.volumeID
        readingRequest = ReadingRequest(citation: citation)
        if hasInlineBook {
            if readingSplitLayout == .chatOnly {
                withAnimation(.snappy(duration: 0.22)) {
                    readingSplitLayout = .split
                }
            }
        } else {
            presentSheet(.originalBook)
        }
    }

    func originalBook(defaultID: UUID) -> some View {
        let id = citationVolumeID ?? conversation.activeBookFriend?.bookID ?? defaultID
        let limit = conversation.readingChapterLimits[id]
        return BookOriginalView(volumeID: id, throughChapter: limit, request: $readingRequest,
                                place: citationVolumeID == nil ? $readingPlace : $citationPlace,
                                companionID: citationVolumeID == nil && conversation.isCompanion(for: id) ? conversation.id : nil,
                                openShelf: workspaceNavigation.map { navigation in
                                    {
                                        if showsShelfReader {
                                            pendingReaderCoverDismissAction = { navigation.openBookshelf() }
                                            showsShelfReader = false
                                        } else if sheetHandoff.active != nil || sheetHandoff.isPresentingOrDismissing {
                                            dismissActiveSheet { navigation.openBookshelf() }
                                        } else {
                                            navigation.openBookshelf()
                                        }
                                    }
                                }) { citation in
            do { try draft.addReadingCitation(citation) }
            catch { presentHistoryError(error.localizedDescription); return }
            if sheetHandoff.active == .originalBook { dismissActiveSheet() }
            showsShelfReader = false
            inputFocused = true
        }
        .id("\(id)-\(limit ?? -1)-\(citationVolumeID != nil)")
    }

    func readerNavigation(for id: UUID, close: @escaping () -> Void) -> some View {
        NavigationStack {
            originalBook(defaultID: id)
                .navigationTitle("原文").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成", action: close) } }
        }
    }

    var chatWithToolbar: some View {
        HStack(spacing: 0) {
            workspaceContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if usesDockedInspector && showPadInspector {
                Divider()
                dockedInspectorPanel
                    .frame(width: 312)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.22), value: showPadInspector)
        .background(DS.Surface.canvas.ignoresSafeArea())
        .navigationTitle(conversation.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if let onToggleDrawer {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onToggleDrawer) {
                        Image(systemName: "line.3.horizontal")
                            .font(.body.weight(.semibold))
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("对话列表")
                    .accessibilityIdentifier("chat.history")
                }
            }
            ToolbarItem(placement: .principal) {
                if let friend = conversation.activeBookFriend {
                    BookChatHeading(friend: friend, title: conversation.title) { presentSheet(.bookProgress) }
                        .disabled(engine.isGenerating(in: conversation.id))
                } else if !conversation.isArenaMode && !conversation.isGroupMode {
                    if usesPhoneWorkspace || writingFirst {
                        Text(verbatim: conversation.title).font(.headline).lineLimit(1)
                    } else {
                        modelPickerButton(title: conversation.title)
                    }
                } else {
                    Button {
                        presentSheet(conversation.isGroupMode ? .groupSetup : .arena)
                    } label: {
                        VStack(spacing: 2) {
                            Text(verbatim: conversation.title).font(.headline).lineLimit(1)
                            HStack(spacing: 4) {
                                if conversation.isGroupMode { Text("群聊 · \(conversation.activeGroupMembers.count) 人") }
                                else { Text("并发对比 · \(conversation.arenaTargets.count) 模型") }
                                Image(systemName: "chevron.down").font(.caption2)
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            if (conversation.isGroupMode || conversation.isArenaMode) && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { knowledgeMenu(compact: true) }
            }
            if usesPhoneWorkspace && writingFirst {
                ToolbarItem(placement: .topBarTrailing) { phoneStartModeMenu }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    preferences.triggerSelectionHaptic()
                    if usesDockedInspector {
                        withAnimation(.snappy(duration: 0.22)) {
                            showPadInspector.toggle()
                        }
                    } else {
                        presentSheet(.inspector)
                    }
                } label: {
                    Image(systemName: usesDockedInspector && showPadInspector ? "sidebar.right" : "sidebar.right")
                        .symbolVariant(usesDockedInspector && showPadInspector ? .fill : .none)
                }
                .accessibilityLabel("会话检视器")
                .accessibilityIdentifier("chat.inspector")
            }
            if !FriendMemorySubject.subjects(in: conversation).isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        presentSheet(.friendMemory)
                    } label: {
                        Image(systemName: "brain.head.profile")
                    }
                    .accessibilityLabel("好友持续记忆")
                    .accessibilityIdentifier("chat.friendMemory")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        presentSheet(.settings)
                    } label: {
                        Label("系统提示词与参数", systemImage: "slider.horizontal.3")
                    }
                    .keyboardShortcut(",", modifiers: [.command, .shift])

                    if !FriendMemorySubject.subjects(in: conversation).isEmpty {
                        Button {
                            presentSheet(.friendMemory)
                        } label: {
                            Label("好友持续记忆", systemImage: "brain.head.profile")
                        }
                    }

                    if conversation.activeBookFriend != nil {
                        Divider()
                        if preferences.showsGroupChat {
                            Button { presentSheet(.bookInvitation) } label: { Label("邀请进群", systemImage: "person.2.badge.plus") }
                        }
                        Button { presentSheet(.bookProgress) } label: { Label("调整阅读进度", systemImage: "bookmark") }
                            .disabled(engine.isGenerating(in: conversation.id))
                    }

                    Divider()

                    Button {
                        presentSheet(.search)
                    } label: {
                        Label("会话内查找与收藏", systemImage: "magnifyingglass")
                    }
                    .keyboardShortcut("f", modifiers: .command)
                    if activeMessages.contains(where: { $0.role == .user }) {
                        Button { presentSheet(.questionDirectory) } label: { Label("问题目录", systemImage: "list.number") }
                            .accessibilityIdentifier("chat.questionDirectory")
                    }


                    Button {
                        renameDraft = conversation.title
                        showRenameAlert = true
                    } label: {
                        Label("重命名对话", systemImage: "pencil")
                    }

                    Button {
                        if let target = engine.titleTarget(in: conversation, providers: providers) {
                            authorize([target]) {
                                isGeneratingTitle = true
                                Task {
                                    defer { isGeneratingTitle = false }
                                    _ = await engine.generateSmartTitle(for: conversation, providers: providers, context: modelContext)
                                }
                            }
                        }
                    } label: {
                        Label("AI 智能生成标题", systemImage: "sparkles")
                    }
                    .disabled(isGeneratingTitle || activeMessages.count < 2)

                    Divider()

                    if preferences.showsArena || conversation.isArenaMode {
                        Button {
                            presentSheet(.arena)
                        } label: {
                            Label("配置多模型并发对比", systemImage: "square.split.2x1")
                        }
                        .disabled(engine.isGenerating(in: conversation.id))
                    }

                    if conversation.isGroupMode || preferences.showsGroupChat {
                        Button { presentSheet(.groupSetup) } label: {
                            Label("配置圆桌群聊角色", systemImage: "person.3")
                        }
                    }

                    if PersonaFeedService.hasSubscriptions(conversation) {
                        Button {
                            checkingFeeds = true
                            Task {
                                let report = await PersonaFeedService.shared.refresh(in: modelContext, chatID: conversation.id, force: true)
                                infoAlert = ChatAlertItem(title: String(localized: "成员订阅动态"), message: report.message)
                                checkingFeeds = false
                            }
                        } label: { Label("检查成员动态", systemImage: "arrow.clockwise") }
                        .disabled(checkingFeeds)
                    }

                    Divider()

                    Button {
                        presentSheet(.conversationExport)
                    } label: {
                        Label("分享与导出", systemImage: "square.and.arrow.up")
                    }
                    .disabled(activeMessages.isEmpty)

                    Divider()

                    Button(role: .destructive) {
                        confirmClear = true
                    } label: {
                        Label("清空当前消息记录", systemImage: "trash")
                    }
                    .disabled(conversation.messages.isEmpty)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("更多操作")
            }
        }
        .onChange(of: engine.isGenerating(in: conversation.id)) { wasGenerating, isNowGenerating in
            if wasGenerating && !isNowGenerating {
                AppPreferences.shared.triggerLightHaptic()
            }
        }
    }
    var usesDockedInspector: Bool {
        !usesPhoneWorkspace && horizontalSizeClass == .regular
    }

    var dockedInspectorPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("会话检视器")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        showPadInspector = false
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

            Divider()

            ChatContextInspectorContent(
                conversation: conversation,
                providers: providers,
                omitKnowledgeOnce: $requestOptions.omitKnowledge,
                onOpenModelPicker: {
                    beginModelSetup()
                },
                onOpenKnowledgePicker: {
                    presentSheet(.knowledge)
                },
                onOpenFullSettings: {
                    presentSheet(.settings)
                },
                onOpenCitation: { citation in
                    openCitation(citation)
                }
            )
        }
        .background(DS.Surface.grouped)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.inspectorPanel")
    }
}
