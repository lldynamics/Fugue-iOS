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
                if preferences.showsFriendsWorkspace {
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
                    showsFriends: preferences.showsFriendsWorkspace
                ) { tab in
                    if tab == .conversation && tab == phoneTab && !usesPhoneChatColumns { phonePath.removeAll() }
                    else { selectPhoneTab(tab) }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { phoneWindowWidth = $0 }
        .environment(\.usesPhoneWorkspace, true)
        .environment(\.usesPhoneChatColumns, usesPhoneChatColumns)
        .tint(theme.tintColor)
        .background(DS.Surface.canvas.ignoresSafeArea())
        .onChange(of: preferences.showsFriendsWorkspace) { _, shows in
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
                if tab == .conversation && tab == phoneTab && !usesPhoneChatColumns {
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
        usesSystemTabBar && (usesPhoneChatColumns || !phoneShowsChat) ? .visible : .hidden
    }

    private var phoneFriendsStack: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                if usesPhoneChatColumns {
                    NavigationStack {
                        phoneFriendDirectory
                            .modifier(PhoneSidebarToolbarCompatModifier())
                    }
                    .modifier(PhoneSidebarToolbarCompatModifier())
                    .frame(width: max(0, geometry.size.width - 1) / 3)
                    Divider().frame(width: 1)
                }
                NavigationStack {
                    Group {
                        if usesPhoneChatColumns {
                            ContentUnavailableView("选择一位好友或创建角色", systemImage: "person.2")
                        } else {
                            phoneFriendDirectory
                        }
                    }
                    .navigationDestination(isPresented: Binding(
                        get: { phoneFriendChat != nil },
                        set: { if !$0 { phoneFriendChat = nil } }
                    )) {
                        if let chat = phoneFriendChat, !chat.isDeleted {
                            ChatDetailView(conversation: chat, onOpenConversation: { phoneFriendChat = $0 })
                                .id(chat.id)
                                .navigationBarBackButtonHidden(usesPhoneChatColumns)
                        }
                    }
                }
            }
            .onChange(of: usesPhoneChatColumns && phoneTab == .friends, initial: true) { _, active in
                guard active, phoneFriendChat == nil else { return }
                phoneFriendChat = conversations.first {
                    (preferences.showsBookFriends && ($0.linkedFriendName != nil || $0.activeBookFriend != nil || $0.assistanceSettings.privatePersona != nil))
                        || (preferences.showsGroupChat && $0.isGroupMode)
                }
            }
            .onChange(of: conversations.map(\.id)) { _, ids in
                if let chat = phoneFriendChat, !ids.contains(chat.id) { phoneFriendChat = nil }
            }
        }
    }

    private var phoneFriendDirectory: some View {
        PhoneFriendsView()
            .environment(\.isFriendChatSidebar, usesPhoneChatColumns)
            .environment(\.friendChatRoute, FriendChatRoute(open: { phoneFriendChat = $0 }))
    }

    private func openPhoneBookshelf() {
        if let workspaceNavigation { workspaceNavigation.openBookshelf() }
        else { selectSection?(1) }
    }

    private var phoneLibraryStack: some View {
        NavigationStack {
            PhoneLibraryView(
                books: books,
                onOpenBookshelf: openPhoneBookshelf,
                onOpenConversation: { chat in
                    openConversation(chat)
                },
                onOpenSavedMessage: openSearchRoute,
                onOpenBookmarks: {
                    showBookmarksHub = true
                },
                prepareBookQuote: prepareBookQuote,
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
            let sidebarWidth = max(0, geometry.size.width - 1) / 3
            let canShowHistory = usesPhoneChatColumns && phonePath.last != .archive
            let needsFullDetail = splitSelection?.readingVolumeID != nil || phoneDetailPanelOpen
            let showsHistory = phoneHistoryOverride ?? !needsFullDetail
            let showsOverlayHistory = canShowHistory && showsHistory && needsFullDetail
            HStack(spacing: 0) {
                if canShowHistory && showsHistory && !needsFullDetail {
                    phoneSidebarContainer(width: sidebarWidth)
                    Divider().frame(width: 1)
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
            .onChange(of: usesPhoneChatColumns && phoneTab == .conversation && phonePath.isEmpty, initial: true) { _, needsChat in
                guard needsChat else { return }
                if let chat = conversations.first {
                    openConversation(chat)
                } else {
                    let draft = newDraft()
                    landingDraft = draft
                    openConversation(draft)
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
                conversations: conversations, books: books, theme: theme, studyEntry: studyEntry,
                preview: { conversationPreview($0, font: .subheadline) },
                openConversation: openConversation,
                openMessage: openSearchRoute,
                openBook: openBookFromPalette,
                openBookshelf: openPhoneBookshelf,
                openSettings: {
                    if let workspaceNavigation { workspaceNavigation.openSettings() }
                    else { selectSection?(2) }
                },
                resumeDraft: { openPhoneChat($0, entry: .writing) },
                compose: startPhoneChat,
                openArchive: { phonePath.append(.archive) },
                search: {
                    phonePath.append(.find)
                    historySearchPresented = true
                }
            )
            .navigationDestination(for: PhoneDestination.self) { destination in
                switch destination {
                case .archive:
                    phoneHistory(.phoneArchive)
                case .find:
                    KnowledgeFinderList(onMessage: openSearchRoute, open: openSearchConversation,
                                        onBookHit: { selectedBookSearchHit = $0 }, query: $globalQuery) { EmptyView() }
                        .navigationTitle("跨资料搜索")
                        .navigationBarTitleDisplayMode(.inline)
                        .searchable(text: $globalQuery, isPresented: $historySearchPresented,
                                    placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索书架、收藏、对话和文档")
                        .scrollContentBackground(.hidden)
                        .background(DS.Surface.canvas)
                case .chat:
                    stageDetailContent
                        .navigationBarBackButtonHidden(usesPhoneChatColumns && !phonePath.contains(.archive) && !phonePath.contains(.find))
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
            if !path.contains(.find) { globalQuery = "" }
            if !path.contains(.archive) && !path.contains(.find) {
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
        let draft = newDraft()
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
