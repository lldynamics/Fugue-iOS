import SwiftData
import SwiftUI

extension ConversationListView {
    var padSidebarColumn: some View {
        conversationSidebarContent()
            .safeAreaInset(edge: .bottom) {
                if !isBatchSelecting {
                    PadSidebarFooterView(
                        readyProviderCount: readyProviderCount,
                        monthlySpendText: monthlySpendSummary,
                        showsUsage: preferences.showsUsageTab,
                        activeSpace: activePadSpace,
                        onOpenQuickKeySetup: {
                            showQuickKeySetup = true
                        },
                        onOpenUsage: {
                            if let workspaceNavigation {
                                workspaceNavigation.openUsage()
                            } else {
                                selectSection?(3)
                            }
                        },
                        onOpenSettings: {
                            if let workspaceNavigation {
                                workspaceNavigation.openSettings()
                            } else {
                                selectSection?(2)
                            }
                        }
                    )
                }
            }
            .navigationTitle("夜奔")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { listToolbarItems }
    }

    @ViewBuilder
    var padDetailColumn: some View {
        switch activePadSpace {
        case .chat:
            NavigationStack { stageDetailContent }
        case .bookshelf:
            NavigationStack {
                PadBookshelfView()
            }
        case .friends:
            NavigationStack {
                PadFriendsWorkspaceView()
            }
        case .workshop:
            AssistantListView(
                activeSection: Binding(
                    get: { workspaceNavigation?.assistantSection ?? .presets },
                    set: { workspaceNavigation?.assistantSection = $0 }
                ),
                onClose: nil
            ) { preset in
                startChatFromWorkshopPreset(preset)
            }
        case .settings:
            PadSettingsSplitView()
        case .usage:
            NavigationStack {
                RequestLedgerView(onClose: nil)
            }
        }
    }

    @ViewBuilder
    var stageDetailContent: some View {
        if let route = splitSearchRoute {
            ConversationSearchDestination(route: route, onOpenConversation: openConversation)
                .id("\(route.conversation.id.uuidString)-\(route.messageID.uuidString)")
        } else if let conv = splitSelection, !conv.isDeleted, conv.modelContext != nil || (usesPhoneWorkspace && conv === landingDraft) {
            ChatDetailView(
                conversation: conv,
                isLandingDraft: conv.modelContext == nil,
                onOpenConversation: openConversation,
                onToggleDrawer: toggleDrawer,
                phoneEntry: phoneComposeEntry
            )
            .id(conv.id)
        } else if !usesPhoneWorkspace {
            landingEditor
        } else {
            ContentUnavailableView("未找到对话", systemImage: "bubble.left")
        }
    }

    @ViewBuilder
    var landingEditor: some View {
        if let chat = landingDraft {
            ChatDetailView(
                conversation: chat,
                isLandingDraft: true,
                onOpenConversation: openConversation,
                onToggleDrawer: toggleDrawer
            )
            .id(chat.id)
        }
    }

    @ViewBuilder
    private func padSpaceSidebarRow(
        _ space: WorkspaceNavigation.PadSpace,
        badge: String? = nil,
        accessibilityID: String
    ) -> some View {
        let isSelected = activePadSpace == space
        Button {
            selectPadSpace(space)
        } label: {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: space.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isSelected ? theme.readableText : DS.Surface.inkSecondary)
                    .frame(width: 22)
                    .accessibilityHidden(true)
                Text(verbatim: space.title)
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? theme.readableText : .primary)
                Spacer(minLength: 0)
                if let badge, !badge.isEmpty {
                    Text(verbatim: badge)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(isSelected ? theme.readableText : DS.Surface.inkSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(isSelected ? theme.softFill : DS.Surface.neutralChipFill, in: Capsule())
                }
            }
            .padding(.horizontal, DS.Spacing.xs)
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(Text(verbatim: space.title))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(accessibilityID)
        .listRowInsets(EdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 10))
        .listRowBackground(
            RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                .fill(isSelected ? theme.softFill : Color.clear)
                .padding(.vertical, 1)
        )
    }

    @ViewBuilder
    var padSpaceSectionRows: some View {
        padSpaceSidebarRow(.chat, badge: conversations.isEmpty ? nil : "\(conversations.count)", accessibilityID: "pad.space.chat")
        padSpaceSidebarRow(.bookshelf, badge: books.isEmpty ? nil : String(localized: "\(books.count) 本"), accessibilityID: "pad.space.bookshelf")
        if preferences.showsBookFriends {
            padSpaceSidebarRow(.friends, accessibilityID: "pad.space.friends")
        }
        padSpaceSidebarRow(.workshop, accessibilityID: "工作台")
    }

    @ToolbarContentBuilder
    private var listToolbarItems: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            HStack(spacing: 8) {
                FugueSealMark(character: "奔", size: 22, theme: theme)
                Text("夜奔")
                    .font(.system(.headline, design: .serif).weight(.bold))
            }
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                commandPaletteBinding.wrappedValue = true
            } label: {
                Image(systemName: "command")
            }
            .accessibilityLabel("快速跳转")
            .accessibilityIdentifier("workspace.commandPalette")

            if preferences.simpleDailyMode && !preferences.showsArena {
                Button {
                    createNewConversation(arenaMode: false)
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .keyboardShortcut("n", modifiers: .command)
                .accessibilityLabel("新建")
            } else {
                Menu {
                    Button { createNewConversation(arenaMode: false) } label: { Label("普通对话", systemImage: "bubble.left") }
                        .keyboardShortcut("n", modifiers: .command)
                    if preferences.showsArena {
                        Button { createNewConversation(arenaMode: true) } label: { Label("多模型对比", systemImage: "square.split.2x1") }
                            .disabled(readyModelCount < 2)
                    }
                    if preferences.showsGroupChat {
                        Button {
                            closeDrawerAnimated()
                            showGroupSetup = true
                        } label: { Label("圆桌群聊", systemImage: "person.3.fill") }
                    }
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("新建")
            }
        }
    }

    func selectPadSpace(_ space: WorkspaceNavigation.PadSpace) {
        preferences.triggerSelectionHaptic()
        switch space {
        case .chat:
            if let workspaceNavigation { workspaceNavigation.openChat() } else { localPadSpace = .chat }
        case .bookshelf:
            if let workspaceNavigation { workspaceNavigation.openBookshelf() } else { localPadSpace = .bookshelf }
        case .friends:
            if let workspaceNavigation { workspaceNavigation.openFriends() } else { localPadSpace = .friends }
        case .workshop:
            if let workspaceNavigation { workspaceNavigation.openWorkshop() } else { localPadSpace = .workshop }
        case .settings:
            if let workspaceNavigation { workspaceNavigation.openSettings() } else { localPadSpace = .settings }
        case .usage:
            if let workspaceNavigation { workspaceNavigation.openUsage() } else { localPadSpace = .usage }
        }
    }

    func startChatFromWorkshopPreset(_ preset: AssistantPreset) {
        if let onStartChatWithPreset {
            onStartChatWithPreset(preset)
            return
        }
        let ready = ProviderConfig.readyTargets(in: providers)
        let conv = Conversation(
            title: preset.name,
            primaryTarget: preferences.initialTarget(from: ready),
            arenaTargets: Array(ready.prefix(2))
        )
        conv.applyPreset(preset)
        modelContext.insert(conv)
        try? modelContext.save()
        openConversation(conv)
    }
}
