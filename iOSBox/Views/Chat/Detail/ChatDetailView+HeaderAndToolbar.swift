import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension ChatDetailView {
    private var supportsDetachedWindows: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && UIApplication.shared.supportsMultipleScenes
    }

    private var regularReadingControls: Bool {
        horizontalSizeClass == .regular && stageWidth >= 560
    }

    private var showsModelInReadingHeader: Bool {
        regularReadingControls && conversation.readingVolumeID != nil
            && conversation.activeBookFriend == nil && !conversation.isGroupMode && !conversation.isArenaMode
    }

    @ViewBuilder
    var workspaceContent: some View {
        if let volumeID = conversation.readingVolumeID {
            let chatPane = ReadingChatPane {
                practiceTimeline
            } onAppear: {
                if focusOnShowingReadingChat {
                    focusOnShowingReadingChat = false
                    inputFocused = true
                }
            }
            GeometryReader { geometry in
                // A closing split sidebar proposes its old width once before the detail fills the window.
                let readingWidth = (activeDockedArtifact == nil && !showPadInspector)
                    ? max(geometry.size.width, expandedReadingWidth ?? 0)
                    : geometry.size.width
                let wide = horizontalSizeClass == .regular && verticalSizeClass != .compact && readingWidth >= 574
                let showBook = wide && readingSplitLayout != .chatOnly
                let showChat = !wide || readingSplitLayout != .bookOnly
                let book = readingBookColumn(volumeID)
                let chatColumn = readingChatColumn(wide: wide, width: readingWidth, timeline: chatPane)

                ReadingWorkspaceLayout(fraction: readingSplitFraction,
                                       showBook: showBook, showChat: showChat) {
                    book
                } chat: {
                    chatColumn
                } divider: {
                    readingSplitDivider(totalWidth: readingWidth)
                }
                .frame(width: readingWidth, alignment: .leading)
                .onChange(of: SystemEntryRouter.shared.openOriginalForChatID, initial: true) { _, id in
                    guard id == conversation.id else { return }
                    SystemEntryRouter.shared.openOriginalForChatID = nil
                    handleOpenOriginalRequest(wide: wide)
                }
                .onChange(of: workspaceNavigation?.openOriginalForChatID, initial: true) { _, id in
                    guard id == conversation.id else { return }
                    workspaceNavigation?.openOriginalForChatID = nil
                    handleOpenOriginalRequest(wide: wide)
                }
                .onChange(of: wide, initial: true) { _, value in
                    hasInlineBook = value
                    if value { showsShelfReader = false }
                }
            }
            .onDisappear { hasInlineBook = false }
        } else if writingFirst {
            if usesPhoneWorkspace && horizontalSizeClass != .regular {
                AnyView(phoneWritingWorkspace)
            } else {
                AnyView(writingWorkspace)
            }
        } else {
            practiceTimeline
        }
    }

    private func readingBookColumn(_ volumeID: UUID) -> some View {
        VStack(spacing: 0) {
            if readingSplitLayout == .bookOnly {
                HStack {
                    if showsModelInReadingHeader { modelPickerButton() }
                    Spacer()
                    readingLayoutPicker(compact: dynamicTypeSize.isAccessibilitySize)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: DS.TouchTarget.minimum)
                Divider()
            }
            originalBook(defaultID: volumeID)
                .environment(\.prefersTwoPagePDF, readingSplitLayout == .bookOnly)
        }
    }

    private func readingChatColumn(wide: Bool, width: CGFloat, timeline: some View) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: DS.Spacing.sm) {
                if showsModelInReadingHeader || (regularReadingControls && conversation.activeBookFriend != nil) {
                    modelPickerButton()
                }
                if !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty {
                    knowledgeMenu(compact: conversation.activeBookFriend != nil && !wide)
                }
                Spacer(minLength: 0)
                if wide {
                    readingLayoutPicker(compact: dynamicTypeSize.isAccessibilitySize || width < 1020)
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
            .padding(.horizontal, 16).frame(minHeight: 48)
            Divider()
            timeline
        }
    }

    private func handleOpenOriginalRequest(wide: Bool) {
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

    @ViewBuilder
    func readingLayoutPicker(compact: Bool) -> some View {
        let choices = Picker("阅读布局", selection: $readingSplitLayout) {
            ForEach(ReadingSplitLayout.allCases) { mode in
                Text(mode.label).tag(mode)
            }
        }
        if compact {
            Menu {
                choices
            } label: {
                HStack(spacing: 4) {
                    Text(readingSplitLayout.label)
                    Image(systemName: "chevron.down").font(.caption)
                }
                .frame(minHeight: DS.TouchTarget.minimum)
            }
            .layoutPriority(1)
            .accessibilityLabel(Text("阅读布局"))
            .accessibilityValue(Text(readingSplitLayout.label))
            .accessibilityIdentifier("reading.layoutMode")
        } else {
            choices.pickerStyle(.segmented)
                .frame(maxWidth: 250)
                .accessibilityIdentifier("reading.layoutMode")
        }
    }

    func readingSplitDivider(totalWidth: CGFloat) -> some View {
        splitDivider(
            totalWidth: totalWidth,
            fraction: $readingSplitFraction,
            dragStart: $readingDragStartFraction,
            defaultFraction: 0.56,
            range: 0.36...0.72,
            directionSign: 1,
            accessibilityLabel: "调节原文与对话分栏宽度"
        )
    }

    func artifactSplitDivider(availableWidth: CGFloat) -> some View {
        splitDivider(
            totalWidth: availableWidth,
            fraction: $artifactSplitFraction,
            dragStart: $artifactDragStartFraction,
            defaultFraction: 0.46,
            range: 0.30...0.62,
            directionSign: -1,
            accessibilityLabel: "调节画布预览分栏宽度"
        )
    }

    private func splitDivider(
        totalWidth: CGFloat,
        fraction: Binding<Double>,
        dragStart: Binding<CGFloat?>,
        defaultFraction: Double,
        range: ClosedRange<Double>,
        directionSign: CGFloat,
        accessibilityLabel: LocalizedStringKey
    ) -> some View {
        ZStack {
            Divider()
            Capsule()
                .fill(DS.Surface.strongBorder)
                .frame(width: 4, height: 36)
        }
        .frame(width: 14)
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
        #if os(macOS)
        .pointerStyle(.columnResize)
        #endif
        .onTapGesture(count: 2) {
            preferences.triggerLightHaptic()
            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
                fraction.wrappedValue = defaultFraction
            }
        }
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    let start = dragStart.wrappedValue ?? CGFloat(fraction.wrappedValue)
                    if dragStart.wrappedValue == nil { dragStart.wrappedValue = start }
                    let delta = (value.translation.width * directionSign) / max(totalWidth, 1)
                    fraction.wrappedValue = Double(min(max(start + delta, CGFloat(range.lowerBound)), CGFloat(range.upperBound)))
                }
                .onEnded { _ in
                    dragStart.wrappedValue = nil
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityValue(Text("\(Int((fraction.wrappedValue * 100).rounded()))%"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                fraction.wrappedValue = min(range.upperBound, fraction.wrappedValue + 0.06)
            case .decrement:
                fraction.wrappedValue = max(range.lowerBound, fraction.wrappedValue - 0.06)
            @unknown default:
                break
            }
        }
    }

    func togglePadInspector(tab: PadInspectorTab? = nil) {
        guard usesDockedInspector else {
            presentSheet(.inspector)
            return
        }
        DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
            if let tab {
                if showPadInspector && padInspectorTab == tab {
                    showPadInspector = false
                } else {
                    padInspectorTab = tab
                    showPadInspector = true
                }
            } else {
                showPadInspector.toggle()
            }
            if showPadInspector {
                if stageWidth < 1200 {
                    activeDockedArtifact = nil
                }
                coordinateReadingSplitForSidePane(sidePaneWidth: dockedInspectorWidth + 1)
            } else if activeDockedArtifact == nil {
                restoreReadingSplitAfterSidePane()
            }
        }
    }

    func openDockedArtifactPanel(_ payload: DockedArtifactPayload) {
        DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
            if stageWidth < 1200 {
                showPadInspector = false
            }
            activeDockedArtifact = payload
            let projectedArtifactWidth = max(340, stageWidth * CGFloat(artifactSplitFraction))
            coordinateReadingSplitForSidePane(sidePaneWidth: projectedArtifactWidth + 14)
        }
    }

    func closeDockedArtifactPanel() {
        DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
            activeDockedArtifact = nil
            if !showPadInspector {
                restoreReadingSplitAfterSidePane()
            }
        }
    }

    private func coordinateReadingSplitForSidePane(sidePaneWidth: CGFloat) {
        guard conversation.readingVolumeID != nil, readingSplitLayout == .split else { return }
        if stageWidth - sidePaneWidth < 720 {
            padSpaceNavigationControl?.onCollapseSidebar()
        }
        if stageWidth > 0 && stageWidth - sidePaneWidth < 680 {
            if readingLayoutBeforeSidePane == nil {
                readingLayoutBeforeSidePane = readingSplitLayout
            }
            readingSplitLayout = .chatOnly
        }
    }

    private func restoreReadingSplitAfterSidePane() {
        if let saved = readingLayoutBeforeSidePane {
            readingLayoutBeforeSidePane = nil
            readingSplitLayout = saved
        }
    }

    var dockedInspectorWidth: CGFloat {
        stageWidth >= 1120 ? 332 : 312
    }

    func openCitation(_ citation: ReadingCitation) {
        if let friend = conversation.activeBookFriend, citation.volumeID != friend.bookID { return }
        if supportsDetachedWindows && SceneWindowCoordinator.shared.routeCitationToDetachedReaderIfOpen(citation) {
            return
        }
        citationVolumeID = citation.volumeID
        readingRequest = ReadingRequest(citation: citation)
        if hasInlineBook {
            if readingSplitLayout == .chatOnly {
                DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
                    readingSplitLayout = .split
                }
            }
        } else {
            presentSheet(.originalBook)
        }
    }

    func popOutBookToDetachedWindow(volumeID: UUID, throughChapter: Int?, initialChapter: Int?) {
        guard supportsDetachedWindows else { return }
        if !SceneWindowCoordinator.shared.activateExistingReaderWindow(forBookVolumeID: volumeID) {
            openWindow(
                id: SceneWindowID.reader,
                value: ReaderWindowPayload(
                    volumeID: volumeID,
                    initialChapter: initialChapter,
                    sourceConversationID: conversation.id,
                    throughChapter: throughChapter
                )
            )
        }
        DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
            readingSplitLayout = .chatOnly
        }
    }

    func popOutArtifactToDetachedWindow(_ artifact: DockedArtifactPayload) {
        guard supportsDetachedWindows else { return }
        openWindow(
            id: SceneWindowID.artifact,
            value: ArtifactWindowPayload(
                language: artifact.language,
                code: artifact.code,
                title: conversation.title,
                sourceConversationID: conversation.id,
                followLatestByDefault: false
            )
        )
        if activeDockedArtifact != nil {
            closeDockedArtifactPanel()
        }
    }

    func originalBook(defaultID: UUID) -> some View {
        let id = citationVolumeID ?? conversation.activeBookFriend?.bookID ?? defaultID
        let limit = conversation.readingChapterLimits[id]
        let place = citationVolumeID == nil ? $readingPlace : $citationPlace
        return BookOriginalView(volumeID: id, throughChapter: limit, request: $readingRequest,
                                place: place,
                                companionID: citationVolumeID == nil && conversation.isCompanion(for: id) ? conversation.id : nil,
                                showsInlineFollowUp: regularReadingControls,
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
                                },
                                onPopOutToWindow: supportsDetachedWindows ? {
                                    popOutBookToDetachedWindow(
                                        volumeID: id,
                                        throughChapter: limit,
                                        initialChapter: place.wrappedValue.chapter
                                    )
                                } : nil,
                                onCaptureImage: { attachment in
                                    let candidate = draft.attachments + [attachment]
                                    do {
                                        try AttachmentProcessor.validate(candidate)
                                        draft.attachments = candidate
                                        if showsShelfReader {
                                            pendingReaderCoverDismissAction = focusReadingComposer
                                            showsShelfReader = false
                                        } else if sheetHandoff.active == .originalBook {
                                            dismissActiveSheet(then: focusReadingComposer)
                                        } else {
                                            focusReadingComposer()
                                        }
                                    } catch {
                                        presentHistoryError(error.localizedDescription)
                                    }
                                }) { citation in
            do { try draft.addReadingCitation(citation) }
            catch { presentHistoryError(error.localizedDescription); return }
            if showsShelfReader {
                pendingReaderCoverDismissAction = focusReadingComposer
                showsShelfReader = false
            } else if sheetHandoff.active == .originalBook {
                dismissActiveSheet(then: focusReadingComposer)
            } else {
                focusReadingComposer()
            }
        }
        .id("\(id)-\(limit ?? -1)-\(citationVolumeID != nil)")
    }

    func focusReadingComposer() {
        if hasInlineBook && readingSplitLayout == .bookOnly {
            focusOnShowingReadingChat = true
            readingSplitLayout = .split
        } else {
            inputFocused = true
        }
    }

    func readerNavigation(for id: UUID, close: @escaping () -> Void) -> some View {
        NavigationStack {
            originalBook(defaultID: id)
                .navigationTitle("原文").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成", action: close) } }
        }
    }

    var chatWithToolbar: some View {
        let draftTitle = (!usesPhoneWorkspace || horizontalSizeClass == .regular) && writingFirst ? draft.savedHeading(for: conversation) : nil
        let title = draftTitle ?? conversation.title
        let workspace = workspaceContent
                .environment(
                    \.openDockedArtifact,
                    horizontalSizeClass == .regular ? DockedArtifactAction(availability: artifactDock, open: openDockedArtifactPanel) : nil
                )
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
        .toolbar(.hidden, for: .tabBar)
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
                    } else if !conversation.isArenaMode && !conversation.isGroupMode {
                        if (usesPhoneWorkspace && horizontalSizeClass != .regular) || writingFirst {
                            Text(verbatim: title).font(.headline).lineLimit(1)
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
            }
            if (conversation.isGroupMode || conversation.isArenaMode) && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { knowledgeMenu(compact: true) }
                    .secondaryChatToolbarItem()
            }
            if usesPhoneWorkspace && horizontalSizeClass != .regular && writingFirst {
                ToolbarItem(placement: .topBarTrailing) { phoneStartModeMenu }
            }
            if !conversation.isGroupMode && !conversation.isArenaMode {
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
        .onChange(of: session.isGenerating) { wasGenerating, isNowGenerating in
            if wasGenerating && !isNowGenerating {
                AppPreferences.shared.triggerLightHaptic()
            }
        }
        .onChange(of: workspaceNavigation?.focusComposerForChatID, initial: true) { _, targetID in
            guard targetID == conversation.id else { return }
            workspaceNavigation?.focusComposerForChatID = nil
            focusReadingComposer()
        }
    }
    private func moreMenuSections() -> [UIMenuElement] {
        func action(_ title: String, _ symbol: String, disabled: Bool = false,
                    destructive: Bool = false, perform: @escaping () -> Void) -> UIAction {
            var attributes: UIMenuElement.Attributes = []
            if disabled { attributes.insert(.disabled) }
            if destructive { attributes.insert(.destructive) }
            return UIAction(title: title, image: UIImage(systemName: symbol), attributes: attributes) { _ in perform() }
        }

        var settings = [action(String(localized: "系统提示词与参数"), "slider.horizontal.3") { presentSheet(.settings) }]
        if !FriendMemorySubject.subjects(in: conversation).isEmpty {
            settings.append(action(String(localized: "好友持续记忆"), "brain.head.profile") { presentSheet(.friendMemory) })
        }
        if canManageLinkedFriend {
            let link = action(linkedFriendMenuTitle, linkedFriendMenuSymbol) { editLinkedFriend() }
            link.accessibilityIdentifier = "chat.linkFriend"
            settings.append(link)
        }

        if !conversation.isGroupMode && !conversation.isArenaMode {
            let scheduled = action(String(localized: "对话定时任务"), "clock.badge.plus") { presentSheet(.scheduledTasks) }
            scheduled.accessibilityIdentifier = "chat.scheduledTasks"
            settings.append(scheduled)
        }

        var book: [UIAction] = []
        if conversation.activeBookFriend != nil {
            if preferences.showsGroupChat {
                book.append(action(String(localized: "邀请进群"), "person.2.badge.plus") { presentSheet(.bookInvitation) })
            }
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
        history.append(action(String(localized: "重命名对话"), "pencil") {
            renameDraft = conversation.title
            showRenameAlert = true
        })
        history.append(action(String(localized: "AI 智能生成标题"), "sparkles",
                              disabled: isGeneratingTitle || snapshot.activeMessages.count < 2) {
            requestManualTitleGeneration()
        })

        var models: [UIAction] = []
        if preferences.showsArena || conversation.isArenaMode {
            models.append(action(String(localized: "配置多模型并发对比"), "square.split.2x1", disabled: session.isGenerating) {
                presentSheet(.arena)
            })
        }
        if conversation.isGroupMode || preferences.showsGroupChat {
            models.append(action(String(localized: "配置圆桌群聊角色"), "person.3") { presentSheet(.groupSetup) })
        }
        let export = action(String(localized: "分享与导出"), "square.and.arrow.up", disabled: snapshot.activeMessages.isEmpty) {
            presentSheet(.conversationExport)
        }
        let clear = action(String(localized: "清空当前消息记录"), "trash", disabled: snapshot.totalMessageCount == 0,
                           destructive: true) { confirmClear = true }
        return [settings, book, history, models, [export], [clear]].filter { !$0.isEmpty }.map {
            UIMenu(options: .displayInline, children: $0)
        }
    }

    private func requestManualTitleGeneration() {
        guard let target = SendTargetPlanner.titleTarget(in: conversation, providers: providers),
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
        Section {
            if !conversation.isGroupMode && !conversation.isArenaMode {
                Button {
                    presentSheet(.scheduledTasks)
                } label: {
                    Label("对话定时任务", systemImage: "clock.badge.plus")
                }
                .accessibilityIdentifier("chat.scheduledTasks")
            }
            Button {
                presentSheet(.settings)
            } label: {
                Label("系统提示词与参数", systemImage: "slider.horizontal.3")
            }
            if !FriendMemorySubject.subjects(in: conversation).isEmpty {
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
                if preferences.showsGroupChat {
                    Button {
                        presentSheet(.bookInvitation)
                    } label: {
                        Label("邀请进群", systemImage: "person.2.badge.plus")
                    }
                }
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
            .disabled(isGeneratingTitle || snapshot.activeMessages.count < 2)
        }

        if preferences.showsArena || conversation.isArenaMode || conversation.isGroupMode || preferences.showsGroupChat {
            Section {
                if preferences.showsArena || conversation.isArenaMode {
                    Button {
                        presentSheet(.arena)
                    } label: {
                        Label("配置多模型并发对比", systemImage: "square.split.2x1")
                    }
                    .disabled(session.isGenerating)
                }
                if conversation.isGroupMode || preferences.showsGroupChat {
                    Button {
                        presentSheet(.groupSetup)
                    } label: {
                        Label("配置圆桌群聊角色", systemImage: "person.3")
                    }
                }
            }
        }

        Section {
            Button {
                presentSheet(.conversationExport)
            } label: {
                Label("分享与导出", systemImage: "square.and.arrow.up")
            }
            .disabled(snapshot.activeMessages.isEmpty)
        }

        Section {
            Button(role: .destructive) {
                confirmClear = true
            } label: {
                Label("清空当前消息记录", systemImage: "trash")
            }
            .disabled(snapshot.totalMessageCount == 0)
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
                            padInspectorTab = .settings
                        },
                        onOpenCitation: { citation in
                            openCitation(citation)
                        }
                    )
                case .outline:
                    ChatInspectorOutlineContent(
                        conversation: conversation,
                        messages: activeMessages,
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

private struct ReadingChatPane<Timeline: View>: View {
    @ViewBuilder let timeline: () -> Timeline
    let onAppear: () -> Void

    var body: some View {
        timeline().onAppear(perform: onAppear)
    }
}

private struct ReadingNavigationActions: UIViewRepresentable {
    let inspectorActive: Bool
    let inspect: () -> Void
    let makeSections: () -> [UIMenuElement]

    final class InspectorButton: UIButton {
        private let symbol = UIImageView()

        override init(frame: CGRect) {
            super.init(frame: frame)
            symbol.frame = bounds
            symbol.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            symbol.contentMode = .center
            symbol.preferredSymbolConfiguration = .init(textStyle: .body, scale: .large)
            symbol.isAccessibilityElement = false
            addSubview(symbol)
        }

        required init?(coder: NSCoder) { return nil }

        override var isHighlighted: Bool {
            didSet { symbol.alpha = isHighlighted ? 0.5 : 1 }
        }

        func showPanel(_ active: Bool) {
            symbol.image = UIImage(systemName: active ? "rectangle.rightthird.inset.filled" : "sidebar.right")
            if active {
                accessibilityTraits.insert(.selected)
            } else {
                accessibilityTraits.remove(.selected)
            }
        }
    }

    final class Controls: UIView {
        let inspector = InspectorButton(type: .system)
        let more = ChatMoreActionsButton.makeMenuButton()
        var inspect: (() -> Void)?
        var inspectorActive: Bool?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isAccessibilityElement = false
            inspector.accessibilityLabel = String(localized: "会话检视器")
            inspector.accessibilityIdentifier = "chat.inspector"
            inspector.isPointerInteractionEnabled = true
            inspector.addTarget(self, action: #selector(openInspector), for: .primaryActionTriggered)
            addSubview(inspector)
            addSubview(more)
            accessibilityElements = [inspector, more]
        }

        required init?(coder: NSCoder) { return nil }

        @objc private func openInspector() { inspect?() }

        override var intrinsicContentSize: CGSize {
            CGSize(width: 2 * DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let half = bounds.width / 2
            let first = CGRect(x: bounds.minX, y: bounds.minY, width: half, height: bounds.height)
            let second = first.offsetBy(dx: half, dy: 0)
            let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
            inspector.frame = rtl ? second : first
            more.frame = rtl ? first : second
        }
    }

    func makeUIView(context: Context) -> Controls { Controls(frame: .zero) }

    func updateUIView(_ controls: Controls, context: Context) {
        controls.inspect = inspect
        controls.more.makeSections = makeSections
        if controls.inspectorActive != inspectorActive {
            controls.inspectorActive = inspectorActive
            controls.inspector.showPanel(inspectorActive)
        }
        let direction: UISemanticContentAttribute = context.environment.layoutDirection == .rightToLeft
            ? .forceRightToLeft : .forceLeftToRight
        if controls.semanticContentAttribute != direction {
            controls.semanticContentAttribute = direction
            controls.setNeedsLayout()
        }
    }
}

private struct ChatMoreActionsButton: UIViewRepresentable {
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
