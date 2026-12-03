import SwiftUI
import SwiftData

struct ConversationMessageRoute: Hashable {
    let conversation: Conversation
    let messageID: UUID
}

struct ConversationSearchResults: View {
    let conversations: [Conversation]
    var matchingDrafts: [Conversation] = []
    let query: HistorySearchQuery
    let session: HistorySearchSession
    let retry: () -> Void
    var onSelectConversation: ((Conversation) -> Void)? = nil
    var onSelectRoute: ((ConversationMessageRoute) -> Void)? = nil
    var onSelectBookHit: ((BookSearchHit) -> Void)? = nil

    var body: some View {
        if !matchingDrafts.isEmpty, let onSelectConversation {
            Section("草稿") {
                ForEach(matchingDrafts) { chat in
                    Button {
                        onSelectConversation(chat)
                    } label: {
                        Label {
                            Text(verbatim: ChatDraftStore.shared.previews[chat.id]?.heading(for: chat) ?? chat.title)
                        } icon: { Image(systemName: "square.and.pencil") }
                    }
                }
            }
        }
        if session.completed != query {
            ProgressView("正在搜索…")
        } else if let error = session.error {
            Text(verbatim: error).foregroundStyle(.secondary)
            Button("重试", action: retry)
        } else if !session.hasAnyResults && matchingDrafts.isEmpty {
            ContentUnavailableView.search(text: query.text)
        } else {
            let byID = Dictionary(uniqueKeysWithValues: conversations.map { ($0.id, $0) })
            ForEach(session.results) { result in
                if let chat = byID[result.id], !result.hits.isEmpty || !matchingDrafts.contains(where: { $0.id == result.id }) {
                    rows(for: result, chat: chat)
                }
            }

            if !session.bookHits.isEmpty {
                Section("书架文档 (\(session.bookHits.count))") {
                    ForEach(session.bookHits) { hit in
                        Button {
                            onSelectBookHit?(hit)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Image(systemName: "book.closed.fill")
                                        .foregroundStyle(.teal)
                                    Text(verbatim: hit.bookTitle)
                                        .fontWeight(.semibold)
                                        .lineLimit(1)
                                    Text("·")
                                    Text(verbatim: hit.sectionTitle)
                                        .lineLimit(1)
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                Text(hit.excerpt.highlighted)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(3)
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func rows(for result: ConversationSearchResult, chat: Conversation) -> some View {
        Section(chat.title) {
            if result.matchesDetails && !matchingDrafts.contains(where: { $0.id == chat.id }) {
                if let onSelectConversation {
                    Button {
                        onSelectConversation(chat)
                    } label: {
                        Label("打开对话", systemImage: "bubble.left.and.bubble.right")
                    }
                } else {
                    NavigationLink(value: chat) {
                        Label("打开对话", systemImage: "bubble.left.and.bubble.right")
                    }
                }
            }
            ForEach(result.hits) { hit in
                let route = ConversationMessageRoute(conversation: chat, messageID: hit.id)
                let rowLabel = VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(hit.speaker)
                        if let fieldBadge = hit.matchedField.badgeLabel {
                            Text(fieldBadge)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                        if hit.isOtherBranch { Label("其他分支", systemImage: "arrow.triangle.branch") }
                        Spacer()
                        Text(hit.createdAt, format: .dateTime.month().day())
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(hit.excerpt.highlighted)
                        .font(.subheadline)
                        .lineLimit(3)
                }
                if let onSelectRoute {
                    Button {
                        onSelectRoute(route)
                    } label: {
                        rowLabel
                    }
                    .buttonStyle(.plain)
                } else {
                    NavigationLink(value: route) {
                        rowLabel
                    }
                }
            }
        }
    }
}

extension SearchExcerpt {
    var highlighted: AttributedString {
        if highlightTerms.count <= 1 {
            guard !match.isEmpty else { return AttributedString(fullSnippet) }
            var keyword = AttributedString(match)
            keyword.inlinePresentationIntent = .stronglyEmphasized
            keyword.backgroundColor = Color.accentColor.opacity(0.2)
            return AttributedString(before) + keyword + AttributedString(after)
        }
        let full = fullSnippet
        var result = AttributedString(full)
        let sortedTerms = highlightTerms.sorted { $0.count > $1.count }
        for term in sortedTerms where !term.isEmpty {
            var cursor = full.startIndex
            while cursor < full.endIndex,
                  let range = full.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: cursor..<full.endIndex) {
                if let attrRange = Range(range, in: result) {
                    result[attrRange].inlinePresentationIntent = .stronglyEmphasized
                    result[attrRange].backgroundColor = Color.accentColor.opacity(0.2)
                }
                cursor = range.upperBound
            }
        }
        return result
    }
}

struct BookSearchHitReaderSheet: View {
    let hit: BookSearchHit
    let onQuote: (ReadingCitation, Conversation?) throws -> Void
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @State private var pendingQuote: ReadingCitation?
    @State private var selectingConversation = false
    @State private var quoteError: String?
    @Environment(\.dismiss) private var dismiss
    @State private var readingRequest: ReadingRequest?
    @State private var readingPlace = BookReadingPlace()

    var body: some View {
        NavigationStack {
            BookOriginalView(
                volumeID: hit.volumeID,
                throughChapter: nil,
                request: $readingRequest,
                place: $readingPlace,
                openShelf: nil,
                quote: { citation in pendingQuote = citation; selectingConversation = true }
            )
            .navigationTitle(hit.bookTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $selectingConversation) {
                NavigationStack {
                    List {
                        Button("在新对话中提问") { select(nil) }
                        if !conversations.isEmpty {
                            Section("选择已有对话") {
                                ForEach(conversations) { chat in
                                    Button { select(chat) } label: { Text(verbatim: chat.title) }
                                }
                            }
                        }
                    }
                    .navigationTitle("将引文加入草稿")
                    .toolbar { ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { selectingConversation = false }
                    } }
                    .alert("无法更新对话记录", isPresented: Binding(
                        get: { quoteError != nil }, set: { if !$0 { quoteError = nil } }
                    )) { Button("好") { } } message: { Text(quoteError ?? "") }
                }
            }
            .onAppear {
                readingRequest = ReadingRequest(chapter: hit.chapterIndex, citation: hit.citation)
            }
        }
    }
    private func select(_ chat: Conversation?) {
        guard let pendingQuote else { return }
        do { try onQuote(pendingQuote, chat) }
        catch { quoteError = error.localizedDescription }
    }

}

struct ConversationSearchDestination: View {
    let route: ConversationMessageRoute
    let onOpenConversation: (Conversation) -> Void
    @Environment(AppEnvironment.self) private var injectedAppEnvironment: AppEnvironment?
    @Environment(\.modelContext) private var context
    @State private var switchError: String?
    @State private var enteredChat = false

    var body: some View {
        let chat = route.conversation
        if enteredChat || ConversationTree.activeMessages(in: chat).contains(where: { $0.id == route.messageID }) {
            ChatDetailView(conversation: chat, initialMessageID: route.messageID,
                           onOpenConversation: onOpenConversation)
                .onAppear { enteredChat = true }
        } else if let target = chat.messages.first(where: { $0.id == route.messageID }) {
            let path = ConversationTree.activeMessages(in: chat, endingAt: target.id)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 18) {
                        ForEach(path) { message in
                            MessageRowView(message: message)
                                .id(message.id)
                        }
                    }
                    .padding()
                }
                .task(id: target.id) { proxy.scrollTo(target.id, anchor: .top) }
            }
            .navigationTitle("其他分支")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                Button("在此分支继续") {
                    do {
                        try ConversationTree.saveBranchSwitch(to: target, in: chat, context: context)
                    } catch {
                        switchError = error.localizedDescription
                    }
                }
                .disabled((injectedAppEnvironment ?? .shared).sessionStore.isGenerating(in: chat.id))
                .buttonStyle(.borderedProminent)
                .padding(8)
                .frame(maxWidth: .infinity)
                .background(.bar)
            }
            .alert("无法更新对话记录", isPresented: Binding(get: { switchError != nil }, set: { if !$0 { switchError = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(switchError ?? "") }
        } else {
            ContentUnavailableView("未找到匹配消息", systemImage: "magnifyingglass")
        }
    }
}
