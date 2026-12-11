import SwiftData
import SwiftUI

struct EmptyFriendsView: View {
    static func isNeeded(profiles: [PersonaProfile], conversations: [Conversation], showsGroupChat: Bool) -> Bool {
        profiles.isEmpty && !conversations.contains { chat in
            (showsGroupChat && chat.isGroupMode) || chat.activeBookFriend != nil || chat.linkedFriendName != nil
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

struct LinkedChatFriendsSection: View {
    let conversations: [Conversation]
    var matching = ""
    let onOpen: (Conversation) -> Void

    var body: some View {
        friendDirectorySection("对话好友", items: FriendsDirectoryFilter.linkedChats(conversations, matching: matching)) { chat in
            Button { onOpen(chat) } label: {
                PhoneWorkspaceRow(
                    title: chat.linkedFriendName ?? chat.title,
                    subtitle: String(localized: "继续原对话"),
                    symbol: "person.crop.circle"
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("friends.linkedConversation")
        }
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
            if AppPreferences.shared.showsBookFriends {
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
    static func linkedChats(_ conversations: [Conversation], matching query: String) -> [Conversation] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return conversations.filter { chat in
            guard let name = chat.linkedFriendName else { return false }
            return trimmed.isEmpty || name.localizedStandardContains(trimmed) || chat.title.localizedStandardContains(trimmed)
        }
    }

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

struct FriendActionLabel: View {
    let title: LocalizedStringKey
    let icon: String
    var badgeCount: Int = 0
    @Environment(\.isFriendChatSidebar) private var inSidebar
    @Environment(\.friendActionsIconOnly) private var iconOnly

    var body: some View {
        let theme = AppPreferences.shared.accentTheme
        let compact = inSidebar || iconOnly
        return Group {
            if compact { Label(title, systemImage: icon).labelStyle(.iconOnly) }
            else { Label(title, systemImage: icon).labelStyle(.titleAndIcon).lineLimit(1) }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(theme.readableText)
        .padding(.horizontal, compact ? 10 : 12).padding(.vertical, 6)
        .background(theme.softFill, in: Capsule())
        .overlay(alignment: .topTrailing) {
            if compact, badgeCount > 0 {
                Text(verbatim: "\(badgeCount)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(theme.solidForeground)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(theme.solidFill, in: Capsule())
                    .offset(x: 6, y: -6)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: DS.TouchTarget.minimum)
        .contentShape(Rectangle())
    }
}

/// Lays out friend action pills with titles when they fit, otherwise icon-only, otherwise stacked.
struct FriendActionRow<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DS.Spacing.sm) { content() }
            HStack(spacing: DS.Spacing.sm) { content() }
                .environment(\.friendActionsIconOnly, true)
            VStack(alignment: .leading, spacing: 2) { content() }
                .environment(\.friendActionsIconOnly, true)
        }
    }
}

/// Shared memory and group-invitation pill buttons reused across compact friend rows and iPad detail bars.
struct FriendMemoryAndInviteButtons: View {
    let name: String
    let memoryCount: Int
    let allowsGroupInvitations: Bool
    var inviteIdentifier: String? = nil
    var appliesHoverEffect: Bool = false
    let onOpenMemory: () -> Void
    let onInvite: () -> Void

    var body: some View {
        Button(action: onOpenMemory) {
            FriendActionLabel(
                title: memoryCount > 0 ? "记忆 \(memoryCount)" : "记忆",
                icon: "brain.head.profile",
                badgeCount: memoryCount
            )
        }
        .buttonStyle(.plain)
        .modifier(OptionalHoverHighlightModifier(enabled: appliesHoverEffect))
        .accessibilityLabel(Text("\(name) 的好友记忆"))

        if allowsGroupInvitations {
            Button(action: onInvite) {
                FriendActionLabel(title: "邀请进群", icon: "person.2.badge.plus")
            }
            .buttonStyle(.plain)
            .modifier(OptionalHoverHighlightModifier(enabled: appliesHoverEffect))
            .accessibilityLabel(Text("邀请 \(name) 进群"))
            .modifier(OptionalAccessibilityIdentifierModifier(identifier: inviteIdentifier))
        }
    }
}

private struct OptionalHoverHighlightModifier: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.hoverEffect(.highlight)
        } else {
            content
        }
    }
}

private struct OptionalAccessibilityIdentifierModifier: ViewModifier {
    let identifier: String?

    func body(content: Content) -> some View {
        if let identifier {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}

/// Shared persistence operations for deleting a persona profile and its synced memories.
enum PersonaProfileActions {
    @MainActor
    static func delete(_ profile: PersonaProfile, in context: ModelContext) throws {
        let deletedProfileID = profile.id
        let isPersistent = !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        if isPersistent { try FriendMemoryStore.shared.requireReadable() }
        try context.save()
        try PendingSyncDeletions.delete(profile, kind: .personaProfile, id: deletedProfileID, in: context)
        if isPersistent {
            try? PendingSyncDeletions.flush(in: context.container, to: .shared)
            FriendMemoryStore.shared.removeMemoriesForPersona(profileID: deletedProfileID)
        }
    }
}

struct PersonaProfileLifecycleModifier: ViewModifier {
    @Binding var editingMember: GroupMember?
    @Binding var removingProfile: PersonaProfile?
    @Binding var errorMessage: String?
    var onDeleted: () -> Void = {}

    @Environment(\.modelContext) private var context

    func body(content: Content) -> some View {
        content
            .sheet(item: $editingMember) { PersonaProfileEditor(draft: $0) }
            .confirmationDialog(
                "删除人物档案？",
                isPresented: Binding(get: { removingProfile != nil }, set: { if !$0 { removingProfile = nil } }),
                presenting: removingProfile
            ) { profile in
                Button("删除人物档案", role: .destructive) {
                    do {
                        try PersonaProfileActions.delete(profile, in: context)
                        removingProfile = nil
                        onDeleted()
                    } catch {
                        context.rollback()
                        errorMessage = error.localizedDescription
                    }
                }
            } message: { _ in
                Text("已有聊天会保留人物资料和历史回答。")
            }
            .alert(
                "人物档案",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(verbatim: errorMessage ?? "")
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
                GroupCreationFlow(providers: providers) { created in
                    onCreatedChat(created)
                    showGroupSetup = false
                }
            }
    }
}

extension View {
    func personaProfileLifecycle(
        editingMember: Binding<GroupMember?>,
        removingProfile: Binding<PersonaProfile?>,
        errorMessage: Binding<String?>,
        onDeleted: @escaping () -> Void = {}
    ) -> some View {
        modifier(PersonaProfileLifecycleModifier(
            editingMember: editingMember,
            removingProfile: removingProfile,
            errorMessage: errorMessage,
            onDeleted: onDeleted
        ))
    }

    func friendsSharedSheets(
        showBookFriends: Binding<Bool>,
        preselectedBookID: UUID?,
        invitedProfile: Binding<GroupMember?>,
        activeMemorySubject: Binding<FriendMemorySubject?>,
        invitingBookChat: Binding<Conversation?>,
        showGroupSetup: Binding<Bool>,
        providers: [ProviderConfig],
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
            onCreatedChat: onCreatedChat,
            onDismissCreatedChat: onDismissCreatedChat
        ))
    }
}
