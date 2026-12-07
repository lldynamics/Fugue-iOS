import SwiftData
import SwiftUI

/// Full-stage iPad Friends & Roundtables workspace featuring a dual-column directory and rich
/// character/memory inspector pane when wide, adapting cleanly to stacked list when narrow.
struct PadFriendsWorkspaceView: View {
    private enum Selection: Hashable {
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
        .sheet(item: $editingMember) { PersonaProfileEditor(draft: $0) }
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
        .confirmationDialog(
            "删除人物档案？",
            isPresented: Binding(get: { removingProfile != nil }, set: { if !$0 { removingProfile = nil } }),
            presenting: removingProfile
        ) { profile in
            Button("删除人物档案", role: .destructive) {
                deletePersona(profile)
            }
        } message: { _ in
            Text("已有聊天会保留人物资料和历史回答。")
        }
        .alert("人物档案", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(verbatim: errorMessage ?? "")
        }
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
        detailColumn
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(DS.Surface.canvas)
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
            if opensNarrowDetail && !trimmedQuery.isEmpty && visibleSelections.isEmpty {
                ContentUnavailableView {
                    Label("没有匹配的好友", systemImage: "magnifyingglass")
                } actions: {
                    Button("清除搜索") {
                        searchText = ""
                    }
                }
                .listRowBackground(Color.clear)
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

    @ViewBuilder
    private var detailColumn: some View {
        switch selection {
        case .persona(let id):
            if let profile = filteredProfiles.first(where: { $0.id == id }) {
                personaDetail(profile)
            } else {
                emptyDetailState
            }
        case .bookFriend(let id):
            if let history = filteredBookFriends.first(where: { $0.id == id }) {
                bookFriendDetail(history)
            } else {
                emptyDetailState
            }
        case .group(let id):
            if let group = filteredGroups.first(where: { $0.id == id }) {
                groupDetail(group)
            } else {
                emptyDetailState
            }
        case nil:
            if trimmedQuery.isEmpty {
                emptyDetailState
            } else {
                ContentUnavailableView {
                    Label("没有匹配的好友", systemImage: "magnifyingglass")
                } actions: {
                    Button("清除搜索") {
                        searchText = ""
                    }
                }
            }
        }
    }

    private func detailScrollContainer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                content()
            }
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(DS.Spacing.xl)
        }
    }

    private func detailSectionCard<Content: View>(
        _ title: LocalizedStringKey,
        spacing: CGFloat = DS.Spacing.sm,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
    }

    private func personaDetail(_ profile: PersonaProfile) -> some View {
        let member = try? profile.member()
        let subject = FriendMemorySubject.persona(profile)
        let summary = memoryStore.visibleSummary(for: subject)
        let entries = memoryStore.visibleEntries(for: subject, includeDisabled: false)

        return detailScrollContainer {
            HStack(alignment: .top, spacing: DS.Spacing.lg) {
                if let member {
                    PersonaAvatar(identity: PersonaByline(member), size: 60)
                }
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text(verbatim: profile.name)
                        .font(.system(.title2, design: .serif).weight(.bold))
                    if let title = member?.title, !title.isEmpty {
                        Text(verbatim: title)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let model = member?.target {
                        Text(verbatim: "\(model.providerName) · \(model.modelDisplayName)")
                            .font(.caption)
                            .foregroundStyle(theme.readableText)
                    }
                }
                Spacer()
                Menu {
                    Button("编辑人物档案") {
                        do { editingMember = try profile.member() } catch { errorMessage = error.localizedDescription }
                    }
                    Button("删除人物档案", role: .destructive) { removingProfile = profile }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                }
                .hoverEffect(.highlight)
                .accessibilityLabel(Text("\(profile.name) 的人物操作"))
            }

            // Action pills
            friendDetailActionBar(
                name: profile.name,
                subject: subject,
                memoryCount: entries.count,
                onChat: { openPrivateChat(profile) },
                onInvite: {
                    do { invitedProfile = try profile.member() } catch { errorMessage = error.localizedDescription }
                }
            )

            if let prompt = member?.rolePrompt, !prompt.isEmpty {
                detailSectionCard("人物设定与说话风格", spacing: DS.Spacing.xs) {
                    Text(verbatim: prompt)
                        .font(.body)
                        .foregroundStyle(.primary)
                }
            }

            memoryOverviewCard(subject: subject, summary: summary, entries: entries, name: profile.name)

            if let persona = member?.persona, !persona.materials.isEmpty {
                detailSectionCard("人物参考资料") {
                    ForEach(persona.materials) { material in
                        Label(material.title, systemImage: "doc.text")
                            .font(.subheadline)
                    }
                }
            }
        }
    }

    private func bookFriendDetail(_ history: BookFriendHistory) -> some View {
        let chat = history.chats[0]
        let friend = history.friend
        let book = books.first { $0.id == friend.bookID }
        let subject = FriendMemorySubject.bookFriend(friend)
        let summary = memoryStore.visibleSummary(for: subject)
        let entries = memoryStore.visibleEntries(for: subject, includeDisabled: false)

        return detailScrollContainer {
            HStack(alignment: .top, spacing: DS.Spacing.lg) {
                DSIconTile(systemImage: "book.pages", tint: theme.readableText, size: 58, cornerRadius: DS.Radius.lg)
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text(verbatim: friend.name)
                        .font(.system(.title2, design: .serif).weight(.bold))
                    Text("来自《\(friend.bookTitle)》 · \(friend.progressLabel(in: book))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            friendDetailActionBar(
                name: friend.name,
                subject: subject,
                memoryCount: entries.count,
                inviteIdentifier: "friend.invite.\(chat.id)",
                onChat: { openConversationInCurrentWindow(chat.id) },
                onInvite: { invitingBookChat = chat }
            )

            memoryOverviewCard(subject: subject, summary: summary, entries: entries, name: friend.name)

            if history.chats.count > 1 {
                detailSectionCard("不同阅读进度的对话") {
                    ForEach(history.chats) { thread in
                        if let scope = thread.activeBookFriend {
                            Button {
                                openConversationInCurrentWindow(thread.id)
                            } label: {
                                HStack {
                                    Text(verbatim: scope.progressLabel(in: book))
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(thread.updatedAt, format: .dateTime.month().day().hour().minute())
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(minHeight: DS.TouchTarget.minimum)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                        }
                    }
                }
            }
        }
    }

    private func groupDetail(_ group: Conversation) -> some View {
        detailScrollContainer {
            HStack(spacing: DS.Spacing.lg) {
                DSIconTile(systemImage: "person.3.fill", tint: .indigo, size: 58, cornerRadius: DS.Radius.lg)
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text(verbatim: group.title)
                        .font(.system(.title2, design: .serif).weight(.bold))
                    Text("\(group.activeGroupMembers.count) 位活跃成员 · \(group.messageCount) 条消息")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    openConversationInCurrentWindow(group.id)
                } label: {
                    Text("进入群聊")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.solidForeground)
                        .padding(.horizontal, DS.Spacing.lg)
                        .frame(minHeight: DS.TouchTarget.minimum)
                        .background(theme.solidFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .hoverEffect(.lift)
            }

            detailSectionCard("群成员阵容") {
                ForEach(group.groupMembers) { member in
                    HStack(spacing: DS.Spacing.md) {
                        Text(member.avatarEmoji)
                            .font(.title3)
                            .frame(width: 36, height: 36)
                            .background(Color(hex: member.accentHex).opacity(0.14), in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: member.displayLabel)
                                .font(.subheadline.weight(.semibold))
                            Text(verbatim: "\(member.target.providerName) · \(member.target.modelDisplayName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func friendDetailActionBar(
        name: String,
        subject: FriendMemorySubject,
        memoryCount: Int,
        inviteIdentifier: String? = nil,
        onChat: @escaping () -> Void,
        onInvite: @escaping () -> Void
    ) -> some View {
        HStack(spacing: DS.Spacing.sm) {
            Button(action: onChat) {
                Label("私聊", systemImage: "bubble.left.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.solidForeground)
                    .padding(.horizontal, DS.Spacing.lg)
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .background(theme.solidFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .hoverEffect(.lift)
            .accessibilityLabel(Text("与 \(name) 私聊"))

            Button { activeMemorySubject = subject } label: {
                FriendActionLabel(
                    title: memoryCount == 0 ? "记忆" : "记忆 \(memoryCount)",
                    icon: "brain.head.profile"
                )
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel(Text("\(name) 的好友记忆"))

            if preferences.showsGroupChat {
                let inviteButton = Button(action: onInvite) {
                    FriendActionLabel(title: "邀请进群", icon: "person.2.badge.plus")
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel(Text("邀请 \(name) 进群"))

                if let inviteIdentifier {
                    inviteButton.accessibilityIdentifier(inviteIdentifier)
                } else {
                    inviteButton
                }
            }
        }
    }

    private func memoryOverviewCard(subject: FriendMemorySubject, summary: String?, entries: [FriendMemoryEntry], name: String) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Label("好友持续记忆", systemImage: "brain.head.profile")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    activeMemorySubject = subject
                } label: {
                    Text("管理记忆")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.readableText)
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            }

            if let summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(verbatim: summary)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .padding(DS.Spacing.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            if entries.isEmpty {
                Text("暂无已保存的共同记忆。私聊或群聊中可自动提炼，也可点击「管理记忆」手动添加。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(entries.prefix(5)) { item in
                    HStack(alignment: .top, spacing: DS.Spacing.xs) {
                        Circle()
                            .fill(theme.tintColor)
                            .frame(width: 5, height: 5)
                            .padding(.top, 7)
                        Text(verbatim: item.content)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                    }
                }
                if entries.count > 5 {
                    Text("共 \(entries.count) 条记忆，点击右上角查看全部")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
    }

    private var emptyDetailState: some View {
        ContentUnavailableView {
            Label("选择一位好友或创建角色", systemImage: "person.2")
        } description: {
            Text("创建独立人物档案，或从书架书籍中生成按阅读进度防剧透的书中好友，并支持邀请加入圆桌群聊。")
        }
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

    private func deletePersona(_ profile: PersonaProfile) {
        do {
            let deletedProfileID = profile.id
            let isPersistent = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
            if isPersistent { try FriendMemoryStore.shared.requireReadable() }
            try context.save()
            try PendingSyncDeletions.delete(profile, kind: .personaProfile, id: deletedProfileID, in: context)
            if isPersistent {
                try? PendingSyncDeletions.flush(in: context.container, to: .shared)
                FriendMemoryStore.shared.removeMemoriesForPersona(profileID: deletedProfileID)
            }
            removingProfile = nil
            ensureSelection()
        } catch {
            context.rollback()
            errorMessage = error.localizedDescription
        }
    }

    private func routeCreatedChatIfNeeded() {
        guard let id = createdChatID else { return }
        createdChatID = nil
        openConversationInCurrentWindow(id)
    }
}
