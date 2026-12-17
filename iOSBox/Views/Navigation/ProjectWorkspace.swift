import SwiftData
import SwiftUI
import FuguePersistence
import FugueExtensionShared

struct ProjectWorkspace: View {
    let openMessage: (ConversationMessageRoute) -> Void
    let open: (Conversation) -> Void
    @Query(filter: #Predicate<WorkspaceRecord> { $0.kind == "project" }) private var stored: [WorkspaceRecord]
    @State private var showArchived = false
    @Environment(\.modelContext) private var context
    @State private var removal: ChatProject?
    @State private var error: String?
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var chats: [Conversation]
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false

    var body: some View {
        let groups = ChatProject.groups(in: chats, stored: stored)
        NavigationStack {
            List {
                Section {
                    if groups.contains(where: { $0.project.archived == true }) {
                        Toggle("显示已归档项目", isOn: $showArchived)
                    }
                    ForEach(groups.filter { showArchived || $0.project.archived != true }) { group in
                        let project = group.project
                        NavigationLink(value: project.id) {
                            VStack(alignment: .leading, spacing: 4) {
                                Label { Text(verbatim: project.name) } icon: { Image(systemName: "folder") }
                                if project.archived == true { Text("已归档").font(.caption) }
                                else if project.paused == true { Text("已暂停").font(.caption) }
                                let count = group.members.count
                                Text("\(count) 段对话 · \(project.bookIDs.count) 本资料").font(.caption).foregroundStyle(DS.Surface.inkSecondary)
                            }
                        }
                        .swipeActions {
                            if group.members.isEmpty {
                                Button("删除", role: .destructive) { removal = project }
                            }
                        }
                    }
                    Button { creating = true } label: {
                        Label("新建项目", systemImage: "folder.badge.plus")
                    }.accessibilityIdentifier("project.create")
                } footer: {
                    Text("项目设置随对话备份。在此保存后，本机还会独立保留项目，空项目不参与同步。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("我的项目")
            .confirmationDialog("删除空项目和项目笔记？", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal) { project in
                Button("删除", role: .destructive) {
                    do {
                        guard let record = try WorkspaceRecord.find(project.id, in: context),
                              record.project == project, !chats.contains(where: { $0.assistanceSettings.project?.id == project.id }) else {
                            throw ChatMaterial.Failure.changed
                        }
                        try WorkspaceRecord.commit(in: context) { context.delete(record) }
                    } catch { self.error = error.localizedDescription }
                }
            }
            .alert("无法更新项目", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("好") { error = nil }
            } message: { Text(verbatim: error ?? "") }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .navigationDestination(for: UUID.self) { id in
                if let group = groups.first(where: { $0.id == id }) {
                    ProjectDetail(project: group.project, members: group.members, chats: chats, openMessage: openMessage, open: open)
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
    @State private var document: WorkDocument?
    @State private var taskTitle = ""
    @State private var due = Date()
    @State private var dated = false
    @State private var reminderTask: ProjectTask?
    @State private var receipt = false
    @Query(filter: #Predicate<WorkspaceRecord> { $0.kind == "project" }) private var stored: [WorkspaceRecord]
    let openMessage: (ConversationMessageRoute) -> Void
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

    init(project: ChatProject, members: [Conversation], chats: [Conversation], openMessage: @escaping (ConversationMessageRoute) -> Void, open: @escaping (Conversation) -> Void) {
        self.project = project
        self.members = members
        self.openMessage = openMessage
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
                    .disabled(project.paused == true || project.archived == true)
                NavigationLink {
                    KnowledgeFinder(projectID: project.id, onMessage: openMessage, open: open)
                } label: { Label("项目内搜索", systemImage: "magnifyingglass") }
                Button("整理项目报告") { document = WorkDocument(title: project.name, body: report, projectID: project.id) }
                NavigationLink("成果文档") { WorkDocumentShelf(projectID: project.id) }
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
                    .contextMenu {
                        ForEach(ChatProject.groups(in: chats, stored: stored).filter { $0.id != project.id }) { target in
                            Button { move(chat, to: target.project) } label: {
                                Label { Text(verbatim: target.project.name) } icon: { Image(systemName: "folder") }
                            }
                        }
                    }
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
            overview
            highlights
            usage
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle(Text(verbatim: project.name))
        .sheet(item: $document) { WorkDocumentEditor(seed: $0) }
        .alert("已存入提醒事项", isPresented: $receipt) { Button("好") {} }
        .confirmationDialog("存入提醒事项", isPresented: Binding(get: { reminderTask != nil }, set: { if !$0 { reminderTask = nil } }), presenting: reminderTask) { item in
            Button("存入提醒事项") { saveReminder(item) }
        } message: { item in Text(verbatim: item.title) }
        .toolbar {
            Button("项目设置") { editing = true }.accessibilityIdentifier("project.edit")
        }
        .navigationDestination(isPresented: $editing) { ProjectEditor(original: project, chats: chats, open: open) }
        .alert("无法更新项目", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") { error = nil }
        } message: { Text(verbatim: error ?? "") }
    }

    private var summaries: [ConversationStage] {
        members.flatMap { $0.assistanceSettings.stageSummaries ?? [] }
            .filter { !$0.notes.text.isEmpty }.sorted { $0.editedAt > $1.editedAt }
    }

    private var report: String {
        let sections = [project.name, project.notes] + summaries.map(\.notes.text)
            + (project.tasks ?? []).map { ($0.completed ? "- [x] " : "- [ ] ") + $0.title }
            + notes.map { "《\($0.bookTitle)》 \($0.chapterTitle)\n\($0.excerpt)\n\($0.note)" }
            + bookmarks.map { ($0.conversation?.title ?? "") + "\n" + ($0.assistanceMetadata.bookmarkedText ?? $0.content) }
        return sections.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    @ViewBuilder private var overview: some View {
        let stages = summaries
        Section("项目概览") {
            if let latest = stages.first { Text(verbatim: latest.notes.text).textSelection(.enabled) }
            DisclosureGroup("待解决") {
                ForEach(stages.filter { !$0.notes.openQuestions.isEmpty }) { stage in
                    Text(verbatim: stage.notes.openQuestions)
                }
            }
            DisclosureGroup("下一步") {
                ForEach(stages.filter { !$0.notes.nextSteps.isEmpty }) { stage in
                    Button { taskTitle = stage.notes.nextSteps } label: { Text(verbatim: stage.notes.nextSteps) }
                }
            }
            ForEach(project.tasks ?? []) { item in
                Button {
                    var next = project
                    if let index = next.tasks?.firstIndex(where: { $0.id == item.id }) {
                        next.tasks?[index].completed.toggle()
                        persist(next)
                    }
                } label: {
                    Label {
                        Text(verbatim: item.title).strikethrough(item.completed)
                        if let due = item.due { Text(due, style: .date).font(.caption) }
                    } icon: { Image(systemName: item.completed ? "checkmark.circle.fill" : "circle") }
                }.contextMenu {
                    if !members.isEmpty && !item.completed {
                        Button("存入提醒事项") { reminderTask = item }
                    }
                }.swipeActions {
                    Button("删除", role: .destructive) {
                        var next = project
                        next.tasks?.removeAll { $0.id == item.id }
                        persist(next)
                    }
                }
            }
            TextField("手动添加待办", text: $taskTitle, axis: .vertical)
            Toggle("设置截止日期", isOn: $dated)
            if dated { DatePicker("截止日期", selection: $due, displayedComponents: .date) }
            Button("添加待办") {
                var next = project
                next.tasks = (next.tasks ?? []) + [ProjectTask(title: taskTitle, due: dated ? due : nil)]
                persist(next)
                if error == nil { taskTitle = ""; dated = false }
            }.disabled(taskTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || taskTitle.count > 500)
        }
    }

    private func saveReminder(_ item: ProjectTask) {
        guard let source = members.min(by: { $0.id.uuidString < $1.id.uuidString }),
              let url = URL(string: "iosbox://conversation/" + source.id.uuidString) else { return }
        let reminder = MeetingActionItem(id: item.id.uuidString, title: item.title, due: item.due, selected: true)
        Task {
            do {
                try await MeetingReminderStore.shared.save([reminder], source: url) {
                    !source.isDeleted && source.assistanceSettings.project?.tasks?.contains(item) == true
                }
                receipt = true
            } catch { self.error = error.localizedDescription }
        }
    }

    private func persist(_ next: ChatProject) {
        do { _ = try next.save(replacing: project, in: chats, context: context, providers: providers, books: books, startChat: false) }
        catch { self.error = error.localizedDescription }
    }

    private func move(_ chat: Conversation, to target: ChatProject) {
        do {
            let groups = ChatProject.groups(in: chats, stored: stored)
            guard groups.contains(where: { $0.project == target }),
                  groups.contains(where: { $0.project == project && $0.members.contains { $0.id == chat.id } }) else {
                throw ChatMaterial.Failure.changed
            }
            try WorkspaceRecord.commit(in: context) {
                if try WorkspaceRecord.find(project.id, in: context) == nil {
                    context.insert(WorkspaceRecord(id: project.id, kind: .project, data: try JSONEncoder().encode(project)))
                }
                if chat.folderTag == project.name { chat.setFolderTag(target.name) }
                chat.assistanceSettings.project = target
                chat.updatedAt = .now
            }
            CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
        } catch { self.error = error.localizedDescription }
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
                    Button { if let chat = message.conversation { openMessage(.init(conversation: chat, messageID: message.id)) } } label: {
                        Label { Text(verbatim: message.assistanceMetadata.bookmarkedText ?? message.content).lineLimit(3) } icon: { Image(systemName: "bookmark") }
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
                  ChatProject.groups(in: chats, stored: stored).first(where: { $0.id == project.id })?.project == project,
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
                Toggle("已暂停", isOn: Binding(get: { project.paused == true }, set: { project.paused = $0 }))
                Toggle("已归档", isOn: Binding(get: { project.archived == true }, set: { project.archived = $0 }))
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
            Section("项目预算") {
                Picker("预算币种", selection: Binding(get: { project.currency ?? "CNY" }, set: { project.currency = $0 })) {
                    ForEach(RequestRecord.currencies, id: \.self) { Text($0) }
                }
                TextField("累计预算（可选）", value: $project.spendingLimit, format: .number).keyboardType(.decimalPad)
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
