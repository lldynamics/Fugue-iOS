import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import FuguePersistence

/// A projection of existing local bookmarks and book notes. No new store, memory, or model access.
struct SavedLibraryItem: Identifiable, Hashable, Sendable {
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
        date = message.effectiveBookmarkDate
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

    private func preparedQuote(matching terms: [String] = []) -> (text: String, truncated: Bool) {
        // Keep all normal saved-item exports unchanged. In search, a long selection
        // or note needs to show the actual hit even when it falls past the quote limit.
        func excerpt(_ value: String, limit: Int) -> String {
            let prefix = Self.bounded(value, to: limit)
            guard value.count > limit, !terms.isEmpty else { return prefix }
            for term in terms where !term.isEmpty {
                guard let hit = SearchExcerpt(in: value, query: term) else { continue }
                if prefix.localizedStandardContains(hit.match) { return prefix }
                return Self.bounded(hit.fullSnippet, to: limit)
            }
            return prefix
        }
        let (heading, headingTruncated) = Self.preparedHeading(sourceLabel)
        let budget = max(0, 1197 - heading.count)
        let separator = "\n\n" + String(localized: "批注") + "："
        let noteBudget = annotation.isEmpty ? 0 : min(annotation.count, max(budget / 3, budget - separator.count - text.count))
        let textBudget = budget - (noteBudget == 0 ? 0 : noteBudget + separator.count)
        let body = excerpt(text, limit: textBudget)
            + (noteBudget == 0 ? "" : separator + excerpt(annotation, limit: noteBudget))
        return ("《\(heading)》 " + body,
                headingTruncated || text.count > textBudget || annotation.count > noteBudget)
    }

    var quoteText: String { preparedQuote().text }
    var material: ChatMaterial { .init(text: quoteText, origin: origin) }
    var quoteIsTruncated: Bool { preparedQuote().truncated }

    func searchMaterial(matching terms: [String]) -> ChatMaterial {
        .init(text: canQuote ? preparedQuote(matching: terms).text : "", origin: origin)
    }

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
        // The search task must restart for a rename, a same-size edit or a new source.
        self.id = sorted.hashValue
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
                       project: ChatProject? = nil,
                       store: ChatDraftStore = .shared) throws -> Conversation {
        guard let text = ChatMaterial.composed(parts) else { throw ChatMaterial.Failure.limit }
        guard PersistenceController.canCommitUserData(in: context) else { throw CocoaError(.fileWriteNoPermission) }
        let chat: Conversation
        if let project {
            guard try ChatProject.current(id: project.id, in: context) == project else { throw ChatMaterial.Failure.changed }
            let providers = try context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))
            chat = try project.makeChat(providers: providers, books: context.fetch(FetchDescriptor<BookVolume>()))
        } else {
            chat = Conversation()
            chat.assistanceSettings.usePersonalMemory = false
            chat.assistanceSettings.scopedMemoryIDs = []
        }
        // Both paths create a draft. Project defaults are an explicit opt-in.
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

    @Environment(\.modelContext) private var context
    @State private var bookIDs: Set<UUID> = []
    @State private var version = 0
    @State private var snapshot: SavedLibrarySnapshot?
    @State private var failed = false
    @State private var useSaved = false

    var body: some View {
        NavigationStack {
            SavedLibraryContents(snapshot: snapshot ?? SavedLibrarySnapshot([]), bookIDs: bookIDs,
                                 onOpenMessage: onOpenMessage, onQuote: onQuote, search: search,
                                 loadingSaved: snapshot == nil && !failed,
                                 retryLoading: failed ? { version &+= 1 } : nil,
                                 savedUsage: { useSaved = $0 })
        }
        .onReceive(NotificationCenter.default.modelSaves(in: context.container)) { event in
            if event.affectsModels(["Conversation", "ChatMessage", "ReadingAnnotation", "BookVolume"]) {
                version &+= 1
            }
        }
        .task(id: useSaved ? version : nil) {
            guard useSaved else { snapshot = nil; bookIDs = []; return }
            failed = false
            do {
                let next = try await SavedLibrarySnapshot.load(container: context.container)
                let ids = try await SavedLibrarySnapshot.existingBookIDs(for: next, in: context.container)
                try Task.checkCancellation()
                bookIDs = ids
                snapshot = next
            } catch where !Task.isCancelled {
                snapshot = nil
                failed = true
            } catch {}
        }
    }
}

enum SavedLibraryFilter: String, CaseIterable, Identifiable {
    case all
    case bookNotes
    case chatBookmarks

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .all: "全部"
        case .bookNotes: "书摘"
        case .chatBookmarks: "对话收藏"
        }
    }

    func matches(_ item: SavedLibraryItem) -> Bool {
        switch self {
        case .all: return true
        case .bookNotes: return item.isBookNote
        case .chatBookmarks: return !item.isBookNote
        }
    }
}

enum SavedLibraryPagination {
    static let pageSize = 60

    static func nextLimit(current: Int, total: Int) -> Int {
        min(total, max(pageSize, current) + pageSize)
    }
}

struct SavedLibraryContents: View {
    let snapshot: SavedLibrarySnapshot
    let bookIDs: Set<UUID>
    let onOpenMessage: (ConversationMessageRoute) -> Void
    let onQuote: ([SavedLibraryItem]) throws -> Void

    var search: LibrarySearchActions? = nil
    var isPreview = false
    var loadingSaved = false
    var retryLoading: (() -> Void)?
    var savedUsage: ((Bool) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private struct SearchKey: Equatable {
        let snapshotID: Int
        let query: String
    }

    @State private var searchHit: BookSearchHit?
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var sourceFilter: SavedLibraryFilter = .all
    @State private var visibleLimit = SavedLibraryPagination.pageSize
    @State private var selection: [SavedLibraryItem] = []
    @State private var collected: WorkDocument?
    @State private var showCollect = false
    @State private var choosing = false
    @State private var result: (key: SearchKey, items: [SavedLibraryItem])?
    @State private var bookSource: SavedLibraryItem?
    @State private var request: ReadingRequest?
    @State private var place = BookReadingPlace()
    @State private var error: String?
    @State private var export: ReadingNotesDocument?

    private var showingSaved: Bool { search == nil }

    private var fieldPrompt: Text {
        if showingSaved { return Text("搜索收藏、摘录或批注") }
        return Text("搜索书架、收藏、对话和文档")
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
        let baseItems = key.query.isEmpty ? snapshot.items : (searching ? [] : result?.items ?? [])
        let items = showingSaved ? baseItems.filter { sourceFilter.matches($0) } : baseItems
        Group {
            if isPreview {
                recentPreview
            } else {
                resultsList(items, searching: searching)
            }
        }
        .onChange(of: query) { visibleLimit = SavedLibraryPagination.pageSize }
        .onChange(of: sourceFilter) { visibleLimit = SavedLibraryPagination.pageSize }
        .onChange(of: showingSaved, initial: true) { _, value in savedUsage?(value) }
        .onChange(of: snapshot.id) {
            guard !loadingSaved, retryLoading == nil, !selection.isEmpty else { return }
            let remaining = selection.filter { snapshot.items.contains($0) }
            if remaining.count != selection.count {
                selection = remaining
                showCollect = false
                error = String(localized: "已移除变更或失效的资料，其余选择已保留。")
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
                let current = selection.filter { snapshot.items.contains($0) }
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

    @ViewBuilder
    private func scopedList(_ items: [SavedLibraryItem], searching: Bool) -> some View {
        if let search {
            KnowledgeFinderList(onMessage: onOpenMessage, open: search.openConversation,
                                onBookHit: { searchHit = $0 }, query: $query) { searchSection }
        } else {
            List { scopedRows(items, searching: searching) }
                .accessibilityIdentifier("library.saved.list")
        }
    }

    @ViewBuilder
    private func scopedRows(_ items: [SavedLibraryItem], searching: Bool) -> some View {
        searchSection
        if let retryLoading {
            Button("资料加载失败，点击重试", action: retryLoading)
        } else if searching || loadingSaved {
            ProgressView().frame(maxWidth: .infinity).listRowBackground(DS.Surface.card)
        } else if items.isEmpty {
            ContentUnavailableView {
                Label { Text("没有可显示的已保存资料") } icon: { Image(systemName: "bookmark") }
            }
            .listRowBackground(Color.clear)
        } else {
            let displayed = Array(items.prefix(visibleLimit))
            ForEach(displayed) { item in
                if choosing && item.canQuote {
                    Button {
                        if let index = selection.firstIndex(of: item) { selection.remove(at: index) }
                        else if selection.count < ChatMaterial.maximum { selection.append(item) }
                        else { error = ChatMaterial.Failure.limit.localizedDescription }
                    } label: {
                        HStack {
                            if let index = selection.firstIndex(of: item) {
                                Image(systemName: "\(index + 1).circle.fill")
                            } else { Image(systemName: "circle") }
                            Text(verbatim: item.quoteText).lineLimit(4).foregroundStyle(.primary)
                        }
                    }.accessibilityIdentifier("library.saved.select")
                    .accessibilityAddTraits(selection.contains(item) ? .isSelected : [])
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
            if items.count > visibleLimit {
                let remaining = items.count - visibleLimit
                Button {
                    visibleLimit = SavedLibraryPagination.nextLimit(current: visibleLimit, total: items.count)
                } label: {
                    HStack {
                        Spacer()
                        Text("加载更多（剩余 \(remaining) 条）")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppPreferences.shared.accentTheme.readableText)
                        Spacer()
                    }
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(DS.Surface.card)
                .accessibilityIdentifier("library.saved.loadMore")
            }
        }
    }

    private func resultsList(_ items: [SavedLibraryItem], searching: Bool) -> some View {
        scopedList(items, searching: searching)
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(DS.Surface.canvas.ignoresSafeArea())
        .navigationTitle(search == nil ? Text("已保存资料") : Text("搜索资料库"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            if showingSaved && !snapshot.items.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("资料类型", selection: $sourceFilter) {
                            ForEach(SavedLibraryFilter.allCases) { kind in
                                Text(kind.title).tag(kind)
                            }
                        }
                    } label: {
                        Image(systemName: sourceFilter == .all
                              ? "line.3.horizontal.decrease.circle"
                              : "line.3.horizontal.decrease.circle.fill")
                    }
                    .accessibilityLabel("资料类型")
                    .accessibilityIdentifier("library.saved.filter")
                }
            }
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
                let selected = selection.filter { snapshot.items.contains($0) }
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
                            let current = selection.filter { snapshot.items.contains($0) }
                            guard current.count == selection.count,
                                  try current.allSatisfy({ try SavedLibraryItem.current($0.id, in: context) == $0 }) else {
                                throw ChatMaterial.Failure.changed
                            }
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
