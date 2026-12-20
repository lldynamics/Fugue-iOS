import SwiftUI
import SwiftData
import FugueCore
import FuguePersistence

private func optionalErrorBinding(_ error: Binding<String?>) -> Binding<Bool> {
    Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })
}

struct ConversationMessageRoute: Hashable {
    let conversation: Conversation
    let messageID: UUID
    var requestID: UUID? = nil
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
            let matchingDraftIDs = Set(matchingDrafts.map(\.id))
            ForEach(session.results) { result in
                let isDraftMatched = matchingDraftIDs.contains(result.id)
                if let chat = byID[result.id], !result.hits.isEmpty || !isDraftMatched {
                    rows(for: result, chat: chat, isDraftMatched: isDraftMatched)
                }
            }

            if !session.bookHits.isEmpty {
                Section("书架文档 (\(session.bookHits.count))") {
                    ForEach(session.bookHits) { hit in
                        Button { onSelectBookHit?(hit) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Image(systemName: "book.closed.fill").foregroundStyle(AppPreferences.shared.accentTheme.readableText)
                                    Text(verbatim: hit.bookTitle).fontWeight(.semibold).lineLimit(1)
                                    Text("·")
                                    Text(verbatim: hit.sectionTitle).lineLimit(1)
                                }
                                .font(.caption).foregroundStyle(.secondary)
                                Text(hit.excerpt.highlighted).font(.subheadline).foregroundStyle(.primary).lineLimit(3)
                            }
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func rows(for result: ConversationSearchResult, chat: Conversation, isDraftMatched: Bool) -> some View {
        Section(chat.title) {
            if result.matchesDetails && !isDraftMatched {
                let openLabel = Label("打开对话", systemImage: "bubble.left.and.bubble.right")
                if let onSelectConversation {
                    Button { onSelectConversation(chat) } label: { openLabel }
                } else {
                    NavigationLink(value: chat) { openLabel }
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
                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                .contentShape(Rectangle())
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
        let highlightColor = Color.accentColor.opacity(0.2)
        if highlightTerms.count <= 1 {
            guard !match.isEmpty else { return AttributedString(fullSnippet) }
            var keyword = AttributedString(match)
            keyword.inlinePresentationIntent = .stronglyEmphasized
            keyword.backgroundColor = highlightColor
            return AttributedString(before) + keyword + AttributedString(after)
        }
        let full = fullSnippet
        var result = AttributedString(full)
        for term in highlightTerms.sorted(by: { $0.count > $1.count }) where !term.isEmpty {
            var cursor = full.startIndex
            while cursor < full.endIndex,
                  let range = full.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: cursor..<full.endIndex) {
                if let attrRange = Range(range, in: result) {
                    result[attrRange].inlinePresentationIntent = .stronglyEmphasized
                    result[attrRange].backgroundColor = highlightColor
                }
                cursor = range.upperBound
            }
        }
        return result
    }
}

extension ConversationListView {
    func prepareBookQuote(_ hit: BookSearchHit, citation: ReadingCitation, existing: Conversation?) throws -> Conversation {
        let chat = existing ?? newDraft()
        let draft = ChatDraftStore.shared.state(for: chat.id)
        do {
            try draft.addReadingCitation(citation, previewMatch: hit.citation == citation ? hit.excerpt.match : nil)
            if existing == nil {
                modelContext.insert(chat)
                try modelContext.save()
            }
            return chat
        } catch {
            if existing == nil {
                if chat.modelContext != nil { modelContext.delete(chat) }
                try? ChatDraftStore.shared.remove(chat.id)
            }
            throw error
        }
    }
}

struct BookSearchHitReader: View {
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
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        .sheet(isPresented: $selectingConversation) {
            NavigationStack {
                let writable = conversations.filter { !$0.isDeleted && !$0.isGroupMode }
                List {
                    if let pendingQuote {
                        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                            Text(verbatim: pendingQuote.quoteHeading)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DS.Surface.inkSecondary)
                            Text(verbatim: pendingQuote.excerpt).lineLimit(3)
                        }
                        .listRowBackground(DS.Surface.card)
                    }
                    Button { select(nil) } label: {
                        Label("在新对话中提问", systemImage: "square.and.pencil")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                    }
                    .buttonStyle(.borderedProminent)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: DS.Spacing.sm, leading: 0, bottom: 0, trailing: 0))
                    if !writable.isEmpty {
                        Section("选择已有对话") {
                            ForEach(writable) { chat in
                                Button { select(chat) } label: { destinationLabel(chat) }
                                    .buttonStyle(.plain)
                                    .listRowBackground(DS.Surface.card)
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .background(DS.Surface.canvas)
                .task { await ChatDraftStore.shared.loadInboxPreviews() }
                .navigationTitle("将引文加入草稿")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { selectingConversation = false } } }
                .alert("无法更新对话记录", isPresented: optionalErrorBinding($quoteError)) {
                    Button("好") { }
                } message: { Text(quoteError ?? "") }
            }
        }
        .onAppear { readingRequest = ReadingRequest(chapter: hit.chapterIndex, citation: hit.citation) }
    }

    private func destinationLabel(_ chat: Conversation) -> some View {
        let store = ChatDraftStore.shared
        let preview = store.previews[chat.id]
        let title = preview?.heading(for: chat) ?? chat.title
        let summary = preview?.summary ?? MarkdownPreviewText.strip(chat.lastMessagePreview)
        let date = store.draftDates[chat.id] ?? chat.updatedAt
        return VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
            Text(verbatim: title).font(.headline).lineLimit(2)
            if !summary.isEmpty && title != summary {
                Text(verbatim: summary).lineLimit(2).font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
            }
            HStack {
                if preview?.summary != nil { Text("待续草稿").foregroundStyle(AppPreferences.shared.accentTheme.readableText) }
                Text(date, format: .dateTime.month().day().hour().minute())
            }
            .font(.caption)
            .foregroundStyle(DS.Surface.inkSecondary)
        }
        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
        .contentShape(Rectangle())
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
    @State private var rowSheet: MessageRowSheet?
    @State private var rowAlert: ChatAlertItem?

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
                            MessageRowView(
                                message: message,
                                actions: MessageRowActions(
                                    onPresentSheet: { rowSheet = $0 },
                                    onPresentAlert: { rowAlert = $0 }
                                )
                            )
                                .id(message.id)
                        }
                    }
                    .padding()
                }
                .task(id: target.id) { proxy.scrollTo(target.id, anchor: .top) }
            }
            .modifier(MessageRowSheetHost(sheet: $rowSheet, alert: $rowAlert))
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
            .alert("无法更新对话记录", isPresented: optionalErrorBinding($switchError)) {
                Button("好", role: .cancel) {}
            } message: { Text(switchError ?? "") }
        } else {
            ContentUnavailableView("未找到匹配消息", systemImage: "magnifyingglass")
        }
    }
}
