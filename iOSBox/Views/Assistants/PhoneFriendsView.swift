import SwiftData
import SwiftUI

struct EmptyFriendsView: View {
    static func isNeeded(profiles: [PersonaProfile], conversations: [Conversation], showsGroupChat: Bool) -> Bool {
        profiles.isEmpty && !conversations.contains { chat in
            (showsGroupChat && chat.isGroupMode) || chat.activeBookFriend != nil
        }
    }

    var body: some View {
        ContentUnavailableView {
            Label("暂无好友", systemImage: "person.2")
        } description: {
            Text("点右上角「＋」添加好友。")
        }
    }
}

@MainActor
@ViewBuilder
func friendDirectorySection<Item: Identifiable, Row: View>(
    _ title: LocalizedStringKey,
    items: [Item],
    @ViewBuilder row: @escaping (Item) -> Row
) -> some View {
    if !items.isEmpty {
        Section(title) {
            ForEach(items, content: row)
        }
    }
}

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
                    Button {
                        if let onOpenMemory { onOpenMemory(subject) }
                        else { fallbackMemorySubject = subject }
                    } label: {
                        FriendActionLabel(
                            title: activeCount > 0 ? "记忆 \(activeCount)" : "记忆",
                            icon: "brain.head.profile"
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("\(friend.name) 的好友记忆"))
                    if allowsGroupInvitations {
                        Button { onInviteBookFriend(chat) } label: {
                            FriendActionLabel(title: "邀请进群", icon: "person.2.badge.plus")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("邀请 \(friend.name) 进群"))
                        .accessibilityIdentifier("friend.invite.\(chat.id)")
                    }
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

    private var filteredGroupChats: [Conversation] {
        FriendsDirectoryFilter.groups(conversations, matching: searchText)
    }

    var body: some View {
        List {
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
        .background(DS.Surface.canvas)
        .overlay {
            let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if EmptyFriendsView.isNeeded(profiles: profiles, conversations: conversations, showsGroupChat: preferences.showsGroupChat) {
                EmptyFriendsView()
            } else if !trimmedQuery.isEmpty,
                      filteredGroupChats.isEmpty,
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

struct FriendsAddMenu: View {
    let providers: [ProviderConfig]
    let onCreateBookFriend: () -> Void
    var onCreateGroup: (() -> Void)? = nil

    @State private var draft: GroupMember?
    @State private var pendingTarget: ResolvedModelTarget?
    @State private var connecting = false

    var body: some View {
        Menu {
            Button {
                let ready = ProviderConfig.readyTargets(in: providers)
                if let target = AppPreferences.shared.initialTarget(from: ready) ?? ready.first {
                    createPersona(using: target)
                } else {
                    connecting = true
                }
            } label: {
                Label("新建人物档案", systemImage: "person.crop.circle.badge.plus")
            }
            Button(action: onCreateBookFriend) {
                Label("从书中创建好友", systemImage: "book.pages")
            }
            if let onCreateGroup {
                Button(action: onCreateGroup) {
                    Label("发起圆桌群聊", systemImage: "person.3")
                }
            }
        } label: {
            Label("添加好友", systemImage: "plus")
        }
        .accessibilityIdentifier("friends.addMenu")
        .sheet(isPresented: $connecting, onDismiss: {
            if let target = pendingTarget {
                pendingTarget = nil
                createPersona(using: target)
            }
        }) {
            FirstModelSetupSheet { target in
                pendingTarget = target
                connecting = false
            }
        }
        .sheet(item: $draft) { PersonaProfileEditor(draft: $0) }
    }

    private func createPersona(using target: ResolvedModelTarget) {
        draft = GroupMember(name: "", rolePrompt: "", target: target)
    }
}

enum FriendsDirectoryFilter {
    static func profiles(_ profiles: [PersonaProfile], matching query: String) -> [PersonaProfile] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return profiles }
        return profiles.filter { profile in
            let member = try? profile.member()
            return profile.name.localizedStandardContains(trimmed)
                || (member?.title.localizedStandardContains(trimmed) ?? false)
                || (member?.rolePrompt.localizedStandardContains(trimmed) ?? false)
        }
    }

    static func bookFriends(
        _ conversations: [Conversation],
        books: [BookVolume],
        matching query: String
    ) -> [BookFriendHistory] {
        let all = BookFriendHistory.grouped(conversations)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        return all.filter { history in
            let friend = history.friend
            let book = books.first { $0.id == friend.bookID }
            return friend.name.localizedStandardContains(trimmed)
                || friend.bookTitle.localizedStandardContains(trimmed)
                || friend.progressLabel(in: book).localizedStandardContains(trimmed)
        }
    }

    static func groups(_ conversations: [Conversation], matching query: String) -> [Conversation] {
        let groups = conversations.filter(\.isGroupMode)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return groups }
        return groups.filter { chat in
            chat.title.localizedStandardContains(trimmed)
                || chat.groupMembers.contains { $0.name.localizedStandardContains(trimmed) }
        }
    }
}

struct FriendsSharedSheetsModifier: ViewModifier {
    @Binding var showBookFriends: Bool
    let preselectedBookID: UUID?
    @Binding var invitedProfile: GroupMember?
    @Binding var activeMemorySubject: FriendMemorySubject?
    @Binding var invitingBookChat: Conversation?
    @Binding var showGroupSetup: Bool
    let providers: [ProviderConfig]
    let presets: [AssistantPreset]
    let onCreatedChat: (Conversation) -> Void
    let onDismissCreatedChat: () -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showBookFriends, onDismiss: onDismissCreatedChat) {
                BookFriendSetupSheet(initialBookID: preselectedBookID) { chat in
                    onCreatedChat(chat)
                    showBookFriends = false
                }
            }
            .sheet(item: $invitedProfile) { PersonaInvitationView(member: $0) }
            .sheet(item: $activeMemorySubject) { subject in
                FriendMemorySheet(subjects: [subject])
            }
            .sheet(item: $invitingBookChat, onDismiss: onDismissCreatedChat) { chat in
                if let friend = chat.activeBookFriend {
                    BookInvitationSheet(friend: friend) { opened in
                        onCreatedChat(opened)
                        invitingBookChat = nil
                    }
                }
            }
            .sheet(isPresented: $showGroupSetup, onDismiss: onDismissCreatedChat) {
                GroupCreationFlow(providers: providers, presets: presets) { created in
                    onCreatedChat(created)
                    showGroupSetup = false
                }
            }
    }
}

extension View {
    func friendsSharedSheets(
        showBookFriends: Binding<Bool>,
        preselectedBookID: UUID?,
        invitedProfile: Binding<GroupMember?>,
        activeMemorySubject: Binding<FriendMemorySubject?>,
        invitingBookChat: Binding<Conversation?>,
        showGroupSetup: Binding<Bool>,
        providers: [ProviderConfig],
        presets: [AssistantPreset],
        onCreatedChat: @escaping (Conversation) -> Void,
        onDismissCreatedChat: @escaping () -> Void
    ) -> some View {
        modifier(FriendsSharedSheetsModifier(
            showBookFriends: showBookFriends,
            preselectedBookID: preselectedBookID,
            invitedProfile: invitedProfile,
            activeMemorySubject: activeMemorySubject,
            invitingBookChat: invitingBookChat,
            showGroupSetup: showGroupSetup,
            providers: providers,
            presets: presets,
            onCreatedChat: onCreatedChat,
            onDismissCreatedChat: onDismissCreatedChat
        ))
    }
}
