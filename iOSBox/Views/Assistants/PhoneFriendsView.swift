import SwiftData
import SwiftUI
import FuguePersistence

struct BookFriendsDirectorySection: View {
    @Environment(\.friendChatRoute) private var openFriendConversation
    let conversations: [Conversation]
    let books: [BookVolume]
    var searchQuery: String = ""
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
                    Button { openFriendConversation(chat) } label: {
                        HStack {
                            DSIconTile(systemImage: "book.pages", tint: theme.readableText, size: 38, cornerRadius: 19)
                            VStack(alignment: .leading) {
                                Text(verbatim: friend.name).font(.headline)
                                Text("来自《\(friend.bookTitle)》 · \(friend.progressLabel(in: book))")
                                    .font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                                if !chat.lastMessagePreview.isEmpty {
                                    Text(verbatim: MarkdownPreviewText.strip(chat.lastMessagePreview))
                                        .font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                                }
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
                                    Button { openFriendConversation(thread) } label: {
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
                FriendActionRow {
                    Button { openFriendConversation(chat) } label: {
                        FriendActionLabel(title: "私聊", icon: "bubble.left")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("与 \(friend.name) 私聊"))
                    FriendMemoryButton(
                        name: friend.name,
                        memoryCount: activeCount,
                        onOpenMemory: {
                            if let onOpenMemory { onOpenMemory(subject) }
                            else { fallbackMemorySubject = subject }
                        }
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

    @State private var preferences = AppPreferences.shared
    @State private var module: FriendsModule?
    @State private var searchText = ""
    @State private var showBookFriends = false
    @State private var preselectedBookID: UUID?
    @State private var activeMemorySubject: FriendMemorySubject?
    @Environment(\.friendChatRoute) private var openFriendConversation
    @State private var createdChat: Conversation?
    @State private var listWidth: CGFloat = 0

    private var wideContentMargin: CGFloat? {
        guard listWidth > 760 else { return nil }
        return (listWidth - 720) / 2
    }

    var body: some View {
        List {
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                FriendsModulesSection(destination: $module)
                if preferences.showsBookFriends && EmptyFriendsView.isNeeded(profiles: profiles, conversations: conversations, showsGroupChat: false) {
                    EmptyFriendsView().listRowBackground(Color.clear)
                }
            }
            if preferences.showsBookFriends {
                LinkedChatFriendsSection(conversations: conversations, matching: searchText, onOpen: openFriendConversation.callAsFunction)

                PersonaDirectorySection(
                    profiles: profiles,
                    latestChats: FriendsDirectoryFilter.latestPersonaChats(conversations),
                    searchQuery: searchText,
                    onOpenMemory: { activeMemorySubject = $0 }
                )

                BookFriendsDirectorySection(
                    conversations: conversations,
                    books: books,
                    searchQuery: searchText,
                    onOpenMemory: { activeMemorySubject = $0 }
                )
            }
        }
        .accessibilityIdentifier("friends.chatList")
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.horizontal, wideContentMargin, for: .scrollContent)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        .background(DS.Surface.canvas)
        .overlay {
            let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedQuery.isEmpty,
               (!preferences.showsBookFriends || (
                   FriendsDirectoryFilter.linkedChats(conversations, matching: trimmedQuery).isEmpty &&
                   FriendsDirectoryFilter.profiles(profiles, matching: trimmedQuery).isEmpty &&
                   FriendsDirectoryFilter.bookFriends(conversations, books: books, matching: trimmedQuery).isEmpty
               )) {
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
            ToolbarItem(placement: .topBarTrailing) { OptionalModuleControls() }
            if preferences.showsBookFriends {
                ToolbarItem(placement: .topBarTrailing) {
                    FriendsAddMenu(
                        providers: providers,
                        onCreateBookFriend: {
                            preselectedBookID = books.first?.id
                            showBookFriends = true
                        }
                    )
                }
            }
        }
        .modifier(FriendsModulePresentation(destination: $module, onOpenConversation: openFriendConversation.callAsFunction))
        .friendsSharedSheets(
            showBookFriends: $showBookFriends,
            preselectedBookID: preselectedBookID,
            activeMemorySubject: $activeMemorySubject,
            onCreatedChat: { createdChat = $0 },
            onDismissCreatedChat: routeCreatedChatIfNeeded
        )
    }

    private func routeCreatedChatIfNeeded() {
        guard let chat = createdChat else { return }
        createdChat = nil
        openFriendConversation(chat)
    }
}
