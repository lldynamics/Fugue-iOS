import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
                                    readingLayoutPicker(compact: dynamicTypeSize.isAccessibilitySize)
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
                                : max(300, min(geometry.size.width - 300, geometry.size.width * CGFloat(readingSplitFraction)))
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
                                    readingLayoutPicker(compact: dynamicTypeSize.isAccessibilitySize || geometry.size.width < 900)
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
                            practiceTimeline
                                .onAppear {
                                    if focusOnShowingReadingChat {
                                        focusOnShowingReadingChat = false
                                        inputFocused = true
                                    }
                                }
                        }
                    }
                }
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
            if usesPhoneWorkspace { phoneWritingWorkspace } else { writingWorkspace }
        } else {
            practiceTimeline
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
                readingSplitFraction = 0.56
            }
        }
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    let start = readingDragStartFraction ?? CGFloat(readingSplitFraction)
                    if readingDragStartFraction == nil { readingDragStartFraction = start }
                    let delta = value.translation.width / max(totalWidth, 1)
                    readingSplitFraction = Double(min(max(start + delta, 0.36), 0.72))
                }
                .onEnded { _ in
                    readingDragStartFraction = nil
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("调节原文与对话分栏宽度")
        .accessibilityValue(Text("\(Int((readingSplitFraction * 100).rounded()))%"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                readingSplitFraction = min(0.72, readingSplitFraction + 0.06)
            case .decrement:
                readingSplitFraction = max(0.36, readingSplitFraction - 0.06)
            @unknown default:
                break
            }
        }
    }

    func artifactSplitDivider(availableWidth: CGFloat) -> some View {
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
                artifactSplitFraction = 0.46
            }
        }
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    let start = artifactDragStartFraction ?? CGFloat(artifactSplitFraction)
                    if artifactDragStartFraction == nil { artifactDragStartFraction = start }
                    let delta = -value.translation.width / max(availableWidth, 1)
                    artifactSplitFraction = Double(min(max(start + delta, 0.30), 0.62))
                }
                .onEnded { _ in
                    artifactDragStartFraction = nil
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("调节画布预览分栏宽度")
        .accessibilityValue(Text("\(Int((artifactSplitFraction * 100).rounded()))%"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                artifactSplitFraction = min(0.62, artifactSplitFraction + 0.06)
            case .decrement:
                artifactSplitFraction = max(0.30, artifactSplitFraction - 0.06)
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
        if !usesPhoneWorkspace && SceneWindowCoordinator.shared.routeCitationToDetachedReaderIfOpen(citation) {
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
        guard !usesPhoneWorkspace, UIApplication.shared.supportsMultipleScenes else { return }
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
        guard !usesPhoneWorkspace, UIApplication.shared.supportsMultipleScenes else { return }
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
        let currentPlace = citationVolumeID == nil ? readingPlace : citationPlace
        return BookOriginalView(volumeID: id, throughChapter: limit, request: $readingRequest,
                                place: citationVolumeID == nil ? $readingPlace : $citationPlace,
                                companionID: citationVolumeID == nil && conversation.isCompanion(for: id) ? conversation.id : nil,
                                showsInlineFollowUp: !usesPhoneWorkspace,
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
                                onPopOutToWindow: (!usesPhoneWorkspace && UIApplication.shared.supportsMultipleScenes) ? {
                                    popOutBookToDetachedWindow(
                                        volumeID: id,
                                        throughChapter: limit,
                                        initialChapter: currentPlace.chapter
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
        let draftTitle = !usesPhoneWorkspace && writingFirst ? draft.savedHeading(for: conversation) : nil
        let title = draftTitle ?? conversation.title
        let inspectorWidth: CGFloat = (usesDockedInspector && showPadInspector) ? (dockedInspectorWidth + 1) : 0
        let availableForChatAndArtifact = max(0, stageWidth - inspectorWidth)
        let artifactPaneWidth = min(
            max(340, availableForChatAndArtifact * CGFloat(artifactSplitFraction)),
            max(340, availableForChatAndArtifact - 380)
        )
        return HStack(spacing: 0) {
            workspaceContent
                .environment(
                    \.openDockedArtifact,
                    usesDockedInspector ? { payload in
                        openDockedArtifactPanel(payload)
                    } : nil
                )
                .environment(
                    \.openDetachedArtifactWindow,
                    (!usesPhoneWorkspace && UIApplication.shared.supportsMultipleScenes)
                        ? DetachedArtifactWindowAction { payload in
                            popOutArtifactToDetachedWindow(payload)
                        }
                        : nil
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if usesDockedInspector, let artifact = activeDockedArtifact {
                artifactSplitDivider(availableWidth: availableForChatAndArtifact)
                ArtifactDockedCanvasView(
                    artifact: artifact,
                    onPopOutToWindow: (!usesPhoneWorkspace && UIApplication.shared.supportsMultipleScenes) ? {
                        popOutArtifactToDetachedWindow(artifact)
                    } : nil
                ) {
                    closeDockedArtifactPanel()
                }
                .frame(width: stageWidth > 0 ? artifactPaneWidth : 420)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            if usesDockedInspector && showPadInspector {
                Divider()
                dockedInspectorPanel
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
            let fits = width >= 880
            canFitInspector = fits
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
        .dsAnimation(.snappy(duration: 0.22), value: showPadInspector)
        .dsAnimation(.snappy(duration: 0.22), value: activeDockedArtifact != nil)
        .background(DS.Surface.canvas.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if let onToggleDrawer {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onToggleDrawer) {
                        Image(systemName: usesPhoneWorkspace ? "line.3.horizontal" : "sidebar.left")
                            .font(.body.weight(.semibold))
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .hoverEffect(.highlight)
                    .accessibilityLabel("对话列表")
                    .accessibilityIdentifier("chat.history")
                }
            }
            ToolbarItem(placement: .principal) {
                if let friend = conversation.activeBookFriend {
                    BookChatHeading(friend: friend, title: conversation.title) { presentSheet(.bookProgress) }
                        .disabled(session.isGenerating)
                } else if !conversation.isArenaMode && !conversation.isGroupMode {
                    if usesPhoneWorkspace || writingFirst {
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
            if (conversation.isGroupMode || conversation.isArenaMode) && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { knowledgeMenu(compact: true) }
            }
            if usesPhoneWorkspace && writingFirst {
                ToolbarItem(placement: .topBarTrailing) { phoneStartModeMenu }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    preferences.triggerSelectionHaptic()
                    togglePadInspector()
                } label: {
                    Image(systemName: "sidebar.right")
                        .symbolVariant(usesDockedInspector && showPadInspector ? .fill : .none)
                }
                .hoverEffect(.highlight)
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
                            .disabled(session.isGenerating)
                    }

                    Divider()

                    Button {
                        presentSheet(.search)
                    } label: {
                        Label("会话内查找与收藏", systemImage: "magnifyingglass")
                    }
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
                        if let target = SendTargetPlanner.titleTarget(in: conversation, providers: providers) {
                            authorize([target]) {
                                isGeneratingTitle = true
                                Task {
                                    defer { isGeneratingTitle = false }
                                    _ = await chat.jobs.generateSmartTitle(for: conversation, providers: providers, context: modelContext)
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
                        .disabled(session.isGenerating)
                    }

                    if conversation.isGroupMode || preferences.showsGroupChat {
                        Button { presentSheet(.groupSetup) } label: {
                            Label("配置圆桌群聊角色", systemImage: "person.3")
                        }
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
    var usesDockedInspector: Bool {
        !usesPhoneWorkspace && canFitInspector
    }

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
