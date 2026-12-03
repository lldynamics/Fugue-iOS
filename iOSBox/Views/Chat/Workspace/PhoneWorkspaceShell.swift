import SwiftData
import SwiftUI
import UIKit

extension ConversationListView {
    var phoneWorkspace: some View {
        VStack(spacing: 0) {
            TabView(selection: $phoneTab) {
                Tab("对话", systemImage: "bubble.left", value: .conversation) {
                    phoneInboxStack.toolbar(.hidden, for: .tabBar)
                }
                if preferences.showsBookFriends {
                    Tab("好友", systemImage: "person.2", value: .friends) {
                        phoneFriendsStack.toolbar(.hidden, for: .tabBar)
                    }
                }
                Tab("资料库", systemImage: "book", value: .library) {
                    phoneLibraryStack.toolbar(.hidden, for: .tabBar)
                }
            }

            if showsPhoneTabBar {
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

    private var phoneFriendsStack: some View {
        NavigationStack {
            PhoneFriendsView()
                .toolbar(.hidden, for: .tabBar)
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
            .toolbar(.hidden, for: .tabBar)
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
                    conversationSidebarContent(compact: true)
                        .navigationTitle("历史")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("新对话") { startPhoneChat(.writing) }
                                    .keyboardShortcut("n", modifiers: .command)
                                    .accessibilityIdentifier("workspace.history.newChat")
                            }
                        }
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
