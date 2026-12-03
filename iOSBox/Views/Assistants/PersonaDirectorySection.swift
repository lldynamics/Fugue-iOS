import SwiftUI
import SwiftData

struct PersonaDirectorySection: View {
    let profiles: [PersonaProfile]
    let invite: (GroupMember) -> Void
    let allowsGroupInvitations: Bool
    var searchQuery: String = ""
    var onOpenMemory: ((FriendMemorySubject) -> Void)? = nil
    @Environment(\.modelContext) private var context
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var editing: GroupMember?
    @State private var fallbackMemorySubject: FriendMemorySubject?
    @State private var removing: PersonaProfile?
    @State private var error: String?
    @State private var memoryStore = FriendMemoryStore.shared

    private var filteredProfiles: [PersonaProfile] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return profiles }
        return profiles.filter { profile in
            let member = try? profile.member()
            return profile.name.localizedStandardContains(query)
                || (member?.title.localizedStandardContains(query) ?? false)
                || (member?.rolePrompt.localizedStandardContains(query) ?? false)
        }
    }

    var body: some View {
        friendDirectorySection("人物档案", items: filteredProfiles) { profile in
            let member = try? profile.member()
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button { openPrivateChat(profile) } label: {
                        HStack {
                            if let member { PersonaAvatar(identity: PersonaByline(member), size: 38) }
                            VStack(alignment: .leading) {
                                Text(verbatim: profile.name).font(.headline)
                                if let title = member?.title, !title.isEmpty {
                                    Text(verbatim: title).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: profile.name))
                    .accessibilityHint("私聊")
                    Spacer()
                    Menu {
                        Button("好友记忆") { presentMemory(.persona(profile)) }
                        Button("编辑人物档案") { do { editing = try profile.member() } catch { self.error = error.localizedDescription } }
                        Button("删除人物档案", role: .destructive) { removing = profile }
                    } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                    .accessibilityLabel(Text("\(profile.name) 的人物操作"))
                }
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                    : AnyLayout(HStackLayout(spacing: 8))
                layout { actions(for: profile) }
            }
        }
        .sheet(item: $editing) { PersonaProfileEditor(draft: $0) }
        .sheet(item: $fallbackMemorySubject) { subject in FriendMemorySheet(subjects: [subject]) }
        .confirmationDialog("删除人物档案？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { profile in
            Button("删除人物档案", role: .destructive) {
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
                } catch { context.rollback(); self.error = error.localizedDescription }
            }
        } message: { _ in Text("已有聊天会保留人物资料和历史回答。") }
        .alert("人物档案", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(verbatim: error ?? "") }
    }

    private func openPrivateChat(_ profile: PersonaProfile) {
        do {
            SystemEntryRouter.shared.conversationID = try PersonaLibrary.privateChat(with: profile, in: context).id
        } catch { self.error = error.localizedDescription }
    }

    private func presentMemory(_ subject: FriendMemorySubject) {
        if let onOpenMemory {
            onOpenMemory(subject)
        } else {
            fallbackMemorySubject = subject
        }
    }

    @ViewBuilder
    private func actions(for profile: PersonaProfile) -> some View {
        let subject = FriendMemorySubject.persona(profile)
        let activeCount = memoryStore.activeVisibleEntryCount(for: subject)
        Button { openPrivateChat(profile) } label: {
            FriendActionLabel(title: "私聊", icon: "bubble.left")
        }.buttonStyle(.plain)
        .accessibilityLabel(Text("与 \(profile.name) 私聊"))
        Button { presentMemory(subject) } label: {
            FriendActionLabel(
                title: activeCount > 0 ? "记忆 \(activeCount)" : "记忆",
                icon: "brain.head.profile"
            )
        }.buttonStyle(.plain)
        .accessibilityLabel(Text("\(profile.name) 的好友记忆"))
        if allowsGroupInvitations {
            Button {
                do { invite(try profile.member()) } catch { self.error = error.localizedDescription }
            } label: {
                FriendActionLabel(title: "邀请进群", icon: "person.2.badge.plus")
            }.buttonStyle(.plain)
            .accessibilityLabel(Text("邀请 \(profile.name) 进群"))
        }
    }
}

struct FriendActionLabel: View {
    let title: LocalizedStringKey
    let icon: String

    var body: some View {
        let theme = AppPreferences.shared.accentTheme
        return Label(title, systemImage: icon)
            .labelStyle(.titleAndIcon)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(theme.readableText)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(theme.softFill, in: Capsule())
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
    }
}

struct PersonaProfileEditor: View {
    @State var draft: GroupMember
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    private static let emojiPresets = ["🧠", "✍️", "🔬", "⚖️", "🎨", "📚", "💼", "🧭", "🤖", "🦊"]
    private static let colorPresets = ["#3F6EF6", "#10A37F", "#D97757", "#8B5CF6", "#D97706", "#DC2626", "#0891B2", "#475569"]

    var body: some View {
        NavigationStack {
            Form {
                Section("基本资料") {
                    TextField("人物姓名", text: $draft.name)
                    TextField("头衔或身份（可选）", text: $draft.title)
                    TextField("说话风格与关注点", text: $draft.rolePrompt, axis: .vertical)
                        .lineLimit(3...6)
                }

                Section("头像与主题色") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.emojiPresets, id: \.self) { emoji in
                                Button {
                                    draft.avatarEmoji = emoji
                                } label: {
                                    Text(emoji)
                                        .font(.title3)
                                        .frame(width: 38, height: 38)
                                        .background(
                                            draft.avatarEmoji == emoji ? Color.accentColor.opacity(0.18) : DS.Surface.subtle,
                                            in: Circle()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    HStack(spacing: 10) {
                        ForEach(Self.colorPresets, id: \.self) { hex in
                            Button {
                                draft.accentHex = hex
                            } label: {
                                Circle()
                                    .fill(Color(hex: hex))
                                    .frame(width: 26, height: 26)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(.white, lineWidth: draft.accentHex == hex ? 2.5 : 0)
                                            .padding(2)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("模型与表达温度") {
                    let targets = ProviderConfig.readyTargets(in: providers)
                    Picker("人物使用的模型", selection: $draft.target) {
                        if !targets.contains(where: { $0.id == draft.target.id }) {
                            Text("原模型不可用").tag(draft.target)
                        }
                        ForEach(targets) { target in
                            Text(verbatim: "\(target.providerName) · \(target.modelDisplayName)").tag(target)
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("表达温度")
                            Spacer()
                            Text(String(format: "%.1f", draft.temperature))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $draft.temperature, in: 0.0...1.5, step: 0.1)
                    }
                }

                Section {
                    NavigationLink("人物参考资料") { PersonaEditorView(member: $draft, isProfile: true) }
                }
                if let error { Text(verbatim: error).foregroundStyle(DS.StatusText.error) }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("人物档案")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do { _ = try PersonaLibrary.save(draft, in: context); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }.disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

struct PersonaInvitationView: View {
    let member: GroupMember
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \AssistantPreset.sortOrder) private var presets: [AssistantPreset]
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Button("创建新群") { creating = true }
                ForEach(conversations.filter(\.isGroupMode)) { chat in
                    Button(chat.title) {
                        do {
                            try PersonaLibrary.invite(member, to: chat, in: context)
                            finish(chat)
                        } catch { self.error = error.localizedDescription }
                    }.disabled(chat.groupMembers.count >= 6 || chat.groupMembers.contains { $0.profileID == member.profileID })
                }
                if let error { Text(verbatim: error).foregroundStyle(DS.StatusText.error) }
            }
            .navigationTitle("邀请进群")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .sheet(isPresented: $creating) {
                GroupCreationFlow(providers: providers, presets: presets, invitedProfile: member, onCreated: finish)
            }
        }
    }

    private func finish(_ chat: Conversation) {
        dismiss()
        SystemEntryRouter.shared.conversationID = chat.id
    }
}
