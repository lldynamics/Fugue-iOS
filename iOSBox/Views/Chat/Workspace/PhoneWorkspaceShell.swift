import SwiftData
import SwiftUI
import UIKit

extension ConversationListView {
    var phoneWorkspace: some View {
        VStack(spacing: 0) {
            TabView(selection: phoneTabSelection) {
                Tab("对话", systemImage: "bubble.left", value: .conversation) {
                    phoneConversationWorkspace.toolbar(phoneTabBarVisibility, for: .tabBar)
                }
                .accessibilityIdentifier("workspace.tab.conversation")
                if preferences.showsBookFriends {
                    Tab("好友", systemImage: "person.2", value: .friends) {
                        phoneFriendsStack.toolbar(phoneTabBarVisibility, for: .tabBar)
                    }
                    .accessibilityIdentifier("workspace.tab.friends")
                }
                Tab("资料库", systemImage: "book", value: .library) {
                    phoneLibraryStack.toolbar(phoneTabBarVisibility, for: .tabBar)
                }
                .accessibilityIdentifier("workspace.tab.library")
            }

            if !usesSystemTabBar && showsPhoneTabBar {
                PhoneWorkspaceTabBar(
                    selection: phoneTab,
                    accent: theme,
                    showsFriends: preferences.showsBookFriends
                ) { tab in
                    if tab == .conversation && tab == phoneTab { phonePath.removeAll() }
                    else { selectPhoneTab(tab) }
                }
            }
        }
        .environment(\.usesPhoneWorkspace, true)
        .tint(theme.tintColor)
        .background(DS.Surface.canvas.ignoresSafeArea())
        .onChange(of: preferences.showsBookFriends) { _, shows in
            if !shows && phoneTab == .friends {
                phoneTab = .conversation
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            isPhoneKeyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isPhoneKeyboardVisible = false
        }
    }

    private var phoneTabSelection: Binding<PhoneWorkspaceTab> {
        Binding(
            get: { phoneTab },
            set: { tab in
                if tab == .conversation && tab == phoneTab {
                    phonePath.removeAll()
                } else {
                    selectPhoneTab(tab)
                }
            }
        )
    }

    private var usesSystemTabBar: Bool {
        if #available(iOS 27.1, *) { return true }
        return false
    }

    private var phoneTabBarVisibility: Visibility {
        // Native TabView stays behind the keyboard automatically; hiding it on keyboard
        // presentation would collapse iOS 27.1's vertical side tab bar during search.
        usesSystemTabBar && (phoneTab != .conversation || phonePath.last != .chat) ? .visible : .hidden
    }

    @ViewBuilder
    private var phoneFriendsStack: some View {
        if horizontalSizeClass == .regular {
            PadFriendsWorkspaceView()
        } else {
            NavigationStack {
                PhoneFriendsView()
            }
        }
    }

    private var phoneLibraryStack: some View {
        NavigationStack {
            PhoneLibraryView(
                books: books,
                onOpenSection: { section in
                    if let workspaceNavigation { workspaceNavigation.openWorkshop(section) }
                    else { selectSection?(1) }
                },
                onResumeReading: { chat in
                    SystemEntryRouter.shared.openOriginalForChatID = chat.id
                    openConversation(chat)
                },
                onOpenConversation: { chat in
                    openConversation(chat)
                },
                onOpenBookmarks: {
                    showBookmarksHub = true
                },
                onOpenSearch: {
                    phoneTab = .conversation
                    phonePath = [.archive]
                    historySearchPresented = true
                },
                onOpenSettings: {
                    if let workspaceNavigation { workspaceNavigation.openSettings() }
                    else { selectSection?(2) }
                },
                onOpenUsage: {
                    if let workspaceNavigation { workspaceNavigation.openUsage() }
                    else { selectSection?(3) }
                }
            )
        }
    }

    private var phoneConversationWorkspace: some View {
        GeometryReader { geometry in
            let sidebarWidth: CGFloat = 240
            let minimumDetailWidth: CGFloat = 480
            let canShowHistory = phonePath.last == .chat && horizontalSizeClass == .regular
                && verticalSizeClass == .regular && geometry.size.width >= sidebarWidth + 1 + minimumDetailWidth
            let needsFullDetail = splitSelection?.readingVolumeID != nil || phoneDetailPanelOpen
            let showsHistory = phoneHistoryOverride ?? !needsFullDetail
            let showsOverlayHistory = canShowHistory && showsHistory && needsFullDetail
            HStack(spacing: 0) {
                if canShowHistory && showsHistory && !needsFullDetail {
                    phoneSidebarContainer(width: sidebarWidth)
                    Divider()
                }
                // Keep the same stack, selected conversation and live editor across resizes.
                phoneInboxStack
                    .environment(\.phoneWorkspaceWidth, canShowHistory ? geometry.size.width : 0)
                    .environment(\.phoneHistoryVisible, canShowHistory ? Binding(
                        get: { phoneHistoryOverride ?? !needsFullDetail },
                        set: { phoneHistoryOverride = $0 }
                    ) : nil)
            }
            .overlay(alignment: .leading) {
                ZStack(alignment: .leading) {
                    if showsOverlayHistory {
                        Color.black.opacity(0.18)
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
                                    phoneHistoryOverride = false
                                }
                            }
                            .accessibilityHidden(true)
                            .transition(.opacity)
                        HStack(spacing: 0) {
                            phoneSidebarContainer(width: sidebarWidth, showsClose: true)
                            Divider()
                        }
                        .background(DS.Surface.canvas)
                        .shadow(color: .black.opacity(0.16), radius: 12, x: 4, y: 0)
                        .transition(.move(edge: .leading))
                    }
                }
            }
            .onPreferenceChange(ChatSidePanelPreference.self) { open in
                if open != phoneDetailPanelOpen { phoneHistoryOverride = nil }
                phoneDetailPanelOpen = open
            }
            .onChange(of: splitSelection?.id) { phoneHistoryOverride = nil }
        }
    }

    private var phoneInboxStack: some View {
        NavigationStack(path: $phonePath) {
            PhoneInboxView(
                conversations: conversations, theme: theme, studyEntry: studyEntry,
                preview: { conversationPreview($0, font: .subheadline) },
                openConversation: openConversation,
                resumeDraft: { openPhoneChat($0, entry: .writing) },
                compose: startPhoneChat,
                openArchive: { phonePath.append(.archive) },
                search: {
                    phonePath.append(.archive)
                    historySearchPresented = true
                }
            )
            .navigationDestination(for: PhoneDestination.self) { destination in
                switch destination {
                case .archive:
                    phoneHistory(.phoneArchive)
                case .chat:
                    stageDetailContent
                }
            }
        }
        .onChange(of: phonePath) { _, path in
            if !path.contains(.chat) {
                splitSelection = nil
                splitSearchRoute = nil
                phoneComposeEntry = nil
                landingDraft = nil
            }
            if !path.contains(.archive) {
                historySearchPresented = false
                searchText = ""
                isBatchSelecting = false
                batchSelectedIDs.removeAll()
            }
        }
    }

    private func phoneSidebarContainer(width: CGFloat, showsClose: Bool = false) -> some View {
        NavigationStack {
            phoneHistory(.phoneSidebar)
                .toolbar {
                    if showsClose {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") {
                                DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
                                    phoneHistoryOverride = false
                                }
                            }
                            .accessibilityIdentifier("workspace.history.close")
                        }
                    }
                }
                .modifier(PhoneSidebarToolbarCompatModifier())
        }
        .modifier(PhoneSidebarToolbarCompatModifier())
        .frame(width: width)
    }

    private func phoneHistory(_ layout: HistoryLayout) -> some View {
        conversationSidebarContent(layout: layout)
            .navigationTitle("历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("新对话") { startPhoneChat(.writing) }
                        .keyboardShortcut("n", modifiers: .command)
                        .accessibilityIdentifier("workspace.history.newChat")
                }
            }
    }

    func startPhoneChat(_ entry: PhoneComposeEntry) {
        let draft = newDraft(arenaMode: false)
        landingDraft = draft
        openPhoneChat(draft, entry: entry)
    }

    func openPhoneChat(_ chat: Conversation, entry: PhoneComposeEntry) {
        openConversation(chat)
        phoneComposeEntry = entry
    }

    func selectPhoneTab(_ selection: PhoneWorkspaceTab) {
        guard selection != phoneTab else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        phoneTab = selection
    }
}

private struct PhoneSidebarToolbarCompatModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.modifier(PhoneSidebarVerticalToolbarDisabledModifier())
        } else {
            content
        }
    }
}

@available(iOS 27.1, *)
private struct PhoneSidebarVerticalToolbarDisabledModifier: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var verticalEdge

    func body(content: Content) -> some View {
        content
            .toolbarVerticalBehavior(.disabled)
            .ignoresSafeArea(.container, edges: verticalEdge == .trailing ? .trailing : [])
    }
}
