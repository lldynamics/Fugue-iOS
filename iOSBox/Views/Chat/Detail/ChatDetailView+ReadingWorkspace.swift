import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension ChatDetailView {
    var supportsDetachedWindows: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && UIApplication.shared.supportsMultipleScenes
    }

    private var regularReadingControls: Bool {
        horizontalSizeClass == .regular && stageWidth >= 560
    }

    var showsModelInReadingHeader: Bool {
        regularReadingControls && conversation.readingVolumeID != nil
            && conversation.activeBookFriend == nil && !conversation.isGroupMode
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
            } onStacked: {
                // ArrangementView can replace the initial side-by-side estimate with
                // stacked panes. The lazy list may retain an empty bottom viewport.
                guard isPinnedToBottom, !isUserScrolling, timelinePage == .latest,
                      pendingScrollMessageID == nil, !inputFocused,
                      session.snapshot(for: conversation, hiddenCallIDs: []).activeMessages.count >
                        ConversationTimelineSnapshot.pageSize else { return }
                latestRequest &+= 1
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

                let bookFraction = ReadingSplitGeometry.bookFraction(
                    width: readingWidth, isPad: UIDevice.current.userInterfaceIdiom == .pad,
                    saved: readingSplitFraction
                )
                ReadingWorkspaceLayout(fraction: bookFraction,
                                       showBook: showBook, showChat: showChat) {
                    book
                } chat: {
                    chatColumn
                } divider: {
                    readingSplitDivider(totalWidth: readingWidth, bookFraction: bookFraction)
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
                    else { padSpaceNavigationControl?.readingFocus.wrappedValue = false }
                }
                .onChange(of: readingSplitLayout) { _, layout in
                    if layout != .split { padSpaceNavigationControl?.readingFocus.wrappedValue = false }
                }
            }
            .onDisappear { hasInlineBook = false }
        } else if writingFirst {
            if usesPhoneWorkspace {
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
            if readingSplitLayout == .bookOnly && showsModelInReadingHeader {
                HStack {
                    modelPickerButton()
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(minHeight: DS.TouchTarget.minimum)
                Divider()
            }
            originalBook(defaultID: volumeID, readingLayoutControl: AnyView(readingLayoutPicker(compact: true, iconOnly: true)))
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
                    knowledgeMenu(compact: dynamicTypeSize.isAccessibilitySize || (conversation.activeBookFriend != nil && !wide))
                }
                Spacer(minLength: 0)
                if wide && readingSplitLayout == .split, let focus = padSpaceNavigationControl?.readingFocus {
                    Button {
                        DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
                            focus.wrappedValue.toggle()
                        }
                    } label: {
                        Label(focus.wrappedValue ? String(localized: "退出专注伴读") : String(localized: "专注伴读"),
                              systemImage: focus.wrappedValue ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("reading.focus")
                    .hoverEffect(.highlight)
                } else if wide && readingSplitLayout == .chatOnly {
                    readingLayoutPicker(compact: dynamicTypeSize.isAccessibilitySize || width < 1020)
                } else if !wide {
                    Button {
                        citationVolumeID = nil
                        readingRequest = nil
                        presentSheet(.originalBook)
                    } label: {
                        Label(dynamicTypeSize.isAccessibilitySize ? String(localized: "原文") : String(localized: "打开书籍"),
                              systemImage: "book")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    }
                    .accessibilityLabel("打开书籍")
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

    func readingLayoutPicker(compact: Bool, iconOnly: Bool = false) -> some View {
        ReadingLayoutPicker(readingSplitLayout: $readingSplitLayout, compact: compact, iconOnly: iconOnly)
    }

    private func readingSplitDivider(totalWidth: CGFloat, bookFraction: Double) -> some View {
        splitDivider(
            totalWidth: totalWidth,
            fraction: Binding(get: { bookFraction }, set: { readingSplitFraction = $0 }),
            dragStart: $readingDragStartFraction,
            reset: { readingSplitFraction = nil },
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
            reset: { artifactSplitFraction = 0.46 },
            range: 0.30...0.62,
            directionSign: -1,
            accessibilityLabel: "调节画布预览分栏宽度"
        )
    }

    private func splitDivider(
        totalWidth: CGFloat,
        fraction: Binding<Double>,
        dragStart: Binding<CGFloat?>,
        reset: @escaping () -> Void,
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
        .frame(width: ReadingSplitGeometry.dividerWidth)
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
        #if os(macOS)
        .pointerStyle(.columnResize)
        #endif
        .onTapGesture(count: 2) {
            preferences.triggerLightHaptic()
            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
                reset()
            }
        }
        .gesture(
            // The handle moves during the gesture. Measure from a fixed coordinate space.
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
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

    func restoreReadingSplitAfterSidePane() {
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

    func originalBook(defaultID: UUID, readingLayoutControl: AnyView? = nil) -> some View {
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
                                readingLayoutControl: readingLayoutControl,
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
            let previousQuote = draft.quotedText
            let previousText = draft.text
            do { try draft.addReadingCitation(citation) }
            catch { presentHistoryError(error.localizedDescription); return }
            if draft.quotedText != previousQuote || draft.text != previousText {
                preferences.triggerSelectionHaptic()
            }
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
}

private struct ReadingChatPane<Timeline: View>: View {
    @Environment(\.readingPanesStacked) private var stacked
    @ViewBuilder let timeline: () -> Timeline
    let onAppear: () -> Void
    let onStacked: () -> Void

    var body: some View {
        timeline()
            .onAppear(perform: onAppear)
            .onChange(of: stacked) { _, new in
                if new == true { onStacked() }
            }
    }
}

struct ReadingNavigationActions: UIViewRepresentable {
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

private struct ReadingLayoutPicker: View {
    @Environment(\.readingPanesStacked) private var stacked
    @Binding var readingSplitLayout: ChatDetailView.ReadingSplitLayout
    let compact: Bool
    let iconOnly: Bool

    var body: some View {
        let choices = Picker("阅读布局", selection: $readingSplitLayout) {
            ForEach(ChatDetailView.ReadingSplitLayout.allCases) { mode in
                Text(mode.label(stacked: stacked)).tag(mode)
            }
        }
        if compact {
            Menu {
                choices
            } label: {
                HStack(spacing: 4) {
                    if iconOnly {
                        Image(systemName: stacked == true ? "rectangle.split.1x2" : "rectangle.split.2x1")
                    } else {
                        Text(readingSplitLayout.label(stacked: stacked))
                        Image(systemName: "chevron.down").font(.caption)
                    }
                }
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
            }
            .layoutPriority(1)
            .accessibilityLabel(Text("阅读布局"))
            .accessibilityValue(Text(readingSplitLayout.label(stacked: stacked)))
            .accessibilityIdentifier("reading.layoutMode")
        } else {
            choices.pickerStyle(.segmented)
                .frame(maxWidth: 250)
                .accessibilityIdentifier("reading.layoutMode")
        }
    }
}
