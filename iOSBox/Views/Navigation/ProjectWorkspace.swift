import SwiftData
import SwiftUI
import FuguePersistence

struct ProjectWorkspace: View {
    let open: (Conversation) -> Void
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var chats: [Conversation]
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false

    var body: some View {
        let groups = ChatProject.groups(in: chats)
        NavigationStack {
            List {
                Section {
                    ForEach(groups) { group in
                        let project = group.project
                        NavigationLink(value: project.id) {
                            VStack(alignment: .leading, spacing: 4) {
                                Label { Text(verbatim: project.name) } icon: { Image(systemName: "folder") }
                                let count = group.members.count
                                Text("\(count) 段对话 · \(project.bookIDs.count) 本资料").font(.caption).foregroundStyle(DS.Surface.inkSecondary)
                            }
                        }
                    }
                    Button { creating = true } label: {
                        Label("新建项目", systemImage: "folder.badge.plus")
                    }.accessibilityIdentifier("project.create")
                } footer: {
                    Text("项目随对话保存和备份。删除最后一段项目对话也会移除项目设置和笔记。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("我的项目")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .navigationDestination(for: UUID.self) { id in
                if let group = groups.first(where: { $0.id == id }) {
                    ProjectDetail(project: group.project, members: group.members, chats: chats, open: open)
                } else { ContentUnavailableView("项目已移除", systemImage: "folder") }
            }
            .navigationDestination(isPresented: $creating) {
                ProjectEditor(original: nil, chats: chats, open: open)
            }
        }
    }
}

struct ProjectScope {
    let requests: Predicate<RequestRecord>
    let notes: Predicate<ReadingAnnotation>
    let bookmarks: Predicate<ChatMessage>
    let books: Predicate<BookVolume>

    init(chatIDs: [UUID], bookIDs: [UUID]) {
        requests = #Predicate { chatIDs.contains($0.conversationID) }
        notes = #Predicate { bookIDs.contains($0.volumeID) }
        books = #Predicate { bookIDs.contains($0.id) }
        bookmarks = #Predicate { $0.isBookmarked && !$0.isContextDivider && ($0.conversation.flatMap { chatIDs.contains($0.id) } ?? false) }
    }
}

private struct ProjectDetail: View {
    let project: ChatProject
    let members: [Conversation]
    let chats: [Conversation]
    let open: (Conversation) -> Void
    @Environment(\.modelContext) private var context
    @Query private var providers: [ProviderConfig]
    @Query private var books: [BookVolume]
    @Query private var requests: [RequestRecord]
    @Query private var notes: [ReadingAnnotation]
    @Query private var bookmarks: [ChatMessage]
    @State private var error: String?
    @State private var editing = false

    init(project: ChatProject, members: [Conversation], chats: [Conversation], open: @escaping (Conversation) -> Void) {
        self.project = project
        self.members = members
        self.chats = chats
        self.open = open
        let scope = ProjectScope(chatIDs: members.map(\.id), bookIDs: project.bookIDs)
        _requests = Query(filter: scope.requests)
        _notes = Query(filter: scope.notes)
        _bookmarks = Query(filter: scope.bookmarks)
        _books = Query(filter: scope.books)
    }

    var body: some View {
        List {
            Section {
                Button(action: startChat) { Label("在项目中新建对话", systemImage: "square.and.pencil") }
                    .accessibilityIdentifier("project.startChat")
                if !project.notes.isEmpty {
                    DisclosureGroup("项目笔记") { Text(verbatim: project.notes).textSelection(.enabled) }
                }
                if !project.bookIDs.isEmpty {
                    DisclosureGroup("参考资料") {
                        ForEach(project.bookIDs, id: \.self) { id in
                            Text(verbatim: books.first(where: { $0.id == id })?.title ?? String(localized: "原始资料不在这台设备", table: "SavedLibrary"))
                        }
                    }
                }
            } footer: {
                Text("项目笔记保存在本机，可从输入栏的「关联资料」选择引用。")
            }
            Section("对话") {
                ForEach(members, id: \.id) { chat in
                    Button { open(chat) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: chat.title).foregroundStyle(.primary)
                            if !chat.lastMessagePreview.isEmpty {
                                Text(verbatim: chat.lastMessagePreview).lineLimit(2).font(.caption).foregroundStyle(DS.Surface.inkSecondary)
                            }
                        }
                    }.accessibilityIdentifier("project.openChat")
                }
                let available = chats.filter { $0.canJoinProject }
                if !available.isEmpty {
                    DisclosureGroup("收录已有对话") {
                        ForEach(available, id: \.id) { chat in
                            Button { include(chat) } label: { Text(verbatim: chat.title) }
                        }
                        Text("保留原有模型、资料和记忆设置。收录后不再自动提取全局个人记忆。")
                            .font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                    }
                }
            }
            highlights
            usage
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle(Text(verbatim: project.name))
        .toolbar {
            Button("项目设置") { editing = true }.accessibilityIdentifier("project.edit")
        }
        .navigationDestination(isPresented: $editing) { ProjectEditor(original: project, chats: chats, open: open) }
        .alert("无法更新项目", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") { error = nil }
        } message: { Text(verbatim: error ?? "") }
    }

    @ViewBuilder private var highlights: some View {
        let stages = members.flatMap { chat in
            (chat.assistanceSettings.stageSummaries ?? []).filter { !$0.notes.text.isEmpty }.map { (chat, $0) }
        }
        if !bookmarks.isEmpty || !notes.isEmpty || !stages.isEmpty {
            Section("项目资料") {
                ForEach(stages, id: \.1.id) { chat, stage in
                    DisclosureGroup("阶段总结") {
                        Text(verbatim: stage.notes.text).textSelection(.enabled)
                        Button("打开对话") { open(chat) }
                    }
                }
                ForEach(bookmarks, id: \.id) { message in
                    Button { if let chat = message.conversation { open(chat) } } label: {
                        Label { Text(verbatim: message.content).lineLimit(3) } icon: { Image(systemName: "bookmark") }
                    }
                }
                ForEach(notes, id: \.id) { note in
                    NavigationLink { SourceReader(source: note.snapshot.citation) } label: {
                        Label { Text(verbatim: note.snapshot.excerpt).lineLimit(3) } icon: { Image(systemName: "book") }
                    }
                }
            }
        }
    }

    private var usage: some View {
        let models = requests.filter { $0.kind != .webSearch }
        return Section {
            LabeledContent("累计发起请求数", value: requests.count.formatted())
            if !models.isEmpty {
                LabeledContent("费用估算", value: RequestLedger.costOverviewText(
                    totals: RequestLedger.costs(models), modelRecords: models, requestCount: requests.count))
            }
        }
    }

    private func startChat() {
        do {
            if let chat = try project.save(replacing: project, in: chats, context: context,
                                           providers: providers, books: books, startChat: true) { open(chat) }
        } catch { self.error = error.localizedDescription }
    }

    private func include(_ chat: Conversation) {
        do {
            guard chat.modelContext === context, chat.canJoinProject,
                  ChatProject.profiles(in: chats).first(where: { $0.id == project.id }) == project,
                  PersistenceController.canCommitUserData(in: context) else { throw ChatMaterial.Failure.changed }
            if context.hasChanges { try context.save() }
            let before = chat.assistanceSettingsData
            chat.assistanceSettings.project = project
            do { try context.save() }
            catch { chat.assistanceSettingsData = before; throw error }
            CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
        } catch { self.error = error.localizedDescription }
    }
}

private struct ProjectEditor: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \BookVolume.title) private var books: [BookVolume]
    @State private var project: ChatProject
    @State private var error: String?
    @State private var original: ChatProject?
    let chats: [Conversation]
    let open: (Conversation) -> Void

    init(original: ChatProject?, chats: [Conversation], open: @escaping (Conversation) -> Void) {
        self.chats = chats
        self.open = open
        _original = State(initialValue: original)
        _project = State(initialValue: original ?? ChatProject())
    }

    var body: some View {
        Form {
            Section {
                TextField("项目名称", text: $project.name).accessibilityIdentifier("project.name")
                TextField("项目笔记", text: $project.notes, axis: .vertical).lineLimit(3...9)
                    .accessibilityIdentifier("project.notes")
            } footer: {
                Text("名称最多 80 字，笔记最多 8,000 字。笔记需要手动引用。")
            }
            Section {
                let choices = TaskModel.options(providers)
                Picker("默认模型", selection: $project.defaultModelID) {
                    Text("沿用应用设置").tag("")
                    if !project.defaultModelID.isEmpty && !choices.contains(where: { $0.id == project.defaultModelID }) {
                        Text("模型不可用").tag(project.defaultModelID)
                    }
                    ForEach(choices) { choice in Text(verbatim: choice.recipient).tag(choice.id) }
                }
                TextField("系统提示词", text: $project.instruction, axis: .vertical).lineLimit(2...8)
            } header: {
                Text("新对话默认设置")
            } footer: {
                Text("提示词最多 4,000 字。新对话默认关闭个人记忆。修改默认设置只影响此后创建的对话。")
            }
            Section("参考资料（最多 12 本）") {
                ForEach(project.bookIDs.filter { id in !books.contains { $0.id == id } }, id: \.self) { id in
                    Button("移除不可用的资料") { project.bookIDs.removeAll { $0 == id } }
                }
                ForEach(books, id: \.id) { book in
                    let selected = project.bookIDs.contains(book.id)
                    Toggle(book.title, isOn: Binding(get: { selected }, set: { enabled in
                        if enabled { project.bookIDs.append(book.id) }
                        else { project.bookIDs.removeAll { $0 == book.id } }
                    })).disabled(!selected && project.bookIDs.count >= 12)
                }
            }
            if let error { Text(verbatim: error).foregroundStyle(DS.StatusText.error) }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle(original == nil ? String(localized: "新建项目") : String(localized: "项目设置"))
        .toolbar {
            Button("保存") {
                do {
                    let created = try project.save(replacing: original, in: chats, context: context,
                                                   providers: providers, books: books, startChat: original == nil)
                    if let created { open(created) } else { dismiss() }
                } catch { self.error = error.localizedDescription }
            }
            .disabled(!project.isValid)
            .accessibilityIdentifier("project.save")
        }
    }
}
