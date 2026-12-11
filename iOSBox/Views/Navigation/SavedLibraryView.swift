import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// A projection of existing local bookmarks and book notes. No new store, memory, or model access.
struct SavedLibraryItem: Identifiable {
    enum Origin {
        case message(conversationID: UUID, messageID: UUID)
        case book(ReadingCitation)
    }

    let id: String
    let origin: Origin
    let title: String
    let detail: String
    let text: String
    let annotation: String
    let date: Date

    init?(message: ChatMessage) {
        guard message.isBookmarked, !message.isContextDivider,
              message.role == .user || message.role == .assistant,
              let chat = message.conversation, !chat.isDeleted,
              !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        id = "chat-\(message.id)"
        origin = .message(conversationID: chat.id, messageID: message.id)
        title = chat.title
        detail = chat.folderTag ?? ""
        text = message.content
        annotation = ""
        date = message.createdAt
    }

    init(note: ReadingAnnotation.Snapshot) {
        id = "note-\(note.id)"
        origin = .book(note.citation)
        title = note.bookTitle
        detail = note.chapterTitle
        text = note.excerpt
        annotation = note.note
        date = note.updatedAt
    }

    var isBookNote: Bool {
        if case .book = origin { return true }
        return false
    }

    var sourceLabel: String {
        [title, detail].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var quoteText: String {
        let heading = String(sourceLabel.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(160))
        let excerpt = annotation.isEmpty ? text : text + "\n\n" + annotation
        return "《\(heading)》 " + String(excerpt.prefix(max(0, 1197 - heading.count)))
    }

    static func filter(_ items: [Self], query: String) -> [Self] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return items.filter { item in
            words.allSatisfy { word in
                [item.title, item.detail, item.text, item.annotation].contains { $0.localizedStandardContains(String(word)) }
            }
        }
        .sorted { lhs, rhs in lhs.date == rhs.date ? lhs.id < rhs.id : lhs.date > rhs.date }
    }

    static func markdown(_ items: [Self]) -> String {
        (["# " + String(localized: "已保存资料", table: "SavedLibrary")] + items.map { item in
            let sourceID: String
            switch item.origin {
            case .message(let chat, let message):
                sourceID = "conversation:\(chat.uuidString) · message:\(message.uuidString)"
            case .book(let citation):
                sourceID = "book:\(citation.volumeID.uuidString) · chapter:\(citation.chapterIndex ?? 0) · offset:\(citation.utf16Offset ?? 0)"
            }
            let source = item.sourceLabel.split(whereSeparator: \.isNewline).joined(separator: " ")
            return "## \(source)\n\n\(item.date.formatted(.iso8601)) · \(sourceID)\n\n\(item.text)"
                + (item.annotation.isEmpty ? "" : "\n\n" + item.annotation)
        }).joined(separator: "\n\n") + "\n"
    }
}

@MainActor
enum SavedLibraryDraft {
    static func create(for item: SavedLibraryItem, in context: ModelContext,
                       store: ChatDraftStore = .shared) throws -> Conversation {
        guard PersistenceController.canCommitUserData(in: context) else { throw CocoaError(.fileWriteNoPermission) }
        let chat = Conversation()
        chat.assistanceSettings.usePersonalMemory = false
        chat.assistanceSettings.scopedMemoryIDs = []
        // No source documents, model request, or memory access are attached. Just the chosen excerpt.
        do {
            try store.save(.init(quotedText: item.quoteText), for: chat.id)
            try context.transaction { context.insert(chat); try context.save() }
        } catch {
            try? store.remove(chat.id)
            throw error
        }
        return chat
    }
}

struct SavedLibraryView: View {
    let onOpenMessage: (ConversationMessageRoute) -> Void
    let onQuote: (SavedLibraryItem) throws -> Void

    @Query(filter: #Predicate<ChatMessage> { $0.isBookmarked && !$0.isContextDivider }) private var bookmarks: [ChatMessage]
    @Query private var annotations: [ReadingAnnotation]
    @Query private var books: [BookVolume]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    @State private var query = ""
    @State private var bookSource: SavedLibraryItem?
    @State private var request: ReadingRequest?
    @State private var place = BookReadingPlace()
    @State private var error: String?
    @State private var export: ReadingNotesDocument?

    private var bookIDs: Set<UUID> { Set(books.map(\.id)) }

    var body: some View {
        let items = SavedLibraryItem.filter(bookmarks.compactMap(SavedLibraryItem.init(message:))
                    + annotations.map { SavedLibraryItem(note: $0.snapshot) }, query: query)
        NavigationStack {
            List {
                Section {
                    HStack(spacing: DS.Spacing.sm) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        TextField(text: $query, prompt: Text("搜索收藏、摘录或批注", tableName: "SavedLibrary")) {
                            Text("搜索收藏、摘录或批注", tableName: "SavedLibrary")
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("library.saved.search")
                        if !query.isEmpty {
                            Button { query = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("清除搜索")
                        }
                    }
                    .frame(minHeight: DS.TouchTarget.minimum)
                } footer: {
                    Text("这里只搜索你主动保存的资料，不搜索个人记忆。", tableName: "SavedLibrary")
                }
                if items.isEmpty {
                    ContentUnavailableView {
                        Label { Text("没有可显示的已保存资料", tableName: "SavedLibrary") } icon: { Image(systemName: "bookmark") }
                    }
                } else {
                    ForEach(items) { item in itemRow(item) }
                }
            }
            .accessibilityIdentifier("library.saved.list")
            .navigationTitle(Text("已保存资料", tableName: "SavedLibrary"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { export = ReadingNotesDocument(markdown: SavedLibraryItem.markdown(items)) } label: {
                        Label { Text("导出这些资料", tableName: "SavedLibrary") } icon: { Image(systemName: "square.and.arrow.up") }
                    }
                    .disabled(items.isEmpty)
                    .accessibilityIdentifier("library.saved.export")
                }
            }
            .navigationDestination(isPresented: Binding(
                get: { bookSource != nil },
                set: { if !$0 { bookSource = nil } }
            )) {
                if let item = bookSource, case .book(let citation) = item.origin {
                    BookOriginalView(volumeID: citation.volumeID, throughChapter: nil, request: $request,
                                     place: $place, openShelf: nil, quote: quoteFromOriginal)
                        .navigationTitle(Text(verbatim: citation.documentTitle))
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
        .fileExporter(isPresented: Binding(get: { export != nil }, set: { if !$0 { export = nil } }),
                      document: export, contentType: ReadingNotesDocument.markdownType,
                      defaultFilename: String(localized: "已保存资料", table: "SavedLibrary") + ".md") { result in
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .alert(Text("无法打开资料", tableName: "SavedLibrary"), isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) { Button("好") { error = nil } } message: { Text(verbatim: error ?? "") }
    }

    @ViewBuilder
    private func itemRow(_ item: SavedLibraryItem) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Text(verbatim: item.sourceLabel).font(.subheadline.weight(.semibold))
            Text(verbatim: item.text).lineLimit(4)
            if !item.annotation.isEmpty {
                Text(verbatim: item.annotation).font(.callout).foregroundStyle(.secondary).lineLimit(3)
            }
            ViewThatFits(in: .horizontal) {
                HStack { itemActions(item) }
                VStack(alignment: .leading) { itemActions(item) }
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, DS.Spacing.xs)
    }

    @ViewBuilder
    private func itemActions(_ item: SavedLibraryItem) -> some View {
        if sourceExists(item) {
            Button { openSource(item) } label: {
                Label { Text("查看出处", tableName: "SavedLibrary") } icon: { Image(systemName: "arrow.up.right.square") }
                    .frame(minHeight: DS.TouchTarget.minimum)
            }
            .accessibilityIdentifier("library.saved.source")
        } else {
            Text("原始资料不在这台设备", tableName: "SavedLibrary").font(.caption).foregroundStyle(.secondary)
        }
        Button {
            do { try onQuote(item) }
            catch { self.error = error.localizedDescription }
        } label: {
            Label { Text("引用到新对话", tableName: "SavedLibrary") } icon: { Image(systemName: "quote.bubble") }
                .frame(minHeight: DS.TouchTarget.minimum)
        }
        .accessibilityIdentifier("library.saved.quote")
    }

    private func quoteFromOriginal(_ citation: ReadingCitation) {
        guard let chapter = citation.chapterIndex, let offset = citation.utf16Offset else { return }
        let snapshot = ReadingAnnotation.Snapshot(id: UUID(), volumeID: citation.volumeID,
            bookTitle: citation.documentTitle, chapterTitle: citation.chapter, chapterIndex: chapter,
            utf16Offset: offset, excerpt: citation.excerpt, note: "", updatedAt: .now)
        guard snapshot.isValid else { return }
        do { try onQuote(.init(note: snapshot)) }
        catch { self.error = error.localizedDescription }
    }

    private func sourceExists(_ item: SavedLibraryItem) -> Bool {
        if case .book(let citation) = item.origin { return bookIDs.contains(citation.volumeID) }
        return true
    }

    private func openSource(_ item: SavedLibraryItem) {
        switch item.origin {
        case .message(let chatID, let messageID):
            do {
                let lookup = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == chatID })
                guard let chat = try context.fetch(lookup).first, !chat.isDeleted else { throw CocoaError(.fileNoSuchFile) }
                onOpenMessage(.init(conversation: chat, messageID: messageID))
            } catch { self.error = error.localizedDescription }
        case .book(let citation):
            guard bookIDs.contains(citation.volumeID) else { return }
            place = BookReadingPlace()
            request = ReadingRequest(chapter: citation.chapterIndex, citation: citation)
            bookSource = item
        }
    }
}
