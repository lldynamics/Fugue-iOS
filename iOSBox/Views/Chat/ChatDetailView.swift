import SwiftUI
import SwiftData
import UIKit
import FugueCore
import FuguePersistence

/// A deferred send is valid only for the conversation and draft the user submitted.
struct PendingComposerSend: Equatable {
    private let conversationID: UUID
    private let content: ChatDraft
    private let options: ComposerRequestOptions

    @MainActor
    init(conversationID: UUID, draft: ChatDraftState) {
        self.conversationID = conversationID
        content = ChatDraft(text: draft.text, attachments: draft.attachments, quotedText: draft.quotedText,
                            quoteOrigin: draft.quoteOrigin, quotedMaterials: draft.quotedMaterials,
                            pickedMentions: draft.pickedMentions, quotePreviewRange: draft.quotePreviewRange)
        options = draft.requestOptions
    }
}

enum QueuedFollowUpGuard {
    static func shouldAutoSend(
        wasQueued: Bool,
        wasManuallyStopped: Bool,
        latestReplyHasError: Bool,
        canSend: Bool,
        isAppActive: Bool,
        isLocked: Bool
    ) -> Bool {
        wasQueued && !wasManuallyStopped && !latestReplyHasError && canSend && isAppActive && !isLocked
    }
}

struct ChatDetailView: View {
    @Bindable var conversation: Conversation
    let expandedReadingWidth: CGFloat?
    let isLandingDraft: Bool
    let landingHeader: AnyView?
    var onOpenConversation: ((Conversation) -> Void)?
    var onToggleDrawer: (() -> Void)?
    @State var pendingPhoneEntry: PhoneComposeEntry?

    @Environment(AppEnvironment.self) var injectedAppEnvironment: AppEnvironment?
    @Environment(WorkspaceNavigation.self) var workspaceNavigation: WorkspaceNavigation?
    @Environment(\.padSpaceNavigationControl) var padSpaceNavigationControl
    @Environment(\.modelContext) var modelContext
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Environment(\.phoneWorkspaceWidth) var phoneWorkspaceWidth
    @Environment(\.phoneHistoryVisible) var phoneHistoryVisible
    @Environment(\.verticalSizeClass) var verticalSizeClass
    @Environment(\.usesPhoneWorkspace) var usesPhoneWorkspace
    @Environment(\.usesPhoneChatColumns) var usesPhoneChatColumns
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.colorScheme) var colorScheme
    @ScaledMetric(relativeTo: .body) var replyBodySize: CGFloat = 17
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.openWindow) var openWindow
    @Query(sort: \ProviderConfig.sortOrder) var providers: [ProviderConfig]

    enum ReadingSplitLayout: String, CaseIterable, Identifiable {
        case bookOnly
        case split
        case chatOnly

        var id: String { rawValue }

        func label(stacked: Bool?) -> String {
            switch self {
            case .bookOnly: return String(localized: "沉浸阅读")
            case .split:
                guard let stacked else { return String(localized: "书聊分屏") }
                return stacked ? String(localized: "上下分屏") : String(localized: "左右分屏")
            case .chatOnly: return String(localized: "聚焦对话")
            }
        }
    }

    @State var draft: ChatDraftState
    @State var readingRequest: ReadingRequest?
    @State var showsShelfReader = false
    @State var focusOnShowingReadingChat = false
    @SceneStorage("iosbox.scene.showPadInspector") var showPadInspector = false
    @SceneStorage("iosbox.scene.padInspectorTab") var padInspectorTab: PadInspectorTab = .overview
    @State var artifactDock = ArtifactDockAvailability()
    @State var activeDockedArtifact: DockedArtifactPayload?
    @State var collapsedArtifactSheet: DockedArtifactPayload?
    @SceneStorage("iosbox.scene.artifactSplitFraction") var artifactSplitFraction: Double = 0.46
    @State var artifactDragStartFraction: CGFloat?
    @State var stageWidth: CGFloat = 0
    @State var isStageDropTargeted = false
    @SceneStorage("iosbox.scene.readingSplitLayout") var readingSplitLayout: ReadingSplitLayout = .split
    @State var readingLayoutBeforeSidePane: ReadingSplitLayout?
    @SceneStorage("iosbox.scene.readingSplitFraction") var readingSplitFraction: Double?
    @State var readingDragStartFraction: CGFloat?
    @State var citationVolumeID: UUID?
    @State var citationPlace = BookReadingPlace()
    @State var readingPlace = BookReadingPlace()
    @State var hasInlineBook = false
    @State var sheetHandoff = SheetHandoffState<ChatActiveSheet>()
    @State var rowSheet: MessageRowSheet?
    @State var pendingSheetDismissAction: (() -> Void)?
    @State var pendingReaderCoverDismissAction: (() -> Void)?
    @State var infoAlert: ChatAlertItem?
    @State var modelDirectory = ChatModelDirectory()
    @State var showRenameAlert = false
    @State var showLinkFriendAlert = false
    @State var queuedFollowUp: PendingComposerSend?
    @State var quickToastText: String?
    @State var quickToastToken = UUID()
    @State var friendNameDraft = ""
    @State var renameDraft = ""
    @State var sendBlockedReason: SendOutcome?
    @State var sendingInterruption = false
    @State var pendingScrollMessageID: UUID?
    @State var openingPageLimit = ConversationTimelineSnapshot.openingPageSize
    @State var timelinePage: ConversationTimelineSnapshot.Page = .latest
    @State var timelineReadingPosition = TimelineReadingPosition()
    @State var replyTextReserve = ReplyTextReserve()
    @State var isGeneratingTitle = false
    @State var confirmClear = false
    @State var clearedHistory: ConversationBackup?
    @State var consent = AIConsentGate()
    var requestOptions: ComposerRequestOptions {
        get { draft.requestOptions }
        nonmutating set { draft.requestOptions = newValue }
    }
    @State var sendReview: ChatSendReview?
    @State var reviewedSend: (() -> Void)?
    var preferences: AppPreferences { appEnvironment.preferences }
    @State var entryRouter = SystemEntryRouter.shared
    @State var externalDocumentScanTrigger = 0
    @FocusState var inputFocused: Bool

    @State var isPinnedToBottom = true
    @State var isUserScrolling = false
    @State var latestRequest = 0

    init(
        conversation: Conversation,
        initialMessageID: UUID? = nil,
        isLandingDraft: Bool = false,
        landingHeader: AnyView? = nil,
        onOpenConversation: ((Conversation) -> Void)? = nil,
        onToggleDrawer: (() -> Void)? = nil,
        expandedReadingWidth: CGFloat? = nil,
        phoneEntry: PhoneComposeEntry? = nil
    ) {
        self.expandedReadingWidth = expandedReadingWidth
        self.isLandingDraft = isLandingDraft
        self.landingHeader = landingHeader
        self.conversation = conversation
        self.onOpenConversation = onOpenConversation
        self.onToggleDrawer = onToggleDrawer
        _pendingPhoneEntry = State(initialValue: phoneEntry)
        _pendingScrollMessageID = State(initialValue: initialMessageID)
        _isPinnedToBottom = State(initialValue: initialMessageID == nil)
        _draft = State(initialValue: ChatDraftStore.shared.state(for: conversation.id))
    }

    var appEnvironment: AppEnvironment { injectedAppEnvironment ?? .shared }
    var chat: ChatRuntime { appEnvironment.chat }
    var theme: DS.AccentTheme { preferences.accentTheme }

    func openBookConversation(_ chat: Conversation) {
        if let onOpenConversation { onOpenConversation(chat) }
        else if let workspaceNavigation { workspaceNavigation.openConversation(id: chat.id) }
        else { entryRouter.conversationID = chat.id }
    }

    var session: ConversationSession {
        chat.sessions.session(for: conversation.id)
    }

    var timelineSnapshot: ConversationTimelineSnapshot {
        session.snapshot(for: conversation, hiddenCallIDs: [])
    }

    var activeMessages: [ChatMessage] { timelineSnapshot.activeMessages }

    var availableTargets: [ResolvedModelTarget] {
        SendTargetPlanner.availableTargets(from: providers)
    }

    var needsAPIKeyBanner: Bool {
        let targets: [ResolvedModelTarget]
        if conversation.isGroupMode {
            targets = conversation.activeGroupMembers.map(\.target)
        } else if let primary = requestOptions.temporaryTarget ?? conversation.primaryTarget {
            targets = [primary] + AssistancePolicy.fallbacks(after: primary, settings: conversation.assistanceSettings,
                providers: providers, requiresVision: draft.attachments.contains { $0.kind == .image })
        } else {
            return true
        }
        return !targets.contains(where: isReady)
    }

    var unreadyPeerSummary: String? {
        guard !needsAPIKeyBanner else { return nil }
        if conversation.isGroupMode {
            let unready = conversation.activeGroupMembers.filter { !isReady($0.target) }
            guard !unready.isEmpty else { return nil }
            let labels = unready.map { "\($0.displayLabel)（\($0.target.providerName)）" }
                .joined(separator: String(localized: "、"))
            return String(localized: "部分群成员模型尚未就绪：\(labels)，轮到其发言时可能报错。")
        }
        return nil
    }

    func isReady(_ target: ResolvedModelTarget) -> Bool {
        guard let provider = providers.first(where: { $0.id == target.providerID }) else { return false }
        return provider.isReadyForChat && provider.enabledModels.contains { $0.id == target.modelID }
    }

    func prepareDraftModels(chooseInitial: Bool) {
        guard !appEnvironment.lockController.effectiveIsLocked(),
              !conversation.isGroupMode, timelineSnapshot.totalMessageCount == 0 else { return }
        let configured = providers.filter(\.hasConfiguredChatAPI)
        let available = configured.flatMap { provider in provider.enabledModels.map { provider.makeTarget(for: $0) } }
        let legacyIDs = configured.flatMap { provider in
            provider.models.filter { $0.retiredStarterDefault == true && $0.catalogStatus == .unlisted }
                .map { provider.makeTarget(for: $0).id }
        }
        let protected = [preferences.defaultTargetID, conversation.assistanceSettings.privatePersona?.target.id].compactMap { $0 }
        let awaitingActivation = Set(providers.filter { $0.isRestoredFromBackup && !$0.hasConfiguredChatAPI }.map(\.id))
        conversation.updateDraftModel(from: available, replacingLegacy: Set(legacyIDs).subtracting(protected),
                                      preservingUnavailableProviders: awaitingActivation)
        let selections = [conversation.primaryTarget].compactMap { $0 }
        let ids = Set(selections.map(\.providerID))
        modelDirectory.update(configured: configured, automaticIDs: ids.isEmpty && chooseInitial ? nil : ids, in: modelContext)
    }

    func quoteAndFocus(_ text: String, from message: ChatMessage) {
        draft.addReplyQuote(text, origin: .message(conversationID: conversation.id, messageID: message.id))
        inputFocused = true
    }

    func messageActions(for msg: ChatMessage, isGenerating: Bool) -> MessageRowActions {
        var actions = MessageRowActions()
        actions.onOpenCitation = { openCitation($0) }
        actions.onOpenQuoteOrigin = { openQuoteOrigin($0) }
        actions.onPresentSheet = { rowSheet = $0 }
        actions.onPresentAlert = { infoAlert = $0 }
        // Legacy comparisons remain readable and editable as history, but do not
        // expose branch/revision switching or generation against an archived candidate.
        let isGroup = conversation.isGroupMode
        let isHistoricalComparison = msg.comparisonGroupID != nil
        if !isHistoricalComparison {
            actions.onSwitchBranch = { targetMsg in
                do {
                    try ConversationTree.saveBranchSwitch(to: targetMsg, in: conversation, context: modelContext)
                } catch {
                    presentHistoryError(String(localized: "更改未保存，请重试。"))
                }
            }
        }
        if msg.role == .assistant && !isHistoricalComparison && !isGroup {
            if !isGenerating && !msg.assistanceMetadata.isExcludedFromContext {
                actions.onMarkStageConclusion = { selection in
                    presentSheet(.stageSummary(marking: msg.id, selection: selection))
                }
            }
            actions.onSelectRevision = { revIndex in
                if !chat.mutations.selectRevision(index: revIndex, for: msg, context: modelContext) {
                    presentHistoryError(String(localized: "更改未保存，请重试。"))
                }
            }
            actions.onRegenerateWithOverride = { chosen in
                retry(msg, override: chosen)
            }
            actions.onContinueGeneration = {
                continueReply(msg)
            }
        }
        if msg.role == .assistant {
            actions.onToggleSpeak = { toggleSpeechWithOptionalCloud(for: msg) }
        }
        if !isHistoricalComparison && !isGroup {
            actions.onRegenerate = { retry(msg) }
            actions.onRegenerateWithCurrentModel = { retry(msg, override: conversation.primaryTarget) }
            if msg.role == .user {
                actions.onEditAndResend = { edited in editAndResend(msg, text: edited) }
            }
        }
        if msg.role != .system {
            if !isGroup { actions.onQuote = { quoteAndFocus($0, from: msg) } }
            actions.onToggleBookmark = {
                if !chat.mutations.toggleBookmark(for: msg, context: modelContext) {
                    presentHistoryError(String(localized: "更改未保存，请重试。"))
                }
            }
            if !preferences.simpleDailyMode && !isGroup {
                actions.onToggleExcludeFromContext = {
                    if !chat.mutations.toggleContextExclusion(for: msg, context: modelContext) {
                        presentHistoryError(String(localized: "更改未保存，请重试。"))
                    }
                }
                actions.onForkConversation = {
                    do {
                        let forked = try chat.mutations.forkConversation(upTo: msg, in: conversation, context: modelContext)
                        onOpenConversation?(forked)
                    } catch { presentHistoryError(error.localizedDescription) }
                }
            }
        }
        if !isGroup {
            actions.onDeleteMessage = {
                Task {
                    await chat.mutations.deleteSingleMessage(msg, in: conversation, context: modelContext)
                }
            }
        }
        return actions
    }
    private var isActiveCommandScene: Bool {
        workspaceNavigation?.isActiveCommandTarget(fallbackScenePhase: scenePhase)
            ?? WorkspaceNavigation.isFallbackActiveScene(scenePhase: scenePhase)
    }

    private func consumePendingChatToolRequestIfNeeded() {
        guard isActiveCommandScene,
              let request = entryRouter.pendingChatToolRequest,
              request.conversationID == conversation.id else { return }
        entryRouter.pendingChatToolRequest = nil
        pendingReaderCoverDismissAction = nil
        showsShelfReader = false
        reviewedSend = nil
        sendReview = nil
        if request.tool == .scanDocument {
            dismissActiveSheet()
        } else if sheetHandoff.active != nil && sheetHandoff.active != .audioTranscription {
            dismissActiveSheet()
        }
        ModalPresentationGate.performWhenClear(
            extraCheck: {
                workspaceNavigation?.activeModal != nil
                    || showsShelfReader
                    || sendReview != nil
                    || (request.tool == .scanDocument && sheetHandoff.isPresentingOrDismissing)
            }
        ) {
            guard !conversation.isDeleted else { return }
            switch request.tool {
            case .voiceNote:
                presentSheet(.audioTranscription)
            case .scanDocument:
                externalDocumentScanTrigger += 1
            }
        }
    }

    private func presentInspectorOrSheet(tab: PadInspectorTab, fallback: ChatActiveSheet) {
        if usesDockedInspector { togglePadInspector(tab: tab) } else { presentSheet(fallback) }
    }

    private func copyLatestAssistantReply() {
        guard let latest = activeMessages.last(where: {
            $0.role == .assistant && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { return }
        UIPasteboard.general.string = latest.content
        preferences.triggerLightHaptic()
        let token = UUID()
        quickToastToken = token
        quickToastText = String(localized: "已复制最新回复")
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            await MainActor.run {
                if quickToastToken == token {
                    quickToastText = nil
                }
            }
        }
    }

    private func regenerateLatestAssistantReply() {
        guard let latest = activeMessages.last(where: {
            $0.role == .assistant && $0.comparisonGroupID == nil && !$0.isStreaming
        }) else { return }
        retry(latest)
    }

    private var chatWithCommandHandlers: some View {
        chatWithDraftControls
            .safeAreaInset(edge: .top, spacing: 0) {
                if let pending = session.unsavedTurn {
                    VStack(alignment: .leading, spacing: 4) {
                        Label {
                            Text("本轮回复还没保存到本机", tableName: "TurnSaveStatus")
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                        }
                        .bold()
                        if pending.retryFailed {
                            Text("仍未保存。请检查可用空间，或先复制回复再退出。", tableName: "TurnSaveStatus")
                        } else {
                            Text("退出应用可能会丢失回复。重试只保存，不会重新生成。", tableName: "TurnSaveStatus")
                        }
                        HStack {
                            Button("重试保存") { session.retrySavingTurn() }
                            if !pending.answerText.isEmpty {
                                Button { UIPasteboard.general.string = pending.answerText } label: {
                                    Text("复制回复", tableName: "TurnSaveStatus")
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    .font(.footnote)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .fugueToggleInspector)) { _ in
                guard isActiveCommandScene else { return }
                togglePadInspector()
            }
            .onReceive(NotificationCenter.default.publisher(for: .fugueFocusComposer)) { _ in
                guard isActiveCommandScene else { return }
                focusReadingComposer()
            }
            .onReceive(NotificationCenter.default.publisher(for: .fugueFindInConversation)) { _ in
                guard isActiveCommandScene else { return }
                presentInspectorOrSheet(tab: .outline, fallback: .search)
            }
            .onReceive(NotificationCenter.default.publisher(for: .fugueOpenChatSettings)) { _ in
                guard isActiveCommandScene else { return }
                presentInspectorOrSheet(tab: .settings, fallback: .settings)
            }
            .onReceive(NotificationCenter.default.publisher(for: .fugueOpenModelPicker)) { _ in
                guard isActiveCommandScene, !conversation.isGroupMode, !session.isGenerating else { return }
                beginModelSetup()
            }
            .onReceive(NotificationCenter.default.publisher(for: .fugueCopyLastReply)) { _ in
                guard isActiveCommandScene else { return }
                copyLatestAssistantReply()
            }
            .onReceive(NotificationCenter.default.publisher(for: .fugueRegenerateLastReply)) { _ in
                guard isActiveCommandScene, !conversation.isGroupMode, !session.isGenerating else { return }
                regenerateLatestAssistantReply()
            }
            .onReceive(NotificationCenter.default.publisher(for: .fugueStopGeneration)) { _ in
                guard isActiveCommandScene, session.isGenerating else { return }
                queuedFollowUp = nil
                chat.stop(for: conversation.id)
            }
            .overlay(alignment: .top) { quickToastOverlay }
            .dsAnimation(.snappy(duration: 0.2), value: quickToastText)
    }

    @ViewBuilder
    private var quickToastOverlay: some View {
        if let quickToastText {
            Text(verbatim: quickToastText)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.vertical, DS.Spacing.xs)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
                .padding(.top, DS.Spacing.sm)
                .allowsHitTesting(false)
                .transition(.move(edge: .top).combined(with: .opacity))
                .accessibilityIdentifier("chat.quickToast")
        }
    }

    var body: some View {
        chatWithCommandHandlers
        .onChange(of: conversation.readingVolumeID) { _, _ in
            readingRequest = nil
            citationVolumeID = nil
            citationPlace = BookReadingPlace()
            readingPlace = BookReadingPlace()
        }
        .onChange(of: conversation.toolAuthorizationEpoch) { _, _ in
            chat.tools.cancelApprovals(in: conversation.id)
        }
        .sheet(item: $sheetHandoff.active, onDismiss: handleActiveSheetDismiss) { sheet in
            // Resolve the selected sheet’s view type when the sheet opens.
            AnyView(sheetContent(for: sheet))
        }
        .modifier(MessageRowSheetHost(sheet: $rowSheet))
        .sheet(item: $collapsedArtifactSheet) { item in
            ArtifactPreviewSheet(language: item.language, code: item.code)
        }
        .sheet(item: $sendReview, onDismiss: {
            let action = reviewedSend
            reviewedSend = nil
            action?()
        }) { review in
            ChatSendReviewSheet(review: review) { selected in
                reviewedSend = { review.send(selected) }
                sendReview = nil
            }
        }
        .onChange(of: entryRouter.pendingChatToolRequest, initial: true) { _, _ in
            consumePendingChatToolRequestIfNeeded()
        }
        .onChange(of: isActiveCommandScene) { _, isActive in
            if isActive { consumePendingChatToolRequestIfNeeded() }
        }
        .fullScreenCover(isPresented: $showsShelfReader, onDismiss: handleReaderCoverDismiss) {
            if let id = conversation.readingVolumeID {
                AnyView(readerNavigation(for: id) { showsShelfReader = false })
            }
        }
        .environment(\.prepareReadingDraft, readingDraftAction)
        .onChange(of: conversation.isGroupMode) { _, multi in
            if multi {
                requestOptions.temporaryTarget = nil
            }
        }
        .alert("设为好友", isPresented: $showLinkFriendAlert) {
            TextField("好友名称", text: $friendNameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") { saveLinkedFriendName(friendNameDraft) }
                .disabled(LinkedConversationFriend.normalizedName(friendNameDraft) == nil)
        } message: {
            Text("从好友列表继续这段原对话，保留现有聊天记录。")
        }
        .alert("重命名对话", isPresented: $showRenameAlert) {
            TextField("对话标题", text: $renameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let t = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty {
                    let previousTitle = conversation.title
                    let previousSettings = conversation.assistanceSettingsData
                    conversation.rename(to: t)
                    do {
                        try modelContext.save()
                    } catch {
                        conversation.title = previousTitle
                        conversation.assistanceSettingsData = previousSettings
                        presentHistoryError(String(localized: "更改未保存，请重试。"))
                    }
                }
            }
        }
        .alert(
            sendBlockedTitle,
            isPresented: Binding(
                get: { sendBlockedReason != nil },
                set: { if !$0 { sendBlockedReason = nil } }
            )
        ) {
            if sendBlockedReason == .noAvailableModel {
                Button(canPickConnectedModel ? String(localized: "选择模型") : String(localized: "去配置")) { beginModelSetup() }
            }
            Button("好", role: .cancel) {}
        } message: {
            Text(sendBlockedMessage)
        }
    }
}
