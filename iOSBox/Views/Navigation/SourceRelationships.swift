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
    @State private var volumes: [BookVolume] = []
    @State private var projectMemberIDs: Set<UUID>?
    @State private var savedNotes: [NoteRow] = []
    @State private var links: [LinkRow] = []
    @State private var error: String?
    @State private var loading = false

    private struct LinkRow: Identifiable, Sendable {
        let conversationID: UUID
        let chatTitle: String
        let id: UUID
        let references: [ReadingCitation]
        let summary: String?
    }

    private struct GoalRow: Identifiable, Sendable {
        let id: UUID
        let title: String
    }

    private struct NoteRow: Identifiable, Sendable {
        let id: UUID
        let excerpt: String
        let citation: ReadingCitation
        let matchingLinks: [LinkRow]
        let matchingGoals: [GoalRow]
    }

    private struct ProjectScopeKey: Equatable {
        let projectID: UUID?
        let chatCount: Int
        let bookCount: Int
        let storedCount: Int
    }

    private struct ScanKey: Equatable {
        let book: UUID?
        let projectMemberIDs: Set<UUID>?
        let noteCount: Int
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
                    ForEach(savedNotes) { note in
                        DisclosureGroup {
                            NavigationLink("回到原文") { SourceReader(source: note.citation) }
                            ForEach(note.matchingLinks) { row in
                                destination(row)
                            }
                            ForEach(note.matchingGoals) { goal in
                                Button {
                                    if let chat = chats.first(where: { $0.id == goal.id && !$0.isDeleted }) {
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
                    ForEach(links) { row in
                        destination(row)
                        if let summary = row.summary { Text(verbatim: summary).font(.caption).lineLimit(3) }
                    }
                }
            }
        }
        .navigationTitle("引用关系")
        .task(id: ProjectScopeKey(projectID: projectID, chatCount: chats.count, bookCount: books.count, storedCount: stored.count)) {
            if let projectID {
                let group = ChatProject.groups(in: chats, stored: stored).first { $0.id == projectID }
                let allowedBooks = Set(group?.project.bookIDs ?? [])
                volumes = books.filter { allowedBooks.contains($0.id) }
                projectMemberIDs = Set(group?.members.map(\.id) ?? [])
            } else {
                volumes = books
                projectMemberIDs = nil
            }
        }
        .task(id: ScanKey(book: book, projectMemberIDs: projectMemberIDs, noteCount: notes.count)) {
            links = []
            savedNotes = []
            error = nil
            guard let book else { loading = false; return }
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            let container = context.container
            let memberIDs = projectMemberIDs
            let includeStudyGoals = projectID == nil
            let noteSnapshots = notes.compactMap { note -> ReadingAnnotation.Snapshot? in
                note.volumeID == book ? note.snapshot : nil
            }
            do {
                let result = try await Self.scanInBackground(
                    container: container,
                    bookID: book,
                    memberIDs: memberIDs,
                    noteSnapshots: noteSnapshots,
                    includeStudyGoals: includeStudyGoals
                )
                try Task.checkCancellation()
                links = result.links
                savedNotes = result.notes
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    @concurrent
    private static func scanInBackground(
        container: ModelContainer,
        bookID: UUID,
        memberIDs: Set<UUID>?,
        noteSnapshots: [ReadingAnnotation.Snapshot],
        includeStudyGoals: Bool
    ) async throws -> (links: [LinkRow], notes: [NoteRow]) {
        let bg = ModelContext(container)
        let allChats = try bg.fetch(FetchDescriptor<Conversation>())
        var rows: [LinkRow] = []
        var studyMaterials: [(id: UUID, title: String, material: String)] = []
        for chat in allChats where !chat.isDeleted {
            try Task.checkCancellation()
            if includeStudyGoals, chat.modeRaw == "study",
               let material = chat.assistanceSettings.studyCheckpoint?.material {
                studyMaterials.append((chat.id, chat.title, material))
            }
            if let memberIDs, !memberIDs.contains(chat.id) { continue }
            let friend = chat.activeBookFriend
            let limits = chat.readingChapterLimits
            let stageSummaries = chat.assistanceSettings.stageSummaries
            for message in chat.messages where !message.isDeleted && !message.isContextDivider {
                let meta = message.assistanceMetadata
                guard !message.isStreaming, !meta.isExcludedFromContext, message.role == .user || message.role == .assistant else { continue }
                var refs = ReadingReferences(knowledge: meta.knowledgeEvidence, book: meta.bookReply,
                                             friend: friend, limits: limits).sources
                if case .book(let source) = meta.quoteOrigin { refs.append(source) }
                for material in meta.quotedMaterials ?? [] {
                    if case .book(let source) = material.origin { refs.append(source) }
                }
                let used = refs.filter { $0.volumeID == bookID }
                guard !used.isEmpty else { continue }
                let stage = stageSummaries?.first { $0.sourceIDs.contains(message.id) }
                rows.append(.init(conversationID: chat.id, chatTitle: chat.title, id: message.id, references: used, summary: stage?.notes.text))
            }
        }
        try Task.checkCancellation()
        let noteRows = noteSnapshots.map { snapshot -> NoteRow in
            let matchingLinks = rows.filter { row in
                row.references.contains { VersionLink.overlaps(snapshot.citation, $0) }
            }
            let matchingGoals: [GoalRow] = includeStudyGoals
                ? studyMaterials.compactMap { $0.material.contains(snapshot.excerpt) ? GoalRow(id: $0.id, title: $0.title) : nil }
                : []
            return NoteRow(
                id: snapshot.id,
                excerpt: snapshot.excerpt,
                citation: snapshot.citation,
                matchingLinks: matchingLinks,
                matchingGoals: matchingGoals
            )
        }
        return (rows, noteRows)
    }

    private func destination(_ row: LinkRow) -> some View {
        Button {
            if let chat = chats.first(where: { $0.id == row.conversationID && !$0.isDeleted }) {
                onMessage(.init(conversation: chat, messageID: row.id))
            }
        } label: {
            Label { Text(verbatim: row.chatTitle) } icon: { Image(systemName: "arrow.turn.down.right") }
        }
    }
}
