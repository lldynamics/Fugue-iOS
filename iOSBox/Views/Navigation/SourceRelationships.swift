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
    @Query private var notes: [ReadingAnnotation]
    @Query private var chats: [Conversation]
    @Query private var books: [BookVolume]
    @Query(filter: #Predicate<WorkspaceRecord> { $0.kind == "project" }) private var stored: [WorkspaceRecord]
    @State private var book: UUID?
    @State private var links: [LinkRow] = []
    @State private var error: String?
    @State private var loading = false
    private struct LinkRow: Identifiable {
        let chat: Conversation
        let id: UUID
        let references: [ReadingCitation]
        let summary: String?
    }

    var body: some View {
        let project = ChatProject.groups(in: chats, stored: stored).first { $0.id == projectID }
        let volumes = books.filter { projectID == nil || project?.project.bookIDs.contains($0.id) == true }
        List {
            Picker("书架", selection: $book) {
                Text("选择").tag(UUID?.none)
                ForEach(volumes) { volume in Text(verbatim: volume.title).tag(Optional(volume.id)) }
            }
            if loading { ProgressView() }
            if let error { Text(error).foregroundStyle(DS.StatusText.error) }
            if let book {
                let saved = notes.filter { $0.volumeID == book }
                Section("阅读笔记") {
                    ForEach(saved) { note in
                        DisclosureGroup {
                            NavigationLink("回到原文") { SourceReader(source: note.snapshot.citation) }
                            ForEach(links.filter { row in row.references.contains { VersionLink.overlaps(note.snapshot.citation, $0) } }) { row in
                                destination(row)
                            }
                            if projectID == nil {
                                ForEach(chats.filter { $0.modeRaw == "study" && $0.assistanceSettings.studyCheckpoint?.material?.contains(note.excerpt) == true }) { goal in
                                    Button { open(goal) } label: { Label { Text(verbatim: goal.title) } icon: { Image(systemName: "graduationcap") } }
                                }
                            }
                        } label: { Text(verbatim: note.excerpt).lineLimit(2) }
                    }
                }
                Section("对话与阶段总结") {
                    ForEach(links) { row in
                        destination(row)
                        if let summary = row.summary { Text(verbatim: summary).font(.caption).lineLimit(3) }
                    }
                }
            }
        }
        .navigationTitle("引用关系")
        .task(id: book) {
            links = []
            error = nil
            guard let book else { loading = false; return }
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            do {
                let members = projectID == nil ? chats : project?.members ?? []
                var rows: [LinkRow] = []
                for chat in members where !chat.isDeleted {
                    try Task.checkCancellation()
                    await Task.yield()
                    for message in chat.messages where !message.isDeleted && !message.isContextDivider {
                        let meta = message.assistanceMetadata
                        guard !message.isStreaming, !meta.isExcludedFromContext, message.role == .user || message.role == .assistant else { continue }
                        var refs = ReadingReferences(knowledge: meta.knowledgeEvidence, book: meta.bookReply,
                                                     friend: chat.activeBookFriend, limits: chat.readingChapterLimits).sources
                        if case .book(let source) = meta.quoteOrigin { refs.append(source) }
                        for material in meta.quotedMaterials ?? [] {
                            if case .book(let source) = material.origin { refs.append(source) }
                        }
                        let used = refs.filter { $0.volumeID == book }
                        guard !used.isEmpty else { continue }
                        let stage = chat.assistanceSettings.stageSummaries?.first { $0.sourceIDs.contains(message.id) }
                        rows.append(.init(chat: chat, id: message.id, references: used, summary: stage?.notes.text))
                    }
                }
                try Task.checkCancellation()
                links = rows
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func destination(_ row: LinkRow) -> some View {
        Button {
            if !row.chat.isDeleted { onMessage(.init(conversation: row.chat, messageID: row.id)) }
        } label: {
            Label { Text(verbatim: row.chat.title) } icon: { Image(systemName: "arrow.turn.down.right") }
        }
    }
}
