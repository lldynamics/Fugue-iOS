import SwiftData
import SwiftUI

/// Right-hand detail inspector pane for `PadFriendsWorkspaceView`, presenting personas,
/// spoiler-scoped book friends, and roundtable groups.
struct PadFriendsDetailPane: View {
    let selection: PadFriendsWorkspaceView.Selection?
    let trimmedQuery: String
    let hasMatchingLinkedChats: Bool
    let filteredProfiles: [PersonaProfile]
    let filteredBookFriends: [BookFriendHistory]
    let filteredGroups: [Conversation]
    let books: [BookVolume]
    let preferences: AppPreferences
    let memoryStore: FriendMemoryStore
    let onClearSearch: () -> Void
    let onEditPersona: (PersonaProfile) -> Void
    let onDeletePersona: (PersonaProfile) -> Void
    let onOpenPrivateChat: (PersonaProfile) -> Void
    let onInvitePersona: (PersonaProfile) -> Void
    let onOpenConversation: (UUID) -> Void
    let onInviteBookChat: (Conversation) -> Void
    let onOpenMemory: (FriendMemorySubject) -> Void

    private var theme: DS.AccentTheme { preferences.accentTheme }

    var body: some View {
        Group {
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
                if trimmedQuery.isEmpty || hasMatchingLinkedChats {
                    emptyDetailState
                } else {
                    ContentUnavailableView {
                        Label("没有匹配的好友", systemImage: "magnifyingglass")
                    } actions: {
                        Button("清除搜索", action: onClearSearch)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DS.Surface.canvas)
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
                    Button("编辑人物档案") { onEditPersona(profile) }
                    Button("删除人物档案", role: .destructive) { onDeletePersona(profile) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                }
                .hoverEffect(.highlight)
                .accessibilityLabel(Text("\(profile.name) 的人物操作"))
            }

            friendDetailActionBar(
                name: profile.name,
                subject: subject,
                memoryCount: entries.count,
                onChat: { onOpenPrivateChat(profile) },
                onInvite: { onInvitePersona(profile) }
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
                onChat: { onOpenConversation(chat.id) },
                onInvite: { onInviteBookChat(chat) }
            )

            memoryOverviewCard(subject: subject, summary: summary, entries: entries, name: friend.name)

            if history.chats.count > 1 {
                detailSectionCard("不同阅读进度的对话") {
                    ForEach(history.chats) { thread in
                        if let scope = thread.activeBookFriend {
                            Button {
                                onOpenConversation(thread.id)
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
                    onOpenConversation(group.id)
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

            FriendMemoryAndInviteButtons(
                name: name,
                memoryCount: memoryCount,
                allowsGroupInvitations: preferences.showsGroupChat,
                inviteIdentifier: inviteIdentifier,
                appliesHoverEffect: true,
                onOpenMemory: { onOpenMemory(subject) },
                onInvite: onInvite
            )
        }
    }

    private func memoryOverviewCard(
        subject: FriendMemorySubject,
        summary: String?,
        entries: [FriendMemoryEntry],
        name: String
    ) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Label("好友持续记忆", systemImage: "brain.head.profile")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    onOpenMemory(subject)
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
}
