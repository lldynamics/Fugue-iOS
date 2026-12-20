import SwiftData
import SwiftUI

struct DraftCollection: View {
    let open: (Conversation) -> Void
    @Query private var chats: [Conversation]
    @State private var query = ""
    @State private var document: WorkDocument?
    @State private var failure: String?
    private let store = ChatDraftStore.shared
    private func category(_ preview: ChatDraftPreview?) -> String {
        switch preview {
        case .quotation: String(localized: "引用")
        case .attachments: String(localized: "附件")
        case .text(let line) where line.localizedCaseInsensitiveContains("https://"): String(localized: "链接")
        default: String(localized: "文字")
        }
    }

    var body: some View {
        let drafts = chats.filter { chat in
            guard !chat.isDeleted, let preview = store.previews[chat.id] else { return false }
            return query.isEmpty || preview.matches(query, in: chat)
        }.sorted { (store.draftDates[$0.id] ?? .distantPast) > (store.draftDates[$1.id] ?? .distantPast) }
        let groups = Dictionary(grouping: drafts) { category(store.previews[$0.id]) }
        List {
            ForEach(groups.keys.sorted(), id: \.self) { key in
                Section {
                    ForEach(groups[key] ?? []) { chat in
                        Button { open(chat) } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: chat.title).font(.headline)
                                Text(verbatim: store.previews[chat.id]?.summary ?? "").lineLimit(3)
                            }
                        }
                        .contextMenu {
                            Button("成果文档") {
                                do {
                                    guard !chat.isDeleted, !AppLockController.shared.effectiveIsLocked() else { return }
                                    let draft = try store.load(chat.id)
                                    let parts = [draft.text, draft.quotedText ?? ""] + draft.attachments.compactMap(\.extractedText)
                                    let body = parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
                                    guard !body.isEmpty else { throw ChatMaterial.Failure.changed }
                                    document = WorkDocument(title: chat.title, body: body, projectID: chat.assistanceSettings.project?.id)
                                } catch { failure = error.localizedDescription }
                            }
                        }
                    }
                } header: { Text(verbatim: key) }
            }
        }
        .overlay { if groups.isEmpty { ContentUnavailableView.search(text: query) } }
        .navigationTitle("剪藏与草稿")
        .searchable(text: $query)
        .sheet(item: $document) { WorkDocumentEditor(seed: $0) }
        .alert("无法保存草稿", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好") { failure = nil }
        } message: { Text(verbatim: failure ?? "") }
        .task { await store.loadInboxPreviews() }
    }
}

struct SourceRelationships: View {
    var projectID: UUID?
    let onMessage: (ConversationMessageRoute) -> Void
    let open: (Conversation) -> Void
    @Environment(\.modelContext) private var context
    @Query private var books: [BookVolume]
    @State private var book: UUID?
    @State private var version: UInt = 0
    @State private var scan = SourceRelationshipScan()
    @State private var error: String?
    @State private var loading = false

    private struct ScanKey: Equatable {
        let projectID: UUID?
        let book: UUID?
        let version: UInt
    }

    private var volumes: [BookVolume] {
        books.filter { scan.availableBooks.contains($0.id) }
    }

    private func conversation(_ id: UUID) -> Conversation? {
        try? context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == id })).first
    }

    var body: some View {
        List {
            Picker("书架", selection: $book) {
                Text("选择").tag(UUID?.none)
                ForEach(volumes) { volume in Text(verbatim: volume.title).tag(Optional(volume.id)) }
            }
            if loading { ProgressView() }
            if let error { Text(error).foregroundStyle(DS.StatusText.error) }
            if book != nil {
                Section("阅读笔记") {
                    ForEach(scan.notes) { note in
                        DisclosureGroup {
                            NavigationLink("回到原文") { SourceReader(source: note.citation) }
                            ForEach(note.matchingLinks) { row in
                                destination(row)
                            }
                            ForEach(note.matchingGoals) { goal in
                                Button {
                                    if let chat = conversation(goal.id), !chat.isDeleted {
                                        open(chat)
                                    }
                                } label: {
                                    Label { Text(verbatim: goal.title) } icon: { Image(systemName: "graduationcap") }
                                }
                            }
                        } label: { Text(verbatim: note.excerpt).lineLimit(2) }
                    }
                }
                Section("对话与阶段总结") {
                    ForEach(scan.links) { row in
                        destination(row)
                        if let summary = row.summary { Text(verbatim: summary).font(.caption).lineLimit(3) }
                    }
                }
            }
        }
        .navigationTitle("引用关系")
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave).receive(on: RunLoop.main)) { event in
            if event.affectsModels(["Conversation", "ChatMessage", "WorkspaceRecord", "BookVolume", "ReadingAnnotation"], in: context.container) {
                version &+= 1
            }
        }
        .task(id: ScanKey(projectID: projectID, book: book, version: version)) {
            scan.links = []
            scan.notes = []
            error = nil
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            do {
                if version != 0 { try await Task.sleep(for: .milliseconds(100)) }
                let result = try await SourceRelationshipScan.load(container: context.container, projectID: projectID, bookID: book)
                try Task.checkCancellation()
                if let book, !result.availableBooks.contains(book) { self.book = nil }
                scan = result
            } catch {
                if !Task.isCancelled {
                    scan = SourceRelationshipScan()
                    book = nil
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func destination(_ row: SourceRelationshipScan.LinkRow) -> some View {
        Button {
            if let chat = conversation(row.conversationID), !chat.isDeleted,
               projectID == nil || chat.assistanceSettings.project?.id == projectID {
                onMessage(.init(conversation: chat, messageID: row.id))
            }
        } label: {
            Label { Text(verbatim: row.chatTitle) } icon: { Image(systemName: "arrow.turn.down.right") }
        }
    }
}
