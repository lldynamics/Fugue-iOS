import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import FuguePersistence

/// A projection of existing local bookmarks and book notes. No new store, memory, or model access.
struct SavedLibraryItem: Identifiable, Sendable {
    typealias Origin = QuoteOrigin

    let id: String
    let origin: Origin
    let title: String
    let detail: String
    let text: String
    let annotation: String
    let attachmentLabels: [String]
    let date: Date

    init?(message: ChatMessage) {
        guard message.isBookmarked, !message.isContextDivider,
              message.role == .user || message.role == .assistant,
              let chat = message.conversation, !chat.isDeleted,
              message.assistanceMetadata.bookmarkedText?.isEmpty == false || !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !message.attachments.isEmpty else { return nil }
        id = "chat-\(message.id)"
        origin = .message(conversationID: chat.id, messageID: message.id)
        title = chat.title
        detail = chat.folderTag ?? ""
        text = message.assistanceMetadata.bookmarkedText ?? message.content
        annotation = ""
        attachmentLabels = message.attachments.map { attachment in
            let name = attachment.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
            let type = attachment.mimeType.isEmpty ? attachment.kind.rawValue : attachment.mimeType
            return name.isEmpty ? type : "\(name) · \(type)"
        }
        if let stamp = message.assistanceMetadata.bookmarkUpdatedTimestamp, stamp.isFinite, stamp > 0 {
            date = Date(timeIntervalSince1970: stamp)
        } else { date = message.createdAt }
    }

    init(note: ReadingAnnotation.Snapshot) {
        id = "note-\(note.id)"
        origin = .book(note.citation)
        title = note.bookTitle
        detail = note.chapterTitle
        text = note.excerpt
        annotation = note.note
        attachmentLabels = []
        date = note.updatedAt
    }

    var isBookNote: Bool {
        if case .book = origin { return true }
        return false
    }

    var canQuote: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var sourceLabel: String {
        [title, detail].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var sourceKind: String {
        isBookNote ? String(localized: "书摘") : String(localized: "对话收藏")
    }

    func actionLabel(_ action: String) -> String {
        [action, sourceKind, sourceLabel].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func bounded(_ value: String, to limit: Int) -> String {
        guard value.count > limit else { return value }
        return String(value.prefix(max(0, limit - 1))) + "…"
    }

    private static func preparedHeading(_ source: String) -> (text: String, truncated: Bool) {
        let title = source.split(whereSeparator: \.isNewline).joined(separator: " ")
        let limit = 160
        return (bounded(title, to: limit), title.count > limit)
    }

    static func quoteHeading(_ source: String) -> String {
        preparedHeading(source).text
    }

    private var preparedQuote: (text: String, truncated: Bool) {
        let (heading, headingTruncated) = Self.preparedHeading(sourceLabel)
        let budget = max(0, 1197 - heading.count)
        let separator = "\n\n" + String(localized: "批注") + "："
        let noteBudget = annotation.isEmpty ? 0 : min(annotation.count, max(budget / 3, budget - separator.count - text.count))
        let textBudget = budget - (noteBudget == 0 ? 0 : noteBudget + separator.count)
        let body = Self.bounded(text, to: textBudget)
            + (noteBudget == 0 ? "" : separator + Self.bounded(annotation, to: noteBudget))
        return ("《\(heading)》 " + body,
                headingTruncated || text.count > textBudget || annotation.count > noteBudget)
    }

    var quoteText: String { preparedQuote.text }
    var material: ChatMaterial { .init(text: quoteText, origin: origin) }
    var quoteIsTruncated: Bool { preparedQuote.truncated }

    static func markdown(_ items: [Self]) -> String {
        (["# " + String(localized: "已保存资料")] + items.map { item in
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
                + (item.attachmentLabels.isEmpty ? "" : "\n\n" + item.attachmentLabels.joined(separator: "\n"))
        }).joined(separator: "\n\n") + "\n"
    }
}

struct SavedLibrarySnapshot: Sendable {
    let id: Int
    let items: [SavedLibraryItem]

    init(_ items: [SavedLibraryItem]) {
        let sorted = items.sorted { lhs, rhs in
            lhs.date == rhs.date ? lhs.id < rhs.id : lhs.date > rhs.date
        }
        self.items = sorted
        var hasher = Hasher()
        hasher.combine(sorted.count)
        for item in sorted {
            hasher.combine(item.id)
            hasher.combine(item.date.timeIntervalSinceReferenceDate.bitPattern)
            hasher.combine(item.text.utf8.count)
            hasher.combine(item.annotation.utf8.count)
        }
        self.id = hasher.finalize()
    }

    @concurrent func search(_ query: String) async throws -> [SavedLibraryItem] {
        try Task.checkCancellation()
        return try matching(query, check: Task.checkCancellation)
    }

    func matching(_ query: String) -> [SavedLibraryItem] {
        matching(query, check: {})
    }

    private func matching(_ query: String, check: () throws -> Void) rethrows -> [SavedLibraryItem] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return items }
        return try items.filter { item in
            try check()
            return words.allSatisfy { word in
                item.title.localizedStandardContains(word) || item.detail.localizedStandardContains(word) ||
                    item.text.localizedStandardContains(word) || item.annotation.localizedStandardContains(word) ||
                    item.attachmentLabels.contains { $0.localizedStandardContains(word) }
            }
        }
    }
}

@MainActor
enum SavedLibraryDraft {
    enum QuoteError: LocalizedError {
        case noText
        var errorDescription: String? { String(localized: "这条收藏只有附件，请查看出处。") }
    }

    static func create(for item: SavedLibraryItem, in context: ModelContext,
                       store: ChatDraftStore = .shared) throws -> Conversation {
        try create(for: [item], in: context, store: store)
    }

    static func create(for items: [SavedLibraryItem], in context: ModelContext,
                       store: ChatDraftStore = .shared) throws -> Conversation {
        guard !items.isEmpty, items.allSatisfy(\.canQuote) else { throw QuoteError.noText }
        return try create(materials: items.map(\.material), in: context, store: store)
    }

    static func create(materials parts: [ChatMaterial], in context: ModelContext,
                       store: ChatDraftStore = .shared) throws -> Conversation {
        guard let text = ChatMaterial.composed(parts) else { throw ChatMaterial.Failure.limit }
        guard PersistenceController.canCommitUserData(in: context) else { throw CocoaError(.fileWriteNoPermission) }
        let chat = Conversation()
        chat.assistanceSettings.usePersonalMemory = false
        chat.assistanceSettings.scopedMemoryIDs = []
        // No source documents, model request, or memory access are attached. Just the chosen excerpt.
        do {
            try store.save(.init(quotedText: text, quoteOrigin: parts.count == 1 ? parts[0].origin : nil,
                                 quotedMaterials: parts), for: chat.id)
            try context.transaction { context.insert(chat); try context.save() }
        } catch {
            try? store.remove(chat.id)
            throw error
        }
        CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
        return chat
    }
}

struct SavedLibraryView: View {
    let onOpenMessage: (ConversationMessageRoute) -> Void
    let onQuote: ([SavedLibraryItem]) throws -> Void

    var search: LibrarySearchActions?

    @Query(filter: #Predicate<ChatMessage> { $0.isBookmarked && !$0.isContextDivider }) private var bookmarks: [ChatMessage]
    @Query private var annotations: [ReadingAnnotation]
    @Query private var books: [BookVolume]

    var body: some View {
        let items = bookmarks.compactMap(SavedLibraryItem.init(message:))
            + annotations.map { SavedLibraryItem(note: $0.snapshot) }
        NavigationStack {
            SavedLibraryContents(snapshot: SavedLibrarySnapshot(items), bookIDs: Set(books.lazy.map(\.id)),
                                 onOpenMessage: onOpenMessage, onQuote: onQuote, search: search)
        }
    }
}

struct SavedLibraryContents: View {
    let snapshot: SavedLibrarySnapshot
    let bookIDs: Set<UUID>
    let onOpenMessage: (ConversationMessageRoute) -> Void
    let onQuote: ([SavedLibraryItem]) throws -> Void

    var search: LibrarySearchActions? = nil
    var isPreview = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private struct SearchKey: Equatable {
        let snapshotID: Int
        let query: String
    }

    private enum LibraryScope: Hashable { case books, saved, conversations }
    @State private var scope: LibraryScope = .books
    @State private var searchHit: BookSearchHit?
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var selection: [String] = []
    @State private var collected: WorkDocument?
    @State private var showCollect = false
    @State private var choosing = false
    @State private var result: (key: SearchKey, items: [SavedLibraryItem])?
    @State private var bookSource: SavedLibraryItem?
    @State private var request: ReadingRequest?
    @State private var place = BookReadingPlace()
    @State private var error: String?
    @State private var export: ReadingNotesDocument?

    private var showingSaved: Bool { search == nil || scope == .saved }

    private var fieldPrompt: Text {
        if showingSaved { return Text("搜索收藏、摘录或批注") }
        return scope == .books ? Text("搜索书名或章节") : Text("搜索对话")
    }

    private var searchSection: some View {
        Section {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .accessibilityHidden(true)
                TextField(text: $query, prompt: fieldPrompt.foregroundColor(DS.Surface.inputHint)) {
                    fieldPrompt
                }
                .focused($searchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("library.saved.search")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(DS.Surface.inkSecondary)
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("清除搜索")
                }
            }
            .frame(minHeight: DS.TouchTarget.minimum)
            .listRowBackground(DS.Surface.card)
            if search != nil {
                Picker("搜索范围", selection: $scope) {
                    Text("书架").tag(LibraryScope.books)
                    Text("已保存").tag(LibraryScope.saved)
                    Text("对话").tag(LibraryScope.conversations)
                }
                .pickerStyle(.segmented)
                .disabled(choosing)
                .accessibilityIdentifier("library.search.scope")
                .listRowBackground(DS.Surface.card)
            }
        } footer: {
            if showingSaved {
                Text("这里只搜索你主动保存的资料，不搜索个人记忆。")
                    .foregroundStyle(DS.Surface.inkSecondary)
            }
        }
    }

    private var recentPreview: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            Text("最近保存")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("library.saved.preview")
            ForEach(snapshot.items) { item in
                itemRow(item)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .dsCard(fill: DS.Surface.card)
            }
        }
    }

    var body: some View {
        let key = SearchKey(snapshotID: snapshot.id, query: showingSaved ? query.trimmingCharacters(in: .whitespacesAndNewlines) : "")
        let searching = !key.query.isEmpty && result?.key != key
        let items = key.query.isEmpty ? snapshot.items : (searching ? [] : result?.items ?? [])
        Group {
            if isPreview {
                recentPreview
            } else {
                resultsList(items, searching: searching)
            }
        }
        // Keep the reader on the search stack. Lazy result rows can disappear as the keyboard closes.
        .navigationDestination(item: $searchHit) { hit in
            if let search {
                BookSearchHitReader(hit: hit) { citation, existing in
                    let chat = try search.prepareBookQuote(hit, citation, existing)
                    search.openConversation(chat)
                }
                .navigationBarBackButtonHidden()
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
        .task(id: key) {
            guard !key.query.isEmpty else { result = nil; return }
            do {
                try await Task.sleep(for: .milliseconds(120))
                let matches = try await snapshot.search(key.query)
                try Task.checkCancellation()
                result = (key, matches)
            } catch is CancellationError { return }
            catch { self.error = error.localizedDescription }
        }
        .sheet(isPresented: $showCollect) {
            NavigationStack {
                let current = selection.compactMap { id in snapshot.items.first(where: { $0.id == id }) }
                let text = current.map(\.quoteText).joined(separator: "\n\n")
                Form {
                    if current.count == selection.count {
                        CollectActions(text: text)
                        Text(verbatim: text)
                    } else { Text("内容已变更，请重新选择资料。") }
                }.toolbar { Button("完成") { showCollect = false } }
            }
        }
        .sheet(item: $collected) { WorkDocumentEditor(seed: $0) }
        .fileExporter(isPresented: Binding(get: { export != nil }, set: { if !$0 { export = nil } }),
                      document: export, contentType: ReadingNotesDocument.markdownType,
                      defaultFilename: String(localized: "已保存资料") + ".md") { result in
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .alert(Text("无法打开资料"), isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) { Button("好") { error = nil } } message: { Text(verbatim: error ?? "") }
    }

    private func resultsList(_ items: [SavedLibraryItem], searching: Bool) -> some View {
        List {
            searchSection
            if let search, !showingSaved {
                let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if !keyword.isEmpty {
                    LibraryIndexResults(
                        query: HistorySearchQuery(text: keyword, scope: scope == .books ? .books : .conversations,
                                                  includeReasoning: false),
                        openConversation: search.openConversation, openMessage: onOpenMessage,
                        openBookHit: { searchHit = $0 }
                    )
                }
            } else if searching {
                ProgressView().frame(maxWidth: .infinity).listRowBackground(DS.Surface.card)
            } else if items.isEmpty {
                ContentUnavailableView {
                    Label { Text("没有可显示的已保存资料") } icon: { Image(systemName: "bookmark") }
                }
                .listRowBackground(Color.clear)
            } else {
                ForEach(items) { item in
                    if choosing && item.canQuote {
                        Button {
                            if let index = selection.firstIndex(of: item.id) { selection.remove(at: index) }
                            else if selection.count < ChatMaterial.maximum { selection.append(item.id) }
                            else { error = ChatMaterial.Failure.limit.localizedDescription }
                        } label: {
                            HStack {
                                if let index = selection.firstIndex(of: item.id) {
                                    Image(systemName: "\(index + 1).circle.fill")
                                } else { Image(systemName: "circle") }
                                Text(verbatim: item.quoteText).lineLimit(4).foregroundStyle(.primary)
                            }
                        }.accessibilityIdentifier("library.saved.select")
                        .accessibilityAddTraits(selection.contains(item.id) ? .isSelected : [])
                    } else if choosing && !item.attachmentLabels.isEmpty {
                        // Keep an attachment-only search match visible even when it cannot be quoted.
                        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                            attachmentLabels(for: item)
                            Text("这条收藏只有附件，请查看出处。")
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                        .listRowBackground(DS.Surface.card)
                    } else if !choosing {
                        itemRow(item).listRowBackground(DS.Surface.card)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(DS.Surface.canvas.ignoresSafeArea())
        .accessibilityIdentifier("library.saved.list")
        .navigationTitle(search == nil ? Text("已保存资料") : Text("搜索资料库"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            if showingSaved {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(choosing ? "取消" : "多选") { choosing.toggle(); selection = [] }
                        .accessibilityIdentifier("library.saved.multiple")
                }
            }
            if showingSaved && !choosing {
                ToolbarItem(placement: .primaryAction) {
                    Button { export = ReadingNotesDocument(markdown: SavedLibraryItem.markdown(items)) } label: {
                        Label { Text("导出这些资料") } icon: { Image(systemName: "square.and.arrow.up") }
                    }
                    .disabled(items.isEmpty)
                    .accessibilityIdentifier("library.saved.export")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if choosing {
                let selected = selection.compactMap { id in snapshot.items.first { $0.id == id } }
                HStack {
                    Menu {
                        Button("导出 Markdown") { export = ReadingNotesDocument(markdown: SavedLibraryItem.markdown(selected)) }
                        Button("成果文档") {
                            collected = .init(title: selected.first?.title ?? "", body: SavedLibraryItem.markdown(selected))
                        }
                        Button("加入项目或学习目标") { showCollect = true }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    }
                    .accessibilityLabel("更多操作")
                    .disabled(selected.isEmpty || selected.count != selection.count)
                    Spacer()
                    Button("组合提问（\(selection.count)）") {
                        do {
                            let current = selection.compactMap { id in snapshot.items.first(where: { $0.id == id }) }
                            guard current.count == selection.count else { throw ChatMaterial.Failure.changed }
                            try onQuote(current)
                        } catch { self.error = error.localizedDescription }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(selection.isEmpty)
                    .accessibilityIdentifier("library.saved.compose")
                }
                .padding(.horizontal)
                .padding(.vertical, DS.Spacing.sm)
                .background(.bar)
            }
        }
        .onAppear { if search != nil { searchFocused = true } }
    }

    private func attachmentLabels(for item: SavedLibraryItem) -> some View {
        ForEach(Array(item.attachmentLabels.enumerated()), id: \.offset) { _, label in
            Label { Text(verbatim: label) } icon: { Image(systemName: "paperclip") }
                .font(.callout).foregroundStyle(DS.Surface.inkSecondary)
        }
    }

    @ViewBuilder
    private func itemRow(_ item: SavedLibraryItem) -> some View {
        let heading = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xxs))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: DS.Spacing.sm))
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            let title = heading {
                Text(verbatim: item.sourceKind)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppPreferences.shared.accentTheme.readableText)
                    .padding(.horizontal, DS.Spacing.xs)
                    .padding(.vertical, DS.Spacing.xxs)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.xs))
                    .layoutPriority(1)
                Text(verbatim: item.sourceLabel).font(.subheadline.weight(.semibold))
            }
            if sourceExists(item) {
                Button { openSource(item) } label: {
                    HStack(spacing: DS.Spacing.sm) {
                        title
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right.square").accessibilityHidden(true)
                    }
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .frame(minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(verbatim: item.actionLabel(String(localized: "查看出处"))))
                .accessibilityIdentifier(isPreview ? "library.preview.source" : "library.saved.source")
            } else {
                title
                Text("原始资料不在这台设备").font(.caption).foregroundStyle(DS.Surface.inkSecondary)
            }
            if item.canQuote { Text(verbatim: item.text).lineLimit(4) }
            attachmentLabels(for: item)
            if !item.annotation.isEmpty {
                Text(verbatim: item.annotation).font(.callout).foregroundStyle(DS.Surface.inkSecondary).lineLimit(3)
            }
            if item.canQuote && item.quoteIsTruncated {
                Text("引用将节选部分内容；可查看出处阅读全文。")
                    .font(.caption).foregroundStyle(DS.Surface.inkSecondary)
            }
            if item.canQuote {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DS.Spacing.lg) { itemActions(item) }
                    VStack(alignment: .leading) { itemActions(item) }
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, DS.Spacing.xs)
    }

    @ViewBuilder
    private func itemActions(_ item: SavedLibraryItem) -> some View {
        Button {
            do { try onQuote([item]) }
            catch { self.error = error.localizedDescription }
        } label: {
            Label { Text("引用到新对话") } icon: { Image(systemName: "quote.bubble") }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: DS.TouchTarget.minimum)
        }
        .tint(AppPreferences.shared.accentTheme.readableText)
        .accessibilityLabel(Text(verbatim: item.actionLabel(String(localized: "引用到新对话"))))
        .accessibilityIdentifier(isPreview ? "library.preview.quote" : "library.saved.quote")

        LearningMaterialButton(text: item.text, sourceTitle: item.sourceLabel, origin: item.origin)
            .font(.subheadline)
            .tint(DS.Surface.inkSecondary)
    }

    private func quoteFromOriginal(_ citation: ReadingCitation) {
        guard let chapter = citation.chapterIndex, let offset = citation.utf16Offset else { return }
        let snapshot = ReadingAnnotation.Snapshot(id: UUID(), volumeID: citation.volumeID,
            bookTitle: citation.documentTitle, chapterTitle: citation.chapter, chapterIndex: chapter,
            utf16Offset: offset, excerpt: citation.excerpt, note: "", updatedAt: .now)
        guard snapshot.isValid else { return }
        do { try onQuote([.init(note: snapshot)]) }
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
