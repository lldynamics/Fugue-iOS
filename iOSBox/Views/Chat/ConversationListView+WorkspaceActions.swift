import SwiftUI
import SwiftData
import UIKit

extension ConversationListView {
    var toggleDrawer: (() -> Void)? {
        guard !usesPhoneWorkspace, horizontalSizeClass == .compact else { return nil }
        return {
            preferredPadColumn = .sidebar
            columnVisibility = .all
        }
    }

    func restoreSceneConversationIfNeeded() {
        guard !didRestoreSceneConversation else { return }
        didRestoreSceneConversation = true
        guard !usesPhoneWorkspace else { return }
        if !hasPersistentStore {
            if splitSelection == nil && pendingConversationToOpen == nil {
                sceneConversationIDRaw = ""
            }
            return
        }
        guard splitSelection == nil,
              pendingConversationToOpen == nil,
              pendingMessageRoute == nil,
              SystemEntryRouter.shared.conversationID == nil,
              SystemEntryRouter.shared.pendingQuickAction == nil,
              let restoredID = UUID(uuidString: sceneConversationIDRaw) else {
            return
        }
        if let match = conversations.first(where: { $0.id == restoredID }) {
            splitSelection = match
        } else {
            let descriptor = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == restoredID })
            if let fetched = try? modelContext.fetch(descriptor).first {
                splitSelection = fetched
            } else {
                sceneConversationIDRaw = ""
            }
        }
    }

    func closeDrawerAnimated() {
        workspaceNavigation?.isDrawerPresented = false
    }

    private func restoreDeletedConversations(_ undo: ConversationDeletionUndo) {
        do {
            try undo.restore(in: modelContext, drafts: .shared, summaries: .shared)
            deletionUndo = nil
        } catch { deletionError = error.localizedDescription }
    }

    @ViewBuilder
    func undoDeletionBanner(_ undo: ConversationDeletionUndo, floating: Bool) -> some View {
        let row = HStack(spacing: floating ? DS.Spacing.md : nil) {
            Text("已删除 \(undo.snapshots.count) 段对话")
                .font(floating ? .subheadline.weight(.medium) : nil)
                .foregroundStyle(.primary)
            Spacer(minLength: floating ? DS.Spacing.sm : 0)
            Button("撤销删除") { restoreDeletedConversations(undo) }
                .font(floating ? .subheadline.weight(.semibold) : nil)
                .foregroundStyle(floating ? theme.readableText : .accentColor)
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityIdentifier("history.undoDeletion")
        }
        Group {
            if floating {
                row.padding(.horizontal, DS.Spacing.lg)
                    .padding(.vertical, DS.Spacing.md)
                    .frame(maxWidth: 420)
                    .dsFloatingIsland(cornerRadius: DS.Radius.pill)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                row.padding().background(.regularMaterial)
            }
        }
        .task(id: undo.id) {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled, deletionUndo?.id == undo.id { deletionUndo = nil }
        }
    }

    @ViewBuilder
    func integrationErrorBanner(floating: Bool) -> some View {
        if let error = SystemIntegration.shared.error {
            let text = Text(error).font(.caption).foregroundStyle(DS.StatusText.warning)
            if floating {
                text.padding(.horizontal, DS.Spacing.md)
                    .padding(.vertical, DS.Spacing.xs)
                    .background(.regularMaterial, in: Capsule())
            } else {
                text.padding(8)
            }
        }
    }

    func syncWorkspaceWindowRegistration(markActive: Bool) {
        guard !usesPhoneWorkspace, let nav = workspaceNavigation else { return }
        let activeChat = splitSearchRoute?.conversation ?? splitSelection
        let windowTitle: String = switch activePadSpace {
        case .chat:
            if let activeChat, !activeChat.isDeleted {
                {
                    let raw = activeChat.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    return raw.isEmpty ? String(localized: "新对话") : raw
                }()
            } else {
                String(localized: "夜奔")
            }
        case .bookshelf: String(localized: "书架")
        case .friends: String(localized: "好友")
        case .workshop: String(localized: "资料库")
        case .settings: String(localized: "设置")
        case .usage: String(localized: "用量与费用账本")
        }

        let convID = activePadSpace == .chat ? activeChat?.id : nil
        let boundVolumes = activePadSpace == .chat
            ? Set(activeChat?.assistanceSettings.knowledgeVolumeIDs ?? [])
            : Set<UUID>()

        SceneWindowCoordinator.shared.registerOrUpdate(
            sceneKey: nav.sceneKey,
            windowScene: nav.windowScene,
            role: .workspace,
            activeConversationID: convID,
            activeBookVolumeID: activePadSpace == .chat ? activeChat?.readingVolumeID : nil,
            boundKnowledgeVolumeIDs: boundVolumes,
            padSpace: activePadSpace,
            title: windowTitle,
            subtitle: nil,
            markActive: markActive
        )
    }

    func openBookFromPalette(_ book: BookVolume) {
        do {
            let target = preferences.initialTarget(from: ProviderConfig.readyTargets(in: providers))
            let chat = try BookLibrary.companion(for: book, newDiscussion: false, target: target, in: modelContext)
            if let nav = workspaceNavigation {
                nav.openOriginalForChatID = chat.id
            } else {
                SystemEntryRouter.shared.openOriginalForChatID = chat.id
            }
            openConversation(chat)
        } catch {
            deletionError = error.localizedDescription
        }
    }

    func openSearchConversation(_ chat: Conversation) {
        if !usesPhoneWorkspace && ChatDraftStore.shared.previews[chat.id]?.summary != nil {
            workspaceNavigation?.draftToFocus = chat.id
        }
        openConversation(chat)
    }

    func openConversation(_ conv: Conversation) {
        if !usesPhoneWorkspace, conv.messageCount > ConversationTimelineSnapshot.pageSize {
            // The split view can animate the new timeline from offset zero to its bottom anchor.
            // Select and present it together so the first layout starts at the last reply.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { selectConversation(conv) }
        } else {
            selectConversation(conv)
        }
    }

    private func recordSceneConversation(_ conv: Conversation) {
        if !usesPhoneWorkspace, conv.modelContext != nil, !conv.isDeleted {
            sceneConversationIDRaw = conv.id.uuidString
        }
    }

    private func selectConversation(_ conv: Conversation) {
        splitSearchRoute = nil
        splitSelection = conv
        recordSceneConversation(conv)
        presentSelectedChat()
    }

    func openSearchRoute(_ route: ConversationMessageRoute) {
        splitSelection = route.conversation
        splitSearchRoute = route
        recordSceneConversation(route.conversation)
        presentSelectedChat()
    }

    func presentSelectedChat() {
        preferredPadColumn = .detail
        if usesPhoneWorkspace {
            phoneComposeEntry = nil
            selectPhoneTab(.conversation)
            if phonePath.last != .chat { phonePath.append(.chat) }
        } else {
            if let workspaceNavigation {
                workspaceNavigation.openChat()
            } else {
                localPadSpace = .chat
            }
            if containerWidth > 0 {
                let target = preferredColumnVisibility(
                    for: containerWidth,
                    space: .chat,
                    readingVolumeID: activeReadingVolumeID
                )
                if target == .detailOnly {
                    columnVisibility = .detailOnly
                }
            }
        }
    }

    func deleteConversations(_ selected: [Conversation], allowUndo: Bool) {
        let ids = Set(selected.map(\.id))
        Task { @MainActor in
            for id in ids { await chatRuntime.stopAndWait(for: id) }
            do {
                try modelContext.save()
                let remaining = try modelContext.fetch(
                    FetchDescriptor<Conversation>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
                )
                let targets = remaining.filter { ids.contains($0.id) }
                guard !targets.isEmpty else { return }
                let undo = allowUndo ? try ConversationDeletionUndo(chats: targets, drafts: .shared, summaries: .shared) : nil
                let removed = targets.map(\.id)
                let removesSelection = splitSelection.map { ids.contains($0.id) } == true
                let replacement = removesSelection ? remaining.first { !ids.contains($0.id) } : nil
                let removesSearch = splitSearchRoute.map { ids.contains($0.conversation.id) } == true
                let removesDraft = landingDraft.map { ids.contains($0.id) } == true
                try PendingConversationDeletion.delete(targets, in: modelContext)
                if removesSelection {
                    splitSelection = replacement
                    if usesPhoneWorkspace, replacement == nil, phonePath.last == .chat {
                        phonePath.removeLast()
                    }
                }
                if removesSearch { splitSearchRoute = nil }
                if removesDraft { landingDraft = newDraft() }
                deletionUndo = undo
                CloudSyncRuntime.shared.markWorkspaceChanged(in: modelContext)
                WidgetSnapshotService.shared.sync(context: modelContext, forceReload: true)
                for id in removed {
                    chatRuntime.sessions.removeSession(for: id)
                    SearchIndexer.shared.markConversationRemoved(id)
                    LiveActivityCoordinator.shared.dismissForDeletion(id)
                    RollingContextSummaryStore.shared.remove(for: id)
                    SpotlightIndexService.shared.removeConversation(id: id)
                    do { try ChatDraftStore.shared.remove(id, includingQuarantined: !allowUndo) } catch { deletionError = error.localizedDescription }
                }
                do { try PendingSyncDeletions.flush(in: modelContext.container, to: .shared) }
                catch { deletionError = String(localized: "对话已删除。同步删除记录时会重试。") + "\n" + error.localizedDescription }
            } catch {
                modelContext.rollback()
                deletionError = error.localizedDescription
            }
        }
    }

    func refreshUntouchedLanding() {
        if !usesPhoneWorkspace, let draft = landingDraft, draft.modelContext == nil, draft.messageCount == 0, draft.messages.isEmpty {
            landingDraft = newDraft()
        }
    }

    func updateReadiness() {
        readyModelCount = ProviderConfig.readyTargets(in: providers).count
    }

    func newDraft() -> Conversation {
        preferences.newChat(providers: providers)
    }

    var studyEntry: StudyHomeButton {
        let goals = conversations.lazy.filter { $0.modeRaw == "study" && !$0.isDeleted }
        let chat = goals.first { $0.assistanceSettings.studyCheckpoint?.activity == .active } ?? goals.first
        return StudyHomeButton(conversation: chat, onOpenConversation: openConversation) {
            do {
                if let saved = try StudyCheckpoint.active(in: modelContext) { openConversation(saved) }
                else { studySetupChat = newDraft() }
            } catch { deletionError = error.localizedDescription }
        }
    }

    func createNewConversation() {
        let conv = newDraft()
        modelContext.insert(conv)
        do {
            try modelContext.save()
            openConversation(conv)
        } catch { deletionError = error.localizedDescription }
    }

    private var hasActiveLocalSheet: Bool {
        showDailyReview || studySetupChat != nil || showQuickKeySetup || showBookmarksHub || batchExportItem != nil || selectedBookSearchHit != nil
    }

    private func dismissLocalSheets(keepingBookmarks: Bool = false) {
        showDailyReview = false
        studySetupChat = nil
        showQuickKeySetup = false
        batchExportItem = nil
        pendingSearchHitRoute = nil
        selectedBookSearchHit = nil
        if !keepingBookmarks {
            showBookmarksHub = false
        }
    }

    func handleQuickActionIfNeeded() {
        guard isActiveCommandScene,
              let action = SystemEntryRouter.shared.pendingQuickAction else { return }
        SystemEntryRouter.shared.pendingQuickAction = nil

        let hadPresentedModal = workspaceNavigation?.activeModal != nil
            || hasActiveLocalSheet
            || ModalPresentationGate.hasActiveOrDismissingModalInWindow()

        workspaceNavigation?.closeModal()
        closeDrawerAnimated()

        switch action {
        case .newChat:
            dismissLocalSheets()
            let openFreshChat = { @MainActor in
                if usesPhoneWorkspace { startPhoneChat(.writing) }
                else { _ = openOrCreateFreshQuickChat() }
            }
            if hadPresentedModal {
                ModalPresentationGate.performWhenClear(
                    extraCheck: { workspaceNavigation?.activeModal != nil || hasActiveLocalSheet },
                    action: openFreshChat
                )
            } else {
                openFreshChat()
            }
        case .voiceNote:
            launchQuickTool(.voiceNote)
        case .scanDocument:
            launchQuickTool(.scanDocument)
        case .review:
            dismissLocalSheets()
            ModalPresentationGate.performWhenClear(extraCheck: { workspaceNavigation?.activeModal != nil || hasActiveLocalSheet }) {
                showDailyReview = true
            }
        case .bookmarks:
            if showBookmarksHub && workspaceNavigation?.activeModal == nil {
                dismissLocalSheets(keepingBookmarks: true)
                return
            }
            dismissLocalSheets()
            ModalPresentationGate.performWhenClear(
                extraCheck: {
                    workspaceNavigation?.activeModal != nil
                        || showQuickKeySetup
                        || batchExportItem != nil
                        || selectedBookSearchHit != nil
                }
            ) {
                showBookmarksHub = true
            }
        }
    }

    private func launchQuickTool(_ tool: ChatToolLaunchRequest.Tool) {
        dismissLocalSheets()
        if let conv = openOrCreateFreshQuickChat() {
            SystemEntryRouter.shared.pendingChatToolRequest = ChatToolLaunchRequest(conversationID: conv.id, tool: tool)
        }
    }

    func reusableEmptyConversation() -> Conversation? {
        conversations.first {
            $0.modeRaw != "study" && Conversation.isDefaultTitle($0.title) && $0.messageCount == 0 && !$0.isArenaMode &&
            !$0.isGroupMode && $0.activeBookFriend == nil && $0.assistanceSettings.knowledgeVolumeIDs.isEmpty
        }
    }

    func openOrCreateFreshQuickChat() -> Conversation? {
        let conv: Conversation
        if !usesPhoneWorkspace, let existing = reusableEmptyConversation() {
            conv = existing
        } else {
            let fresh = newDraft()
            modelContext.insert(fresh)
            do {
                try modelContext.save()
            } catch {
                deletionError = error.localizedDescription
                return nil
            }
            conv = fresh
        }
        openConversation(conv)
        return conv
    }
}
