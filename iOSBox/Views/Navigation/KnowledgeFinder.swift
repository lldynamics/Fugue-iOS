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
        Menu("加入项目笔记") {
            ForEach(ChatProject.groups(in: chats, stored: stored)) { group in
                Button { destination = .project(group.project) } label: { Text(verbatim: group.project.name) }
            }
        }
        .alert("保存", isPresented: Binding(get: { destination != nil }, set: { if !$0 { destination = nil } }), presenting: destination) { target in
            Button("保存") { append(to: target) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text(verbatim: text) }
        Menu("加入已有学习目标") {
            ForEach(chats.filter { $0.modeRaw == "study" && !$0.isDeleted }) { chat in
                if let item = chat.assistanceSettings.studyCheckpoint, item.activity == .active {
                    Button { destination = .goal(chat, item) } label: { Text(verbatim: item.goal) }
                }
            }
        }
        .alert("保存", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) { Button("好") {} }
            message: { Text(verbatim: notice ?? "") }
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
    @Query(filter: #Predicate<WorkspaceRecord> { $0.kind == "search" }) private var store: [WorkspaceRecord]
    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @State private var broaden = false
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

    var body: some View {
        let displayed = visible
        List {
            header()
            DisclosureGroup("筛选") {
                Toggle("关键词联想与本机语义检索", isOn: $broaden)
                if broaden { Text("按关键词扩展匹配，并在最近 12 本资料中按意思检索。").font(.footnote) }
                Picker("搜索范围", selection: $filter) {
                    Text("全部").tag(0); Text("对话").tag(1); Text("书架").tag(2)
                    Text("已保存").tag(3); Text("项目笔记").tag(4); Text("阶段总结").tag(5)
                    Text("成果文档").tag(6); Text("实时通话").tag(7)
                }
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
            if query.isEmpty {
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
            } else if displayed.isEmpty && !loading {
                Text("没有相关资料")
            }
            ForEach(displayed) { result in row(result) }
        }
        .onChange(of: query) { searchID = UUID() }
        .onChange(of: broaden) { searchID = UUID() }
        .onChange(of: projectID) { selected = []; searchID = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave).receive(on: RunLoop.main)) { event in
            if event.affectsModels(["Conversation", "ChatMessage", "ReadingAnnotation", "WorkspaceRecord", "BookVolume"], in: context.container) {
                // A selected excerpt can disappear or change while keeping the same ID.
                if !selected.isEmpty {
                    selected = []
                    selectionChanged = true
                }
                searchID = UUID()
            }
        }
        .alert("资料已更新，请重新选择引用。", isPresented: $selectionChanged) { Button("好") {} }
        .task(id: searchID) { await search() }
        .safeAreaInset(edge: .bottom) {
            if !selected.isEmpty {
                HStack {
                    Button("取消") { selected = [] }
                    Button("组合提问（\(selected.count)）") {
                        do { open(try SavedLibraryDraft.create(materials: selected.map(\.item), in: context)) }
                        catch { self.error = error.localizedDescription }
                    }
                    Button("成果文档") {
                        report = WorkDocument(title: query, body: selected.map(\.item.text).joined(separator: "\n\n"), projectID: projectID)
                    }
                }.padding().background(.bar)
            }
        }
        .sheet(item: $editing) { WorkDocumentEditor(seed: $0, existing: true) }
        .sheet(item: $report) { WorkDocumentEditor(seed: $0) }
    }

    private func row(_ match: KnowledgeMatch) -> some View {
        VStack(alignment: .leading) {
            let chosen = selected.contains { $0.id == match.id }
            HStack(spacing: DS.Spacing.sm) {
                if match.isFileMatchOnly {
                    Image(systemName: "paperclip").accessibilityLabel("附件")
                } else {
                    Button {
                        if chosen { selected.removeAll { $0.id == match.id } }
                        else if selected.count < ChatMaterial.maximum { selected.append(match) }
                        else { error = ChatMaterial.Failure.limit.localizedDescription }
                    } label: {
                        Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    }
                    .accessibilityLabel(chosen ? Text("取消选择") : Text("选择资料"))
                    .accessibilityValue(Text(verbatim: match.title))
                    .accessibilityAddTraits(chosen ? .isSelected : [])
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
                Text(verbatim: match.item.text).lineLimit(5).font(.callout).textSelection(.enabled)
            }
            switch match.item.origin {
            case .book(let source):
                if match.bookHit == nil || onBookHit == nil {
                    NavigationLink("回到原文") { SourceReader(source: source) }
                }
            case .message(let chat, let message):
                Button("打开对话") {
                    if let source = try? context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == chat })).first, !source.isDeleted {
                        onMessage(.init(conversation: source, messageID: message))
                    }
                }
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
        error = nil
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        loading = !keyword.isEmpty
        guard loading else { return }
        defer { if !Task.isCancelled { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(220))
            let terms = broaden ? RelatedMaterials.terms(keyword) : []
            let container = context.container
            let scope = try await KnowledgeSearchProjection.load(in: container, projectID: projectID, keyword: keyword, related: terms)
            try Task.checkCancellation()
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
            let dates = Dictionary(uniqueKeysWithValues: eligible.map { ($0.id, $0.importedAt) })
            var matches: [KnowledgeMatch] = []
            if broaden {
                let docs = KnowledgeRuntime.snapshots(for: eligible.prefix(12).map(\.id), in: context)
                do {
                    let related = try await KnowledgeRuntime.shared.retrieve(from: docs, query: keyword, maxPassages: 12, semantic: true)
                    try Task.checkCancellation()
                    for passage in related.passages where dates[passage.volumeID] != nil {
                        matches.append(.book(ReadingCitation(passage), date: dates[passage.volumeID]))
                    }
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
            try Task.checkCancellation()
            for hit in found.books where dates[hit.volumeID] != nil {
                if let citation = hit.citation { matches.append(.book(citation, date: dates[hit.volumeID], hit: hit)) }
            }
            matches.append(contentsOf: scope.local)
            matches += try await scope.messages(found.conversations, in: container)
            try Task.checkCancellation()
            guard !AppLockController.shared.effectiveIsLocked() else { return }
            results = KnowledgeMatch.unique(matches)
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}
