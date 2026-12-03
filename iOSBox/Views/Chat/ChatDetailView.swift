import SwiftUI
import SwiftData
import UIKit

struct ChatDetailView: View {
    @Bindable var conversation: Conversation
    let isLandingDraft: Bool
    var onOpenConversation: ((Conversation) -> Void)?
    var onToggleDrawer: (() -> Void)?
    @State var pendingPhoneEntry: PhoneComposeEntry?

    @Environment(AppEnvironment.self) var injectedAppEnvironment: AppEnvironment?
    @Environment(WorkspaceNavigation.self) var workspaceNavigation: WorkspaceNavigation?
    @Environment(\.padSpaceNavigationControl) var padSpaceNavigationControl
    @Environment(\.modelContext) var modelContext
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Environment(\.usesPhoneWorkspace) var usesPhoneWorkspace
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.openWindow) var openWindow
    @Query(sort: \ProviderConfig.sortOrder) var providers: [ProviderConfig]
    @Query(sort: \AssistantPreset.sortOrder) var presets: [AssistantPreset]

    enum ReadingSplitLayout: String, CaseIterable, Identifiable {
        case bookOnly
        case split
        case chatOnly

        var id: String { rawValue }

        var label: String {
            switch self {
            case .bookOnly: return String(localized: "沉浸阅读")
            case .split: return String(localized: "书聊并排")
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
    @State var canFitInspector = false
    @State var activeDockedArtifact: DockedArtifactPayload?
    @State var collapsedArtifactSheet: DockedArtifactPayload?
    @SceneStorage("iosbox.scene.artifactSplitFraction") var artifactSplitFraction: Double = 0.46
    @State var artifactDragStartFraction: CGFloat?
    @State var stageWidth: CGFloat = 0
    @State var isStageDropTargeted = false
    @SceneStorage("iosbox.scene.readingSplitLayout") var readingSplitLayout: ReadingSplitLayout = .split
    @State var readingLayoutBeforeSidePane: ReadingSplitLayout?
    @SceneStorage("iosbox.scene.readingSplitFraction") var readingSplitFraction: Double = 0.56
    @State var readingDragStartFraction: CGFloat?
    @State var citationVolumeID: UUID?
    @State var citationPlace = BookReadingPlace()
    @State var readingPlace = BookReadingPlace()
    @State var hasInlineBook = false
    @State var sheetHandoff = SheetHandoffState<ChatActiveSheet>()
    @State var pendingSheetDismissAction: (() -> Void)?
    @State var pendingReaderCoverDismissAction: (() -> Void)?
    @State var infoAlert: ChatAlertItem?
    @State var modelDirectory = ChatModelDirectory()
    @State var showRenameAlert = false
    @State var renameDraft = ""
    @State var sendBlockedReason: SendOutcome?
    @State var sendingInterruption = false
    @State var pendingScrollMessageID: UUID?
    @State var questionNavigationAnchor: UUID?
    @State var arenaSearchFocus: MessageSearchFocus?
    @State var isGeneratingTitle = false
    @State var confirmClear = false
    @State var clearedHistory: ConversationBackup?
    @State var consent = AIConsentGate()
    @State var requestOptions = ComposerRequestOptions()
    @State var sendReview: ChatSendReview?
    @State var reviewedSend: (() -> Void)?
    @State var preferences = AppPreferences.shared
    @State var entryRouter = SystemEntryRouter.shared
    @State var externalDocumentScanTrigger = 0
    @FocusState var inputFocused: Bool

    @State var isPinnedToBottom = true
    @State var isUserScrolling = false

    init(
        conversation: Conversation,
        initialMessageID: UUID? = nil,
        isLandingDraft: Bool = false,
        onOpenConversation: ((Conversation) -> Void)? = nil,
        onToggleDrawer: (() -> Void)? = nil,
        phoneEntry: PhoneComposeEntry? = nil
    ) {
        self.isLandingDraft = isLandingDraft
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
        else { SystemEntryRouter.shared.conversationID = chat.id }
    }

    var session: ConversationSession {
        chat.sessions.session(for: conversation.id)
    }

    var activeMessages: [ChatMessage] {
        session.snapshot(for: conversation, hiddenCallIDs: []).activeMessages
    }

    var availableTargets: [ResolvedModelTarget] {
        SendTargetPlanner.availableTargets(from: providers)
    }

    var needsAPIKeyBanner: Bool {
        let targets: [ResolvedModelTarget]
        if conversation.isGroupMode {
            targets = conversation.activeGroupMembers.map(\.target)
        } else if conversation.isArenaMode {
            targets = conversation.arenaTargets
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
        if conversation.isArenaMode {
            let unready = conversation.arenaTargets.filter { !isReady($0) }
            guard !unready.isEmpty else { return nil }
            let labels = unready.map { "\($0.providerName) · \($0.modelDisplayName)" }
                .joined(separator: String(localized: "、"))
            return String(localized: "部分对比模型尚未就绪：\(labels)。")
        }
        return nil
    }

    var hasActiveTopicAfterDivider: Bool {
        let slice: ArraySlice<ChatMessage>
        if let lastDiv = activeMessages.lastIndex(where: { $0.assistanceMetadata.isContextDivider }) {
            slice = activeMessages[activeMessages.index(after: lastDiv)...]
        } else {
            slice = activeMessages[...]
        }
        return slice.contains { ($0.role != .system || $0.assistanceMetadata.sourceNotice != nil) && !$0.assistanceMetadata.isExcludedFromContext && (!$0.content.isEmpty || !$0.attachments.isEmpty) }
    }

    func isReady(_ target: ResolvedModelTarget) -> Bool {
        guard let provider = providers.first(where: { $0.id == target.providerID }) else { return false }
        return provider.isReadyForChat && provider.enabledModels.contains { $0.id == target.modelID }
    }

    func prepareDraftModels(chooseInitial: Bool) {
        guard !AppLockController.shared.effectiveIsLocked(),
              conversation.messages.isEmpty, !conversation.isGroupMode else { return }
        let configured = providers.filter(\.hasConfiguredChatAPI)
        let available = configured.flatMap { provider in provider.enabledModels.map { provider.makeTarget(for: $0) } }
        let legacyIDs = configured.flatMap { provider in
            provider.models.filter { $0.retiredStarterDefault == true && $0.catalogStatus == .unlisted }
                .map { provider.makeTarget(for: $0).id }
        }
        let protected = [AppPreferences.shared.defaultTargetID, conversation.assistanceSettings.privatePersona?.target.id].compactMap { $0 }
        let awaitingActivation = Set(providers.filter { $0.isRestoredFromBackup && !$0.hasConfiguredChatAPI }.map(\.id))
        conversation.updateDraftModel(from: available, replacingLegacy: Set(legacyIDs).subtracting(protected),
                                      preservingUnavailableProviders: awaitingActivation)
        let selections = conversation.isArenaMode ? conversation.arenaTargets : [conversation.primaryTarget].compactMap { $0 }
        let ids = Set(selections.map(\.providerID))
        modelDirectory.update(configured: configured, automaticIDs: ids.isEmpty && chooseInitial ? nil : ids, in: modelContext)
    }

    func quoteAndFocus(_ text: String) {
        draft.quotedText = String(text.prefix(600))
        draft.save()
        inputFocused = true
    }

    func messageActions(for msg: ChatMessage) -> MessageRowActions {
        var actions = MessageRowActions()
        actions.onOpenCitation = { openCitation($0) }
        actions.onSwitchBranch = { targetMsg in
            try? ConversationTree.saveBranchSwitch(to: targetMsg, in: conversation, context: modelContext)
        }
        if msg.role == .assistant {
            actions.onSelectRevision = { revIndex in
                chat.mutations.selectRevision(index: revIndex, for: msg, context: modelContext)
            }
            actions.onRegenerateWithOverride = { chosen in
                retry(msg, override: chosen)
            }
            actions.onContinueGeneration = {
                continueReply(msg)
            }
            actions.onToggleSpeak = {
                toggleSpeechWithOptionalCloud(for: msg)
            }
        }
        actions.onRegenerate = { retry(msg) }
        if !conversation.isGroupMode {
            actions.onRegenerateWithCurrentModel = { retry(msg, override: conversation.primaryTarget) }
        }
        if msg.role == .user {
            actions.onEditAndResend = { edited in editAndResend(msg, text: edited) }
        }
        if msg.role != .system {
            actions.onQuote = { quoteAndFocus($0) }
            actions.onToggleBookmark = {
                chat.mutations.toggleBookmark(for: msg, context: modelContext)
            }
            if !preferences.simpleDailyMode {
                actions.onToggleExcludeFromContext = {
                    chat.mutations.toggleContextExclusion(for: msg, context: modelContext)
                }
                actions.onForkConversation = {
                    let forked = chat.mutations.forkConversation(upTo: msg, in: conversation, context: modelContext)
                    onOpenConversation?(forked)
                }
            }
        }
        if preferences.showsArena && !conversation.isGroupMode && msg.role == .assistant && msg.comparisonGroupID == nil {
            actions.onCompareWithModel = { second in
                authorize([second]) {
                    chat.arena.compareWithAnotherModel(
                        assistantMessage: msg,
                        secondTarget: second,
                        in: conversation,
                        providers: providers,
                        context: modelContext
                    )
                }
            }
        }
        if conversation.isGroupMode {
            actions.onMentionMember = { memberID in
                guard let member = conversation.activeGroupMembers.first(where: { $0.id == memberID }) else { return }
                draft.insertGroupMention("@\(member.mentionToken)", memberID: member.id)
            }
        }
        actions.onDeleteMessage = {
            Task {
                await chat.mutations.deleteSingleMessage(msg, in: conversation, context: modelContext)
            }
        }
        return actions
    }
    var body: some View {
        chatWithDraftControls
        .onReceive(NotificationCenter.default.publisher(for: .fugueToggleInspector)) { _ in
            guard !usesPhoneWorkspace,
                  workspaceNavigation?.isActiveCommandTarget(fallbackScenePhase: scenePhase)
                    ?? WorkspaceNavigation.isFallbackActiveScene(scenePhase: scenePhase) else { return }
            togglePadInspector()
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueFocusComposer)) { _ in
            guard workspaceNavigation?.isActiveCommandTarget(fallbackScenePhase: scenePhase)
                    ?? WorkspaceNavigation.isFallbackActiveScene(scenePhase: scenePhase) else { return }
            if hasInlineBook && readingSplitLayout == .bookOnly {
                focusOnShowingReadingChat = true
                readingSplitLayout = .split
            } else {
                inputFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueFindInConversation)) { _ in
            guard workspaceNavigation?.isActiveCommandTarget(fallbackScenePhase: scenePhase)
                    ?? WorkspaceNavigation.isFallbackActiveScene(scenePhase: scenePhase) else { return }
            if usesDockedInspector {
                togglePadInspector(tab: .outline)
            } else {
                presentSheet(.search)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueOpenChatSettings)) { _ in
            guard workspaceNavigation?.isActiveCommandTarget(fallbackScenePhase: scenePhase)
                    ?? WorkspaceNavigation.isFallbackActiveScene(scenePhase: scenePhase) else { return }
            if usesDockedInspector {
                togglePadInspector(tab: .settings)
            } else {
                presentSheet(.settings)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueStopGeneration)) { _ in
            guard workspaceNavigation?.isActiveCommandTarget(fallbackScenePhase: scenePhase)
                    ?? WorkspaceNavigation.isFallbackActiveScene(scenePhase: scenePhase),
                  session.isGenerating else { return }
            chat.stop(for: conversation.id)
        }
        .onChange(of: conversation.readingVolumeID) { _, _ in
            readingRequest = nil
            citationVolumeID = nil
            citationPlace = BookReadingPlace()
            readingPlace = BookReadingPlace()
        }
        .sheet(item: $sheetHandoff.active, onDismiss: handleActiveSheetDismiss) { sheet in
            sheetContent(for: sheet)
        }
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
        .onChange(of: entryRouter.pendingChatToolRequest, initial: true) { _, request in
            guard let request, request.conversationID == conversation.id else { return }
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
        .fullScreenCover(isPresented: $showsShelfReader, onDismiss: handleReaderCoverDismiss) {
            if let id = conversation.readingVolumeID {
                readerNavigation(for: id) { showsShelfReader = false }
            }
        }
        .onChange(of: conversation.isArenaMode || conversation.isGroupMode) { _, multi in
            if multi {
                requestOptions.temporaryTarget = nil
            }
        }
        .alert("重命名对话", isPresented: $showRenameAlert) {
            TextField("对话标题", text: $renameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let t = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty {
                    conversation.rename(to: t)
                    try? modelContext.save()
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
