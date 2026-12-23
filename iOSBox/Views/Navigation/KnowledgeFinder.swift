import SwiftUI
import SwiftData
import FuguePersistence

struct CollectActions: View {
    let text: String
    @Environment(\.modelContext) private var context
    @Query private var chats: [Conversation]
    @Query(filter: #Predicate<WorkspaceRecord> { $0.kind == "project" }) private var stored: [WorkspaceRecord]
    @State private var notice: String?
    @State private var destination: Target?

    private enum Target: Identifiable {
        case project(ChatProject), goal(Conversation, StudyCheckpoint)
        var id: UUID {
            switch self {
            case .project(let item): item.id
            case .goal(let chat, _): chat.id
            }
        }
    }

    var body: some View {
        let projects = ChatProject.groups(in: chats, stored: stored)
        let goals = chats.filter {
            $0.modeRaw == "study" && !$0.isDeleted && $0.assistanceSettings.studyCheckpoint?.activity == .active
        }
        Menu("加入项目笔记") {
            ForEach(projects) { group in
                Button { destination = .project(group.project) } label: { Text(verbatim: group.project.name) }
            }
        }
        .disabled(projects.isEmpty)
        .alert("保存", isPresented: Binding(get: { destination != nil }, set: { if !$0 { destination = nil } }), presenting: destination) { target in
            Button("保存") { append(to: target) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text(verbatim: text) }
        Menu("加入已有学习目标") {
            ForEach(goals) { chat in
                if let item = chat.assistanceSettings.studyCheckpoint {
                    Button { destination = .goal(chat, item) } label: { Text(verbatim: item.goal) }
                }
            }
        }
        .disabled(goals.isEmpty)
        .alert("保存", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) { Button("好") {} }
            message: { Text(verbatim: notice ?? "") }
        if projects.isEmpty && goals.isEmpty {
            Text("暂无可加入的项目或学习目标。请先在资料库中创建项目或开始学习。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func append(to target: Target) {
        do {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ChatMaterial.Failure.changed }
            switch target {
            case .project(let old):
                var updated = old
                updated.notes = [old.notes, text].filter { !$0.isEmpty }.joined(separator: "\n\n")
                guard updated.notes.count <= 8000 else { throw ModelTaskError.invalid(String(localized: "项目笔记最多 8000 字。")) }
                _ = try updated.save(replacing: old, in: chats, context: context, providers: [], books: [], startChat: false)
            case .goal(let chat, let old):
                var updated = old
                updated.material = [old.material ?? "", text].filter { !$0.isEmpty }.joined(separator: "\n\n")
                guard !updated.isTooLong else { throw ModelTaskError.invalid(String(localized: "每项最多可写 2,000 个字符。")) }
                try updated.save(to: chat, replacing: old, in: context)
            }
            notice = String(localized: "已保存")
        } catch { notice = error.localizedDescription }
    }
}

struct SavedKnowledgeQuery: Codable, Equatable {
    var query: String
    var project: UUID?
    var scope = 0
    var days = 0
    var model = ""
    var fileType = ""
    var broaden = false
    var collapse = false

    static func read(_ data: Data) -> Self {
        (try? JSONDecoder().decode(Self.self, from: data)) ?? Self(query: String(decoding: data, as: UTF8.self))
    }

    static func matchesFile(_ name: String, filter: String) -> Bool {
        let suffix = filter.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return suffix.isEmpty || (name as NSString).pathExtension.caseInsensitiveCompare(suffix) == .orderedSame
    }

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

struct KnowledgeFinder: View {
    var projectID: UUID?
    let onMessage: (ConversationMessageRoute) -> Void
    let open: (Conversation) -> Void
    @State private var query = ""

    var body: some View {
        KnowledgeFinderList(projectID: projectID, onMessage: onMessage, open: open, query: $query) {
            EmptyView()
        }
        .navigationTitle("跨资料搜索")
        .searchable(text: $query)
    }
}

/// The project and library use one search pipeline. The library owns its text
/// field so readers can switch scopes without retyping their query.
struct KnowledgeFinderList<Header: View>: View {
    var projectID: UUID?
    let onMessage: (ConversationMessageRoute) -> Void
    let open: (Conversation) -> Void
    var onBookHit: ((BookSearchHit) -> Void)?
    @Binding var query: String
    @ViewBuilder var header: () -> Header

    @Environment(\.modelContext) private var context
    @Environment(\.dynamicTypeSize) private var typeSize
    @Query(filter: #Predicate<WorkspaceRecord> { $0.kind == "search" }) private var store: [WorkspaceRecord]
    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var chats: [Conversation]
    @State private var detailIDs: Set<UUID> = []
    @State private var titles: [BookSearchHit] = []
    @State private var showSelection = false
    @State private var pendingProject: ChatProject?
    @State private var broaden = false
    @State private var refreshID: UUID?
    @State private var refreshDelay: Duration = .zero
    @State private var searchID = UUID()
    @State private var filter = 0
    @State private var days = 0
    @State private var model = ""
    @State private var fileType = ""
    @State private var collapse = false
    @State private var editing: WorkDocument?
    @State private var results: [KnowledgeMatch] = []
    @State private var selected: [KnowledgeMatch] = []
    @State private var selectionChanged = false
    @State private var report: WorkDocument?
    @State private var error: String?
    @State private var loading = false
    private var browsingSaved: Bool {
        filter == 3 && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var visible: [KnowledgeMatch] {
        let cutoff = Date.now.addingTimeInterval(-Double(days) * 86400)
        let filtered = results.filter { row in
            guard filter == 0 || filter == row.kind,
                  model.isEmpty || row.model.localizedStandardContains(model),
                  days == 0 || (row.date ?? .distantPast) >= cutoff,
                  fileType.isEmpty || row.fileNames.contains(where: { SavedKnowledgeQuery.matchesFile($0, filter: fileType) })
            else { return false }
            return true
        }
        return collapse ? KnowledgeMatch.unique(filtered, collapse: true) : filtered
    }

    private var conversationMatches: [Conversation] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, filter == 0 || filter == 1, model.isEmpty, fileType.isEmpty else { return [] }
        let previews = ChatDraftStore.shared.previews
        return chats.filter { chat in
            guard !chat.isDeleted, projectID == nil || chat.assistanceSettings.project?.id == projectID,
                  days == 0 || chat.updatedAt >= Date.now.addingTimeInterval(-Double(days) * 86400) else { return false }
            return detailIDs.contains(chat.id) || previews[chat.id]?.matches(key, in: chat) == true
        }
    }

    private var bookTitles: [BookSearchHit] {
        guard filter == 0 || filter == 2, model.isEmpty, fileType.isEmpty, days == 0 else { return [] }
        return titles
    }

    var body: some View {
        let displayed = visible
        let details = conversationMatches
        List {
            header()
            KnowledgeScopePicker(filter: $filter)
            DisclosureGroup("筛选") {
                Toggle("关键词联想与本机语义检索", isOn: $broaden)
                if broaden { Text("按关键词扩展匹配，并在最近 12 本资料中按意思检索。").font(.footnote) }
                Picker("时间", selection: $days) {
                    Text("全部").tag(0); Text("7 天").tag(7); Text("30 天").tag(30)
                }
                TextField("模型", text: $model)
                TextField("附件扩展名，如 PDF", text: $fileType).textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("折叠相同摘录", isOn: $collapse)
                if !query.isEmpty {
                    Button("保存搜索") {
                        do { try WorkspaceRecord.commit(in: context) {
                            let item = SavedKnowledgeQuery(query: query, project: projectID, scope: filter, days: days,
                                                           model: model, fileType: fileType, broaden: broaden, collapse: collapse)
                            guard !store.contains(where: { $0.kind == "search" && SavedKnowledgeQuery.read($0.data) == item }) else { return }
                            context.insert(WorkspaceRecord(kind: .search, data: try JSONEncoder().encode(item)))
                        } } catch { self.error = error.localizedDescription }
                    }
                }
            }
            .accessibilityIdentifier("library.find")
            if loading { ProgressView() }
            if let error { Text(error).foregroundStyle(DS.StatusText.error) }
            if browsingSaved {
                if displayed.isEmpty && !loading && error == nil { Text("没有可显示的已保存资料") }
            } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if projectID == nil {
                    NavigationLink { DraftCollection(open: open) } label: { Label("剪藏与草稿", systemImage: "tray") }
                }
                NavigationLink {
                    SourceRelationships(projectID: projectID, onMessage: onMessage, open: open)
                } label: { Label("引用关系", systemImage: "point.3.connected.trianglepath.dotted") }
                ForEach(store.filter { $0.kind == "search" && SavedKnowledgeQuery.read($0.data).project == projectID }) { entry in
                    let value = SavedKnowledgeQuery.read(entry.data)
                    Button {
                        filter = value.scope
                        days = value.days
                        model = value.model
                        fileType = value.fileType
                        broaden = value.broaden
                        collapse = value.collapse
                        query = value.query
                    } label: { Text(verbatim: value.query) }
                        .swipeActions { Button("删除", role: .destructive) {
                            do { try WorkspaceRecord.commit(in: context) { context.delete(entry) } }
                            catch { self.error = error.localizedDescription }
                        } }
                }
            } else if displayed.isEmpty && details.isEmpty && bookTitles.isEmpty && !loading {
                Text("没有相关资料")
            }
            ForEach(details) { chat in
                let draft = ChatDraftStore.shared.previews[chat.id]
                HStack {
                    Text(verbatim: draft?.heading(for: chat) ?? chat.title).font(.headline).lineLimit(2)
                    Spacer()
                    Button("打开对话") { open(chat) }
                }.accessibilityElement(children: .contain)
            }
            ForEach(bookTitles) { hit in
                if let onBookHit {
                    Button { onBookHit(hit) } label: {
                        Label { Text(verbatim: hit.bookTitle + " · " + hit.sectionTitle) } icon: { Image(systemName: "book") }
                    }
                } else {
                    NavigationLink {
                        BookSearchHitReader(hit: hit) { citation, existing in
                            if let existing {
                                guard !existing.isDeleted, !existing.isGroupMode else { throw ChatMaterial.Failure.changed }
                                try ChatDraftStore.shared.state(for: existing.id).addReadingCitation(citation)
                                open(existing)
                            } else {
                                let part = ChatMaterial(text: citation.quotedText, origin: .book(citation))
                                open(try SavedLibraryDraft.create(materials: [part], in: context))
                            }
                        }
                    } label: { Text(verbatim: hit.bookTitle + " · " + hit.sectionTitle) }
                }
            }
            ForEach(displayed) { result in row(result) }
        }
        .accessibilityIdentifier(projectID == nil ? "library.saved.list" : "project.search.list")
        .onChange(of: query) { searchID = UUID() }
        .onChange(of: browsingSaved) { searchID = UUID() }
        .onChange(of: broaden) { searchID = UUID() }
        .onChange(of: projectID) { selected = []; searchID = UUID() }
        .onReceive(NotificationCenter.default.modelSaves(in: context.container)) { event in
            guard event.affectsModels(["Conversation", "ChatMessage", "ReadingAnnotation", "WorkspaceRecord", "BookVolume"]),
                  !selected.isEmpty || browsingSaved || !query.isEmpty else { return }
            // Coalesce streaming checkpoints. Changes to books and selections need quicker feedback.
            let checkpoint = !event.identifiers.isEmpty && event.identifiers.allSatisfy {
                $0.entityName == "Conversation" || $0.entityName == "ChatMessage"
            }
            let delay: Duration = checkpoint && selected.isEmpty ? .seconds(5) : .milliseconds(250)
            if refreshID == nil || delay <= refreshDelay {
                refreshDelay = delay
                refreshID = UUID()
            }
        }
        .task(id: refreshID) {
            guard refreshID != nil else { return }
            do { try await Task.sleep(for: refreshDelay) } catch { return }
            guard !Task.isCancelled else { return }
            if !selected.isEmpty { _ = revalidate() }
            if browsingSaved || !query.isEmpty { searchID = UUID() }
            refreshID = nil
        }
        .alert("已移除变更或失效的资料，其余选择已保留。", isPresented: $selectionChanged) { Button("好") {} }
        .task { await ChatDraftStore.shared.loadInboxPreviews() }
        .task(id: searchID) { await search() }
        .safeAreaInset(edge: .bottom) {
            if !selected.isEmpty { selectionBar }
        }
        .sheet(isPresented: $showSelection) { KnowledgeSelectionReview(items: $selected) }
        .confirmationDialog("在当前项目提问", isPresented: Binding(
            get: { pendingProject != nil }, set: { if !$0 { pendingProject = nil } }
        ), presenting: pendingProject) { project in
            Button("创建项目草稿") { compose(project: project) }
            Button("取消", role: .cancel) {}
        } message: { project in
            Text("使用「\(project.name)」的默认模型、提示词和参考资料。仅创建草稿，不会自动发送。")
        }
        .sheet(item: $editing) { WorkDocumentEditor(seed: $0, existing: true) }
        .sheet(item: $report) { WorkDocumentEditor(seed: $0) }
    }

    private var selectionBar: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: DS.Spacing.xs))
            : AnyLayout(HStackLayout(spacing: DS.Spacing.sm))
        return layout {
            HStack {
                Button { showSelection = true } label: {
                    Text("已选 \(selected.count) 项")
                        .frame(minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("library.find.selected")
                Spacer(minLength: DS.Spacing.xs)
                Menu {
                    Button("成果文档") {
                        guard revalidate() else { return }
                        report = WorkDocument(title: query.isEmpty ? (selected.first?.title ?? "") : query,
                                              body: selected.map(\.item.text).joined(separator: "\n\n"), projectID: projectID)
                    }
                    if projectID != nil {
                        Button("在普通对话中提问") { compose(project: nil) }
                            .accessibilityIdentifier("library.find.neutral")
                    }
                    Button("清空选择", role: .destructive) { selected = [] }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel("更多操作").accessibilityIdentifier("library.find.more")
            }
            Group {
                if let projectID {
                    Button("在当前项目提问") {
                        do {
                            guard revalidate() else { return }
                            guard let project = try ChatProject.current(id: projectID, in: context) else { throw ChatMaterial.Failure.changed }
                            guard project.allowsNewChat else {
                                throw ModelTaskError.invalid(String(localized: "项目已暂停或归档，请先在项目设置中恢复。"))
                            }
                            pendingProject = project
                        } catch { self.error = error.localizedDescription }
                    }
                    .accessibilityIdentifier("library.find.project")
                } else {
                    Button("组合提问") { compose(project: nil) }
                        .accessibilityIdentifier("library.find.compose")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .layoutPriority(1)
        }
        .padding(.horizontal)
        .padding(.vertical, DS.Spacing.xs)
        .background(.bar)
    }

    private func compose(project: ChatProject?) {
        guard revalidate(), !selected.isEmpty else { return }
        do {
            open(try SavedLibraryDraft.create(materials: selected.map(\.item), in: context, project: project))
        } catch { self.error = error.localizedDescription }
    }

    private func revalidate() -> Bool {
        do {
            let valid = try KnowledgeMatch.validSelections(selected, projectID: projectID, in: context)
            guard valid.count != selected.count else { return true }
            selected = valid
            showSelection = false
            pendingProject = nil
            selectionChanged = true
        } catch { self.error = error.localizedDescription }
        return false
    }

    private func row(_ match: KnowledgeMatch) -> some View {
        VStack(alignment: .leading) {
            let index = selected.firstIndex { $0.id == match.id }
            HStack(spacing: DS.Spacing.sm) {
                if match.isFileMatchOnly {
                    Image(systemName: "paperclip").accessibilityLabel("附件")
                } else {
                    Button {
                        if index != nil { selected.removeAll { $0.id == match.id } }
                        else if selected.count < ChatMaterial.maximum { selected.append(match); _ = revalidate() }
                        else { error = ChatMaterial.Failure.limit.localizedDescription }
                    } label: {
                        Image(systemName: index.map { "\($0 + 1).circle.fill" } ?? "circle")
                            .font(.title3)
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("library.find.select")
                    .accessibilityLabel(index != nil ? Text("取消选择") : Text("选择资料"))
                    .accessibilityValue(Text(verbatim: match.title))
                    .accessibilityAddTraits(index != nil ? .isSelected : [])
                }
                if let hit = match.bookHit, let onBookHit {
                    Button { onBookHit(hit) } label: {
                        Text(verbatim: match.title).frame(minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    }.accessibilityIdentifier("library.find.book")
                } else {
                    Text(verbatim: match.title).font(.headline)
                }
            }
            if match.isFileMatchOnly {
                Text(verbatim: match.fileNames.joined(separator: " · ")).lineLimit(2).font(.callout)
                if case .saved = match.id { Text("这条收藏只有附件，请查看出处。").font(.footnote) }
            } else {
                Text(verbatim: match.previewText).lineLimit(5).font(.callout).textSelection(.enabled)
            }
            switch match.item.origin {
            case .book(let source):
                if match.bookHit == nil || onBookHit == nil {
                    NavigationLink("回到原文") { SourceReader(source: source) }
                        .accessibilityIdentifier(match.kind == 3 ? "library.saved.source" : "library.find.source")
                }
            case .message(let chat, let message):
                Button("打开对话") {
                    if let source = try? context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == chat })).first,
                       !source.isDeleted, projectID == nil || source.assistanceSettings.project?.id == projectID {
                        onMessage(.init(conversation: source, messageID: message))
                    } else { error = ChatMaterial.Failure.changed.localizedDescription }
                }
                .accessibilityIdentifier(match.kind == 3 ? "library.saved.source" : "library.find.source")
                .accessibilityLabel(match.kind == 1 || match.kind == 7
                                    ? Text("打开对话 · \(String(match.item.text.prefix(120)))") : Text("打开对话"))
            case nil:
                if case .document(let id) = match.id {
                    Button("成果文档") {
                        do {
                            guard let record = try WorkspaceRecord.find(id, in: context), record.kind == "document",
                                  let doc = try? JSONDecoder().decode(WorkDocument.self, from: record.data),
                                  doc.id == id, projectID == nil || doc.projectID == projectID else {
                                throw ChatMaterial.Failure.changed
                            }
                            editing = doc
                        } catch { self.error = error.localizedDescription }
                    }
                }
            }
        }.buttonStyle(.borderless)
    }

    private func search() async {
        results = []
        titles = []
        detailIDs = []
        error = nil
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let browse = browsingSaved
        loading = !keyword.isEmpty || browse
        guard loading else { return }
        defer { if !Task.isCancelled { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(220))
            let terms = broaden ? RelatedMaterials.terms(keyword) : []
            let container = context.container
            let scope = try await KnowledgeSearchProjection.load(in: container, projectID: projectID, keyword: keyword,
                                                                  related: terms, browseSaved: browse)
            try Task.checkCancellation()
            if browse {
                guard !AppLockController.shared.effectiveIsLocked() else { return }
                results = KnowledgeMatch.unique(scope.local)
                return
            }
            let engine = SearchRuntime.shared.historySearch
            var found = try await engine.searchAll(for: scope.request(keyword), in: container)
            for term in terms.prefix(3) where term != keyword {
                try Task.checkCancellation()
                let more = try await engine.searchAll(for: scope.request(term), in: container)
                found.conversations.append(contentsOf: more.conversations)
                found.books.append(contentsOf: more.books)
            }
            try Task.checkCancellation()
            let eligible = books.filter { scope.bookIDs?.contains($0.id) != false }
            let volumes = Dictionary(uniqueKeysWithValues: eligible.map { ($0.id, $0) })
            var matches: [KnowledgeMatch] = []
            if broaden {
                let docs = KnowledgeRuntime.snapshots(for: eligible.prefix(PresetKnowledgeStore.maximumBoundVolumes).map(\.id), in: context)
                do {
                    let related = try await KnowledgeRuntime.shared.retrieve(from: docs, query: keyword, maxPassages: 12, semantic: true)
                    try Task.checkCancellation()
                    for passage in related.passages where volumes[passage.volumeID] != nil {
                        matches.append(.book(ReadingCitation(passage), date: volumes[passage.volumeID]?.importedAt, volume: volumes[passage.volumeID]))
                    }
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
            try Task.checkCancellation()
            for hit in found.books where volumes[hit.volumeID] != nil {
                if let citation = hit.citation { matches.append(.book(citation, date: volumes[hit.volumeID]?.importedAt, hit: hit, volume: volumes[hit.volumeID])) }
            }
            matches.append(contentsOf: scope.local)
            matches += try await scope.messages(found.conversations, in: container)
            try Task.checkCancellation()
            guard !AppLockController.shared.effectiveIsLocked() else { return }
            detailIDs = Set(found.conversations.filter { $0.matchesDetails && scope.conversationIDs?.contains($0.id) != false }.map(\.id))
            var seen = Set<String>()
            titles = found.books.filter { $0.citation == nil && volumes[$0.volumeID] != nil && seen.insert($0.id).inserted }
            results = KnowledgeMatch.unique(matches)
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}
