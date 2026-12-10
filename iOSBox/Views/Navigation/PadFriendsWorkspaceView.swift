import SwiftData
import SwiftUI

/// Full-stage iPad Friends & Roundtables workspace featuring a dual-column directory and rich
/// character/memory inspector pane when wide, adapting cleanly to stacked list when narrow.
struct PadFriendsWorkspaceView: View {
    enum Selection: Hashable {
        case persona(UUID)
        case bookFriend(BookFriendHistory.ID)
        case group(UUID)

        var storageKey: String {
            switch self {
            case .persona(let id): return "persona:\(id.uuidString)"
            case .bookFriend(let id): return "bookFriend:\(id.book.uuidString):\(id.name)"
            case .group(let id): return "group:\(id.uuidString)"
            }
        }

        init?(storageKey: String) {
            if storageKey.hasPrefix("persona:"),
               let id = UUID(uuidString: String(storageKey.dropFirst("persona:".count))) {
                self = .persona(id)
                return
            }
            if storageKey.hasPrefix("group:"),
               let id = UUID(uuidString: String(storageKey.dropFirst("group:".count))) {
                self = .group(id)
                return
            }
            if storageKey.hasPrefix("bookFriend:") {
                let remainder = String(storageKey.dropFirst("bookFriend:".count))
                if let sep = remainder.firstIndex(of: ":"),
                   let bookID = UUID(uuidString: String(remainder[..<sep])) {
                    let name = String(remainder[remainder.index(after: sep)...])
                    self = .bookFriend(BookFriendHistory.ID(book: bookID, name: name))
                    return
                }
            }
            return nil
        }
    }

    @Environment(\.modelContext) private var context
    @Environment(WorkspaceNavigation.self) private var workspaceNavigation: WorkspaceNavigation?
    @SceneStorage("iosbox.scene.friendsSelection") private var sceneSelectionRaw: String = ""
    @State private var didRestoreSceneSelection = false
    @Query(sort: \PersonaProfile.name) private var profiles: [PersonaProfile]
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \AssistantPreset.sortOrder) private var presets: [AssistantPreset]

    @State private var preferences = AppPreferences.shared
    @State private var memoryStore = FriendMemoryStore.shared
    @State private var searchText = ""
    @State private var selection: Selection?
    @State private var showingNarrowDetail = false
    @State private var selectionBeforeSearch: Selection?
    @State private var editingMember: GroupMember?
    @State private var removingProfile: PersonaProfile?
    @State private var showBookFriends = false
    @State private var preselectedBookID: UUID?
    @State private var showGroupSetup = false
    @State private var invitedProfile: GroupMember?
    @State private var invitingBookChat: Conversation?
    @State private var activeMemorySubject: FriendMemorySubject?
    @State private var createdChatID: UUID?
    @State private var errorMessage: String?

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredProfiles: [PersonaProfile] {
        FriendsDirectoryFilter.profiles(profiles, matching: trimmedQuery)
    }

    private var filteredBookFriends: [BookFriendHistory] {
        FriendsDirectoryFilter.bookFriends(conversations, books: books, matching: trimmedQuery)
    }

    private var filteredGroups: [Conversation] {
        FriendsDirectoryFilter.groups(conversations, matching: trimmedQuery)
    }

    var body: some View {
        GeometryReader { geometry in
            let isWide = geometry.size.width >= 700
            Group {
                if isWide {
                    wideWorkspaceStage(width: geometry.size.width)
                } else {
                    narrowWorkspaceStage
                }
            }
            .onChange(of: isWide) { _, nowWide in
                if nowWide {
                    showingNarrowDetail = false
                }
            }
        }
        .onAppear {
            if !didRestoreSceneSelection {
                didRestoreSceneSelection = true
                if !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly),
                   let restored = Selection(storageKey: sceneSelectionRaw),
                   visibleSelections.contains(restored) {
                    selection = restored
                }
            }
            ensureSelection()
        }
        .onChange(of: selection) { _, newValue in
            guard didRestoreSceneSelection,
                  trimmedQuery.isEmpty,
                  !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return }
            sceneSelectionRaw = newValue?.storageKey ?? ""
        }
        .onChange(of: trimmedQuery) { old, query in
            if old.isEmpty { selectionBeforeSearch = selection }
            if query.isEmpty {
                selection = selectionBeforeSearch
                selectionBeforeSearch = nil
            }
            ensureSelection()
        }
        .onChange(of: visibleSelections) { ensureSelection() }
        .personaProfileLifecycle(
            editingMember: $editingMember,
            removingProfile: $removingProfile,
            errorMessage: $errorMessage,
            onDeleted: ensureSelection
        )
        .friendsSharedSheets(
            showBookFriends: $showBookFriends,
            preselectedBookID: preselectedBookID,
            invitedProfile: $invitedProfile,
            activeMemorySubject: $activeMemorySubject,
            invitingBookChat: $invitingBookChat,
            showGroupSetup: $showGroupSetup,
            providers: providers,
            presets: presets,
            onCreatedChat: { createdChatID = $0.id },
            onDismissCreatedChat: routeCreatedChatIfNeeded
        )
    }

    private var activeDetailTitle: String {
        switch selection {
        case .persona(let id):
            return filteredProfiles.first(where: { $0.id == id })?.name ?? String(localized: "好友")
        case .bookFriend(let id):
            return filteredBookFriends.first(where: { $0.id == id })?.friend.name ?? String(localized: "好友")
        case .group(let id):
            return filteredGroups.first(where: { $0.id == id })?.title ?? String(localized: "好友")
        case nil:
            return String(localized: "好友")
        }
    }

    @ViewBuilder
    private var friendsAddToolbarItem: some View {
        FriendsAddMenu(
            providers: providers,
            onCreateBookFriend: {
                preselectedBookID = books.first?.id
                showBookFriends = true
            },
            onCreateGroup: preferences.showsGroupChat ? { showGroupSetup = true } : nil
        )
    }

    private func searchableDirectoryPane(opensNarrowDetail: Bool) -> some View {
        VStack(spacing: 0) {
            PadDirectorySearchBar(
                text: $searchText,
                placeholder: String(localized: "搜索好友或书名")
            )
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.top, DS.Spacing.xs)
            directoryColumn(opensNarrowDetail: opensNarrowDetail)
        }
        .background(DS.Surface.grouped)
    }

    private var detailPane: some View {
        PadFriendsDetailPane(
            selection: selection,
            trimmedQuery: trimmedQuery,
            hasMatchingLinkedChats: !FriendsDirectoryFilter.linkedChats(conversations, matching: trimmedQuery).isEmpty,
            filteredProfiles: filteredProfiles,
            filteredBookFriends: filteredBookFriends,
            filteredGroups: filteredGroups,
            books: books,
            preferences: preferences,
            memoryStore: memoryStore,
            onClearSearch: { searchText = "" },
            onEditPersona: { profile in
                do { editingMember = try profile.member() } catch { errorMessage = error.localizedDescription }
            },
            onDeletePersona: { removingProfile = $0 },
            onOpenPrivateChat: { openPrivateChat($0) },
            onInvitePersona: { profile in
                do { invitedProfile = try profile.member() } catch { errorMessage = error.localizedDescription }
            },
            onOpenConversation: { openConversationInCurrentWindow($0) },
            onInviteBookChat: { invitingBookChat = $0 },
            onOpenMemory: { activeMemorySubject = $0 }
        )
    }

    @ViewBuilder
    private func wideWorkspaceStage(width: CGFloat) -> some View {
        let dirWidth: CGFloat = min(336, max(264, width * 0.34))
        NavigationStack {
            Group {
                if EmptyFriendsView.isNeeded(profiles: profiles, conversations: conversations, showsGroupChat: preferences.showsGroupChat) {
                    EmptyFriendsView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(DS.Surface.canvas)
                } else {
                    HStack(spacing: 0) {
                        searchableDirectoryPane(opensNarrowDetail: false)
                            .frame(width: dirWidth)
                            .frame(maxHeight: .infinity)

                        Divider()

                        detailPane
                    }
                }
            }
            .navigationTitle("好友")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                PadCompactSpaceToolbarContent()
                ToolbarItem(placement: .topBarTrailing) { friendsAddToolbarItem }
            }
        }
    }

    private var narrowWorkspaceStage: some View {
        NavigationStack {
            Group {
                if EmptyFriendsView.isNeeded(profiles: profiles, conversations: conversations, showsGroupChat: preferences.showsGroupChat) {
                    EmptyFriendsView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(DS.Surface.canvas)
                } else if showingNarrowDetail && selection != nil {
                    detailPane
                } else {
                    searchableDirectoryPane(opensNarrowDetail: true)
                }
            }
            .navigationTitle(showingNarrowDetail && selection != nil ? activeDetailTitle : String(localized: "好友"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if showingNarrowDetail && selection != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showingNarrowDetail = false } label: {
                            Label("好友", systemImage: "chevron.backward")
                                .labelStyle(.titleAndIcon)
                        }
                        .hoverEffect(.highlight)
                    }
                } else {
                    PadCompactSpaceToolbarContent()
                    ToolbarItem(placement: .topBarTrailing) { friendsAddToolbarItem }
                }
            }
        }
    }

    private func directoryRow<Avatar: View, Subtitle: View>(
        selection item: Selection,
        opensNarrowDetail: Bool,
        title: String,
        accessibilityLabel: String? = nil,
        @ViewBuilder avatar: () -> Avatar,
        @ViewBuilder subtitle: () -> Subtitle
    ) -> some View {
        let isSelected = selection == item
        let button = Button {
            selection = item
            if opensNarrowDetail { showingNarrowDetail = true }
        } label: {
            HStack(spacing: DS.Spacing.sm) {
                avatar()
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    subtitle()
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)

        return Group {
            if let accessibilityLabel {
                button.accessibilityLabel(Text(verbatim: accessibilityLabel))
            } else {
                button
            }
        }
        .listRowBackground(
            RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                .fill(isSelected ? theme.softFill : DS.Surface.card)
                .padding(.vertical, 1)
        )
    }

    private func directoryColumn(opensNarrowDetail: Bool) -> some View {
        List {
            if opensNarrowDetail && !trimmedQuery.isEmpty && visibleSelections.isEmpty
                && FriendsDirectoryFilter.linkedChats(conversations, matching: trimmedQuery).isEmpty {
                ContentUnavailableView {
                    Label("没有匹配的好友", systemImage: "magnifyingglass")
                } actions: {
                    Button("清除搜索") {
                        searchText = ""
                    }
                }
                .listRowBackground(Color.clear)
            }

            LinkedChatFriendsSection(conversations: conversations, matching: trimmedQuery) { id in
                openConversationInCurrentWindow(id)
            }

            friendDirectorySection("人物档案", items: filteredProfiles) { profile in
                let member = try? profile.member()
                let subject = FriendMemorySubject.persona(profile)
                let memCount = memoryStore.activeVisibleEntryCount(for: subject)

                directoryRow(
                    selection: .persona(profile.id),
                    opensNarrowDetail: opensNarrowDetail,
                    title: profile.name,
                    accessibilityLabel: profile.name
                ) {
                    if let member {
                        PersonaAvatar(identity: PersonaByline(member), size: 36)
                    }
                } subtitle: {
                    if let title = member?.title, !title.isEmpty {
                        Text(verbatim: title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if memCount > 0 {
                        Text("\(memCount) 条共同记忆")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            friendDirectorySection("书中好友", items: filteredBookFriends) { history in
                let friend = history.friend
                let book = books.first { $0.id == friend.bookID }

                directoryRow(
                    selection: .bookFriend(history.id),
                    opensNarrowDetail: opensNarrowDetail,
                    title: friend.name
                ) {
                    DSIconTile(systemImage: "book.pages", tint: theme.readableText, size: 36, cornerRadius: DS.Radius.sm)
                } subtitle: {
                    Text("《\(friend.bookTitle)》 · \(friend.progressLabel(in: book))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if preferences.showsGroupChat {
                friendDirectorySection("圆桌群聊", items: filteredGroups) { group in
                    directoryRow(
                        selection: .group(group.id),
                        opensNarrowDetail: opensNarrowDetail,
                        title: group.title
                    ) {
                        DSIconTile(systemImage: "person.3", tint: .indigo, size: 36, cornerRadius: DS.Radius.sm)
                    } subtitle: {
                        Text(group.groupMembers.map(\.name).joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    private var visibleSelections: [Selection] {
        filteredProfiles.map { .persona($0.id) }
            + filteredBookFriends.map { .bookFriend($0.id) }
            + (preferences.showsGroupChat ? filteredGroups.map { .group($0.id) } : [])
    }

    private func ensureSelection() {
        let choices = visibleSelections
        if let selection, choices.contains(selection) { return }
        selection = choices.first
    }

    private func openConversationInCurrentWindow(_ id: UUID) {
        BookshelfReadingMetrics.openConversationInCurrentWindow(id, navigation: workspaceNavigation)
    }

    private func openPrivateChat(_ profile: PersonaProfile) {
        do {
            let chatID = try PersonaLibrary.privateChat(with: profile, in: context).id
            openConversationInCurrentWindow(chatID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func routeCreatedChatIfNeeded() {
        guard let id = createdChatID else { return }
        createdChatID = nil
        openConversationInCurrentWindow(id)
    }
}
