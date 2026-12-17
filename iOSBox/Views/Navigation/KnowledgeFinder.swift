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
    @Environment(\.modelContext) private var context
    @Query private var chats: [Conversation]
    @Query private var notes: [ReadingAnnotation]
    @Query(filter: #Predicate<ChatMessage> { $0.isBookmarked }) private var bookmarks: [ChatMessage]
    @Query private var store: [WorkspaceRecord]
    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @State private var broaden = false
    @State private var searchID = UUID()
    @State private var query = ""
    @State private var filter = 0
    @State private var days = 0
    @State private var model = ""
    @State private var fileType = ""
    @State private var collapse = false
    @State private var editing: WorkDocument?
    @State private var results: [Match] = []
    @State private var selected: [ChatMaterial] = []
    @State private var report: WorkDocument?
    @State private var error: String?
    @State private var loading = false
    private struct Match: Identifiable {
        let title: String
        let item: ChatMaterial
        let kind: Int
        var model = ""
        var date: Date?
        var fileNames: [String] = []
        var document: WorkDocument?
        var id: ChatMaterial { item }
    }
    private var groups: [ChatProject.Group] {
        ChatProject.groups(in: chats, stored: store).filter { projectID == nil || $0.id == projectID }
    }
    private var visible: [Match] {
        var seen = Set<String>()
        let cutoff = Date.now.addingTimeInterval(-Double(days) * 86400)
        return results.filter { row in
            guard filter == 0 || filter == row.kind,
                  model.isEmpty || row.model.localizedStandardContains(model),
                  days == 0 || (row.date ?? .distantPast) >= cutoff,
                  fileType.isEmpty || row.fileNames.contains(where: { SavedKnowledgeQuery.matchesFile($0, filter: fileType) })
            else { return false }
            return !collapse || seen.insert(SavedKnowledgeQuery.normalized(row.item.text)).inserted
        }
    }

    var body: some View {
        List {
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
            } else if visible.isEmpty && !loading {
                Text("没有相关资料")
            }
            ForEach(visible) { result in row(result) }
        }
        .navigationTitle("跨资料搜索")
        .searchable(text: $query)
        .onChange(of: query) { searchID = UUID() }
        .onChange(of: broaden) { searchID = UUID() }
        .task(id: searchID) { await search() }
        .safeAreaInset(edge: .bottom) {
            if !selected.isEmpty {
                HStack {
                    Button("取消") { selected = [] }
                    Button("组合提问（\(selected.count)）") {
                        do { open(try SavedLibraryDraft.create(materials: selected, in: context)) }
                        catch { self.error = error.localizedDescription }
                    }
                    Button("成果文档") {
                        report = WorkDocument(title: query, body: selected.map(\.text).joined(separator: "\n\n"), projectID: projectID)
                    }
                }.padding().background(.bar)
            }
        }
        .sheet(item: $editing) { WorkDocumentEditor(seed: $0, existing: true) }
        .sheet(item: $report) { WorkDocumentEditor(seed: $0) }
    }

    private func row(_ match: Match) -> some View {
        VStack(alignment: .leading) {
            Button {
                if selected.contains(match.item) { selected.removeAll { $0 == match.item } }
                else if selected.count < ChatMaterial.maximum { selected.append(match.item) }
                else { error = ChatMaterial.Failure.limit.localizedDescription }
            } label: {
                Label { Text(verbatim: match.title) }
                    icon: { Image(systemName: selected.contains(match.item) ? "checkmark.circle.fill" : "circle") }
            }
            Text(verbatim: match.item.text).lineLimit(5).font(.callout).textSelection(.enabled)
            switch match.item.origin {
            case .book(let source): NavigationLink("回到原文") { SourceReader(source: source) }
            case .message(let chat, let message):
                Button("打开对话") {
                    if let source = chats.first(where: { $0.id == chat && !$0.isDeleted }) {
                        onMessage(.init(conversation: source, messageID: message))
                    }
                }
            case nil:
                if let doc = match.document { Button("成果文档") { editing = doc } }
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
            let engine = SearchRuntime.shared.historySearch
            var found = try await engine.searchAll(for: .init(text: keyword, includeReasoning: false), in: context.container)
            for term in terms.prefix(3) where term != keyword {
                let more = try await engine.searchAll(for: .init(text: term, includeReasoning: false), in: context.container)
                found.conversations.append(contentsOf: more.conversations)
            }
            try Task.checkCancellation()
            let scope = groups
            let bookIDs = Set(scope.flatMap { $0.project.bookIDs })
            let members = projectID == nil ? chats : scope.flatMap(\.members)
            let index = Dictionary(members.filter { !$0.isDeleted }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var matches: [Match] = []
            var seen = Set<ChatMaterial>()
            func add(_ row: Match) {
                if seen.insert(row.item).inserted && !row.item.text.isEmpty { matches.append(row) }
            }
            func relevant(_ text: String) -> Bool {
                SearchTokenizer.matchesAllTerms(in: text, query: keyword) || terms.contains { text.localizedStandardContains($0) }
            }
            if broaden {
                let ids = books.lazy.filter { projectID == nil || bookIDs.contains($0.id) }.prefix(12).map(\.id)
                let docs = KnowledgeRuntime.snapshots(for: Array(ids), in: context)
                do {
                    let matches = try await KnowledgeRuntime.shared.retrieve(from: docs, query: keyword, maxPassages: 12, semantic: true)
                    try Task.checkCancellation()
                    for passage in matches.passages {
                        let source = ReadingCitation(passage)
                        add(.init(title: source.quoteHeading, item: .init(text: source.quotedText, origin: .book(source)), kind: 2,
                                  date: books.first(where: { $0.id == source.volumeID })?.importedAt))
                    }
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
                try Task.checkCancellation()
            }
            for note in notes where projectID == nil || bookIDs.contains(note.volumeID) {
                let saved = SavedLibraryItem(note: note.snapshot)
                if relevant(saved.sourceLabel + " " + saved.text + " " + saved.annotation) {
                    add(.init(title: saved.sourceLabel, item: saved.material, kind: 3, date: saved.date))
                }
            }
            for msg in bookmarks {
                if let chat = msg.conversation, index[chat.id] != nil, let saved = SavedLibraryItem(message: msg),
                   relevant(saved.sourceLabel + " " + saved.text) {
                    add(.init(title: saved.sourceLabel, item: saved.material, kind: 3, model: msg.modelID, date: saved.date, fileNames: msg.attachments.map(\.fileName)))
                }
            }
            for group in scope where relevant(group.project.name + " " + group.project.notes) {
                add(.init(title: group.project.name, item: .init(text: group.project.notes, origin: nil), kind: 4,
                          date: Date(timeIntervalSince1970: group.project.modifiedAt)))
            }
            for chat in members {
                for stage in chat.assistanceSettings.stageSummaries ?? [] where relevant(stage.notes.text) {
                    add(.init(title: chat.title, item: .init(text: stage.notes.text, origin: stage.sourceIDs.last.map { .message(conversationID: chat.id, messageID: $0) }),
                              kind: 5, date: Date(timeIntervalSince1970: stage.editedAt)))
                }
            }
            for record in store where record.kind == "document" {
                if let doc = try? JSONDecoder().decode(WorkDocument.self, from: record.data),
                   projectID == nil || doc.projectID == projectID, relevant(doc.title + " " + doc.body) {
                    add(.init(title: doc.title, item: .init(text: doc.body, origin: nil), kind: 6, date: record.updated, document: doc))
                }
            }
            for hit in found.books where projectID == nil || bookIDs.contains(hit.volumeID) {
                if let citation = hit.citation { add(.init(title: hit.bookTitle, item: .init(text: citation.quotedText, origin: .book(citation)), kind: 2, date: books.first(where: { $0.id == hit.volumeID })?.importedAt)) }
            }
            let ids = Set(found.conversations.filter { index[$0.id] != nil }.flatMap { $0.hits.map(\.id) })
            let messageIDs = Array(ids)
            let messages = try context.fetch(FetchDescriptor<ChatMessage>(predicate: #Predicate { messageIDs.contains($0.id) }))
            let map = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
            for group in found.conversations {
                guard let chat = index[group.id] else { continue }
                for hit in group.hits {
                    guard let msg = map[hit.id], msg.conversation?.id == chat.id, !msg.isDeleted, !msg.assistanceMetadata.isExcludedFromContext,
                          !msg.isStreaming, msg.role == .user || msg.role == .assistant else { continue }
                    let kind = msg.assistanceMetadata.isLiveVoiceTranscript == true ? 7 : 1
                    add(.init(title: chat.title + " · " + hit.speaker, item: .init(text: hit.excerpt.fullSnippet,
                              origin: .message(conversationID: chat.id, messageID: hit.id)), kind: kind, model: msg.modelID, date: hit.createdAt, fileNames: msg.attachments.map(\.fileName)))
                }
            }
            guard !AppLockController.shared.effectiveIsLocked() else { return }
            results = matches
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}
