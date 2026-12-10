import SwiftData
import SwiftUI

struct BookFriendsDirectorySection: View {
    let conversations: [Conversation]
    let books: [BookVolume]
    let allowsGroupInvitations: Bool
    var searchQuery: String = ""
    let onInviteBookFriend: (Conversation) -> Void
    var onOpenMemory: ((FriendMemorySubject) -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var fallbackMemorySubject: FriendMemorySubject?
    @State private var memoryStore = FriendMemoryStore.shared

    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }

    private var filteredHistories: [BookFriendHistory] {
        FriendsDirectoryFilter.bookFriends(conversations, books: books, matching: searchQuery)
    }

    var body: some View {
        friendDirectorySection("书中好友", items: filteredHistories) { history in
            let chat = history.chats[0]
            let friend = history.friend
            let book = books.first { $0.id == friend.bookID }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button { SystemEntryRouter.shared.conversationID = chat.id } label: {
                        HStack {
                            DSIconTile(systemImage: "book.pages", tint: theme.readableText, size: 38)
                            VStack(alignment: .leading) {
                                Text(verbatim: friend.name).font(.headline)
                                Text("来自《\(friend.bookTitle)》 · \(friend.progressLabel(in: book))")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("私聊")
                    if history.chats.count > 1 {
                        Menu {
                            ForEach(history.chats) { thread in
                                if let scope = thread.activeBookFriend {
                                    Button { SystemEntryRouter.shared.conversationID = thread.id } label: {
                                        Text(verbatim: "\(scope.progressLabel(in: book)) · \(thread.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                                    }
                                }
                            }
                        } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                        .accessibilityLabel("不同进度的对话")
                    }
                }
                let subject = FriendMemorySubject.bookFriend(friend)
                let activeCount = memoryStore.activeVisibleEntryCount(for: subject)
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                    : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    Button { SystemEntryRouter.shared.conversationID = chat.id } label: {
                        FriendActionLabel(title: "私聊", icon: "bubble.left")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("与 \(friend.name) 私聊"))
                    FriendMemoryAndInviteButtons(
                        name: friend.name,
                        memoryCount: activeCount,
                        allowsGroupInvitations: allowsGroupInvitations,
                        inviteIdentifier: "friend.invite.\(chat.id)",
                        onOpenMemory: {
                            if let onOpenMemory { onOpenMemory(subject) }
                            else { fallbackMemorySubject = subject }
                        },
                        onInvite: { onInviteBookFriend(chat) }
                    )
                }
            }
        }
        .sheet(item: $fallbackMemorySubject) { subject in
            FriendMemorySheet(subjects: [subject])
        }
    }
}

struct PhoneFriendsView: View {
    @Query(sort: \PersonaProfile.name) private var profiles: [PersonaProfile]
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \AssistantPreset.sortOrder) private var presets: [AssistantPreset]

    @State private var preferences = AppPreferences.shared
    @State private var searchText = ""
    @State private var showBookFriends = false
    @State private var preselectedBookID: UUID?
    @State private var showGroupSetup = false
    @State private var invitedProfile: GroupMember?
    @State private var inviting: Conversation?
    @State private var activeMemorySubject: FriendMemorySubject?
    @State private var createdChatID: UUID?
    @State private var listWidth: CGFloat = 0

    private var wideContentMargin: CGFloat? {
        guard listWidth > 760 else { return nil }
        return (listWidth - 720) / 2
    }

    private var filteredGroupChats: [Conversation] {
        FriendsDirectoryFilter.groups(conversations, matching: searchText)
    }

    var body: some View {
        List {
            LinkedChatFriendsSection(conversations: conversations, matching: searchText) { id in
                SystemEntryRouter.shared.conversationID = id
            }

            PersonaDirectorySection(
                profiles: profiles,
                invite: { invitedProfile = $0 },
                allowsGroupInvitations: preferences.showsGroupChat,
                searchQuery: searchText,
                onOpenMemory: { activeMemorySubject = $0 }
            )

            BookFriendsDirectorySection(
                conversations: conversations,
                books: books,
                allowsGroupInvitations: preferences.showsGroupChat,
                searchQuery: searchText,
                onInviteBookFriend: { inviting = $0 },
                onOpenMemory: { activeMemorySubject = $0 }
            )

            if preferences.showsGroupChat {
                friendDirectorySection("圆桌群聊", items: filteredGroupChats) { group in
                    Button { SystemEntryRouter.shared.conversationID = group.id } label: {
                        PhoneWorkspaceRow(
                            title: group.title,
                            subtitle: group.groupMembers.map(\.name).joined(separator: " · "),
                            symbol: "person.3"
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.horizontal, wideContentMargin, for: .scrollContent)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        .background(DS.Surface.canvas)
        .overlay {
            let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if EmptyFriendsView.isNeeded(profiles: profiles, conversations: conversations, showsGroupChat: preferences.showsGroupChat) {
                EmptyFriendsView()
            } else if !trimmedQuery.isEmpty,
                      filteredGroupChats.isEmpty,
                      FriendsDirectoryFilter.linkedChats(conversations, matching: trimmedQuery).isEmpty,
                      FriendsDirectoryFilter.profiles(profiles, matching: trimmedQuery).isEmpty,
                      FriendsDirectoryFilter.bookFriends(conversations, books: books, matching: trimmedQuery).isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .navigationTitle("好友")
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "搜索好友或书名"
        )
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                FriendsAddMenu(
                    providers: providers,
                    onCreateBookFriend: {
                        preselectedBookID = books.first?.id
                        showBookFriends = true
                    },
                    onCreateGroup: preferences.showsGroupChat ? { showGroupSetup = true } : nil
                )
            }
        }
        .friendsSharedSheets(
            showBookFriends: $showBookFriends,
            preselectedBookID: preselectedBookID,
            invitedProfile: $invitedProfile,
            activeMemorySubject: $activeMemorySubject,
            invitingBookChat: $inviting,
            showGroupSetup: $showGroupSetup,
            providers: providers,
            presets: presets,
            onCreatedChat: { createdChatID = $0.id },
            onDismissCreatedChat: routeCreatedChatIfNeeded
        )
    }

    private func routeCreatedChatIfNeeded() {
        guard let id = createdChatID else { return }
        createdChatID = nil
        SystemEntryRouter.shared.conversationID = id
    }
}
