import SwiftUI
import SwiftData
import FuguePersistence

struct PersonaDirectorySection: View {
    let profiles: [PersonaProfile]
    let latestChats: [UUID: Conversation]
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
        FriendsDirectoryFilter.profiles(profiles, matching: searchQuery).sorted {
            (latestChats[$0.id]?.updatedAt ?? .distantPast) > (latestChats[$1.id]?.updatedAt ?? .distantPast)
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
                                if let chat = latestChats[profile.id], !chat.lastMessagePreview.isEmpty {
                                    Text(verbatim: MarkdownPreviewText.strip(chat.lastMessagePreview))
                                        .font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                                } else if let title = member?.title, !title.isEmpty {
                                    Text(verbatim: title).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: profile.name))
                    .accessibilityHint("私聊")
                    if let chat = latestChats[profile.id] {
                        ConversationDateLabel.text(for: chat.updatedAt)
                            .font(.caption).foregroundStyle(DS.Surface.inkSecondary)
                    }
                    Menu {
                        Button("好友记忆") { presentMemory(.persona(profile)) }
                        Button("编辑人物档案") { do { editing = try profile.member() } catch { self.error = error.localizedDescription } }
                        Button("删除人物档案", role: .destructive) { removing = profile }
                    } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                    .accessibilityLabel(Text("\(profile.name) 的人物操作"))
                }
                FriendActionRow { actions(for: profile) }
            }
        }
        .sheet(item: $fallbackMemorySubject) { subject in FriendMemorySheet(subjects: [subject]) }
        .personaProfileLifecycle(editingMember: $editing, removingProfile: $removing, errorMessage: $error)
    }

    @Environment(\.friendChatRoute) private var openFriendConversation

    private func openPrivateChat(_ profile: PersonaProfile) {
        do {
            openFriendConversation(try PersonaLibrary.privateChat(with: profile, in: context))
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
        FriendMemoryButton(
            name: profile.name,
            memoryCount: activeCount,
            onOpenMemory: { presentMemory(subject) }
        )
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
