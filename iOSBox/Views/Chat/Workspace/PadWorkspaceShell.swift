import SwiftData
import SwiftUI
import UIKit

/// Scoped native UISearchBar for the left directory column of iPad split workspaces,
/// keeping search visually confined to the directory column without stretching across the detail pane.
struct PadDirectorySearchBar: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar(frame: .zero)
        bar.searchBarStyle = .minimal
        bar.placeholder = placeholder
        bar.delegate = context.coordinator
        bar.returnKeyType = .search
        bar.autocorrectionType = .no
        bar.searchTextField.accessibilityLabel = placeholder
        return bar
    }

    func updateUIView(_ uiView: UISearchBar, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
        if uiView.placeholder != placeholder {
            uiView.placeholder = placeholder
            uiView.searchTextField.accessibilityLabel = placeholder
        }
    }

    final class Coordinator: NSObject, UISearchBarDelegate {
        @Binding var text: String

        init(text: Binding<String>) {
            _text = text
        }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            if text != searchText {
                text = searchText
            }
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            searchBar.resignFirstResponder()
        }
    }
}

struct PadSpaceNavigationControl {
    let activeSpace: WorkspaceNavigation.PadSpace
    let availableSpaces: [WorkspaceNavigation.PadSpace]
    let showsSpaceSwitcher: Bool
    let isCompactWidth: Bool
    let onShowSidebar: () -> Void
    let onCollapseSidebar: () -> Void
    let onSelectSpace: (WorkspaceNavigation.PadSpace) -> Void
}

extension EnvironmentValues {
    @Entry var padSpaceNavigationControl: PadSpaceNavigationControl? = nil
}

struct PadCompactSpaceToolbarContent: ToolbarContent {
    @Environment(\.padSpaceNavigationControl) private var control
    var forceSidebarButton: Bool = false

    var body: some ToolbarContent {
        if let control, control.showsSpaceSwitcher {
            ToolbarItemGroup(placement: .topBarLeading) {
                if control.isCompactWidth || forceSidebarButton {
                    Button(action: control.onShowSidebar) {
                        Image(systemName: "sidebar.left")
                    }
                    .hoverEffect(.highlight)
                    .accessibilityLabel("显示边栏")
                    .accessibilityIdentifier("pad.compact.sidebar")
                }
                Menu {
                    if !control.isCompactWidth && !forceSidebarButton {
                        Button(action: control.onShowSidebar) {
                            Label("显示边栏", systemImage: "sidebar.left")
                        }
                        Divider()
                    }
                    ForEach(control.availableSpaces) { space in
                        Button {
                            control.onSelectSpace(space)
                        } label: {
                            Label(
                                space.title,
                                systemImage: control.activeSpace == space ? "checkmark" : space.symbol
                            )
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: control.activeSpace.symbol)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
                }
                .hoverEffect(.highlight)
                .accessibilityLabel("切换空间")
                .accessibilityIdentifier("pad.compact.spaceMenu")
            }
        }
    }
}

extension ConversationListView {
    private var showsCompactPadSpaceSwitcher: Bool {
        !usesPhoneWorkspace && (columnVisibility == .detailOnly || (containerWidth > 0 && containerWidth < 900))
    }

    private var padSpaceNavigationControl: PadSpaceNavigationControl {
        PadSpaceNavigationControl(
            activeSpace: activePadSpace,
            availableSpaces: availablePadSpaces,
            showsSpaceSwitcher: showsCompactPadSpaceSwitcher,
            isCompactWidth: horizontalSizeClass == .compact,
            onShowSidebar: {
                preferredPadColumn = .sidebar
                columnVisibility = .all
            },
            onCollapseSidebar: {
                if columnVisibility != .detailOnly {
                    DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
                        columnVisibility = .detailOnly
                    }
                }
            },
            onSelectSpace: selectPadSpace
        )
    }

    private var availablePadSpaces: [WorkspaceNavigation.PadSpace] {
        var list: [WorkspaceNavigation.PadSpace] = [.chat, .bookshelf]
        if preferences.showsBookFriends {
            list.append(.friends)
        }
        list.append(.workshop)
        if preferences.showsUsageTab {
            list.append(.usage)
        }
        list.append(.settings)
        return list
    }

    var padSidebarColumn: some View {
        VStack(spacing: 0) {
            conversationSidebarContent()
            if !isBatchSelecting {
                PadSidebarFooterView(
                    readyProviderCount: readyProviderCount,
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
                    },
                    onOpenSpaceInNewWindow: { space in
                        openPadSpaceInNewWindow(space)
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
        Group {
            switch activePadSpace {
            case .chat:
                NavigationStack { stageDetailContent }
            case .bookshelf:
                NavigationStack {
                    PadBookshelfView()
                        .toolbar { PadCompactSpaceToolbarContent() }
                }
            case .friends:
                PadFriendsWorkspaceView()
            case .workshop:
                AssistantListView(
                    activeSection: Binding(
                        get: { workspaceNavigation?.assistantSection ?? .presets },
                        set: { workspaceNavigation?.assistantSection = $0 }
                    ),
                    onClose: nil,
                    onOpenSpace: selectPadSpace
                ) { preset in
                    startChatFromWorkshopPreset(preset)
                }
            case .settings:
                PadSettingsSplitView(selection: $settingsDestination)
            case .usage:
                NavigationStack {
                    RequestLedgerView(onClose: nil)
                        .toolbar { PadCompactSpaceToolbarContent() }
                }
            }
        }
        .environment(\.padSpaceNavigationControl, padSpaceNavigationControl)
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
                expandedReadingWidth: !usesPhoneWorkspace && horizontalSizeClass == .regular && columnVisibility == .detailOnly
                    ? containerWidth : nil,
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
            .safeAreaInset(edge: .top) {
                if columnVisibility == .detailOnly || horizontalSizeClass == .compact {
                    studyEntry.padding(.horizontal, DS.Spacing.lg)
                }
            }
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
        .contextMenu {
            if UIApplication.shared.supportsMultipleScenes {
                Button {
                    openPadSpaceInNewWindow(space)
                } label: {
                    Label("在新窗口中打开", systemImage: "uiwindow.split.2x1")
                }
            }
        }
        .onDrag {
            NSItemProvider(object: WorkspaceNavigation.makeSceneActivity(padSpace: space, title: space.title))
        }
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
                .accessibilityLabel("新建")
            } else {
                Menu {
                    Button { createNewConversation(arenaMode: false) } label: { Label("普通对话", systemImage: "bubble.left") }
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

    func openPadSpaceInNewWindow(_ space: WorkspaceNavigation.PadSpace) {
        guard UIApplication.shared.supportsMultipleScenes else { return }
        let activity = WorkspaceNavigation.makeSceneActivity(padSpace: space, title: space.title)
        UIApplication.shared.requestSceneSessionActivation(
            nil,
            userActivity: activity,
            options: nil,
            errorHandler: nil
        )
    }

    func selectPadSpace(_ space: WorkspaceNavigation.PadSpace) {
        preferredPadColumn = .detail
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
        if containerWidth > 0 {
            let target = preferredColumnVisibility(
                for: containerWidth,
                space: space,
                readingVolumeID: activeReadingVolumeID
            )
            if target == .detailOnly {
                columnVisibility = .detailOnly
            }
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
