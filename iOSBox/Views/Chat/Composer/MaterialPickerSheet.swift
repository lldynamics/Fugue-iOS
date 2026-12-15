import NaturalLanguage
import SwiftUI
import SwiftData
import FugueCore
import FuguePersistence

/// Search local, visible text only. Suggestions are never automatically appended.
enum RelatedMaterials {
    static func terms(_ query: String) -> [String] {
        let value = String(query.prefix(512)).lowercased()
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = value
        var seen = Set<String>()
        let ignored: Set<String> = [
            "这个", "那个", "如何", "什么", "为什么", "可以", "帮我", "一个", "一下", "这些", "那些", "如果", "因为", "所以", "然后", "但是", "或者", "就是", "已经",
            "the", "for", "how", "what", "and", "about", "actually", "really", "something", "different", "probably", "everything",
            "please", "could", "would", "should", "there", "their", "these", "those", "where", "which", "because", "through", "before", "after"
        ]
        let words = tokenizer.tokens(for: value.startIndex..<value.endIndex).map { String(value[$0]) }
            .filter { $0.count >= 2 && !ignored.contains($0) && seen.insert($0).inserted }
        return Array(words.enumerated().sorted {
            $0.element.count == $1.element.count ? $0.offset < $1.offset : $0.element.count > $1.element.count
        }.prefix(5).map(\.element))
    }

    @concurrent
    static func rank(_ items: [SavedLibraryItem], terms: [String]) async throws -> [SavedLibraryItem] {
        guard !terms.isEmpty else { return [] }
        var scores: [(SavedLibraryItem, Int)] = []
        for item in items {
            try Task.checkCancellation()
            let score = terms.reduce(0) { sum, word in
                sum + (item.sourceLabel.localizedStandardContains(word) ? 2 : 0)
                    + (item.text.localizedStandardContains(word) || item.annotation.localizedStandardContains(word) ? 1 : 0)
            }
            if score > 0 { scores.append((item, score)) }
        }
        return Array(scores.sorted {
            $0.1 == $1.1 ? $0.0.date > $1.0.date : $0.1 > $1.1
        }.prefix(12).map(\.0))
    }

    private static func matchRange(for keyword: String, in content: String) -> Range<String.Index>? {
        if let direct = content.range(of: keyword, options: [.caseInsensitive, .diacriticInsensitive]) {
            return direct
        }
        let tokens = keyword.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count > 1 else { return nil }
        var earliest: Range<String.Index>?
        for token in tokens {
            guard let range = content.range(of: token, options: [.caseInsensitive, .diacriticInsensitive]) else {
                return nil
            }
            if let current = earliest {
                if range.lowerBound < current.lowerBound { earliest = range }
            } else {
                earliest = range
            }
        }
        return earliest
    }

    @MainActor
    static func priorMessages(for chat: Conversation, keyword: String, context: ModelContext,
                              limit: Int = 20) async throws -> [ChatMaterial] {
        guard !keyword.isEmpty, chat.activeBookFriend == nil, !chat.isGroupMode,
              !AppLockController.shared.effectiveIsLocked() else { return [] }
        let request = HistorySearchQuery(text: keyword, scope: .conversations, includeReasoning: false)
        let hits = try await SearchRuntime.shared.historySearch.results(for: request, in: context.container)
        try Task.checkCancellation()
        guard !chat.isDeleted, !AppLockController.shared.effectiveIsLocked() else { return [] }
        let topHits = Array(hits.prefix(30))
        guard !topHits.isEmpty else { return [] }
        let convIDs = topHits.map(\.id)
        let fetchedConvs = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { convIDs.contains($0.id) }))
        let allowedConvs = Dictionary(uniqueKeysWithValues: fetchedConvs.filter { allows($0, for: chat) }.map { ($0.id, $0) })
        let candidatePairs: [(UUID, UUID)] = topHits.flatMap { hit -> [(UUID, UUID)] in
            guard allowedConvs[hit.id] != nil else { return [] }
            return hit.hits.prefix(2)
                .filter { $0.matchedField == .content && !$0.isOtherBranch }
                .map { (hit.id, $0.id) }
        }
        guard !candidatePairs.isEmpty else { return [] }
        let msgIDs = candidatePairs.map(\.1)
        let fetchedMsgs = try context.fetch(FetchDescriptor<ChatMessage>(predicate: #Predicate { msgIDs.contains($0.id) }))
        let msgsByID = Dictionary(uniqueKeysWithValues: fetchedMsgs.map { ($0.id, $0) })
        var found: [ChatMaterial] = []
        for (id, messageID) in candidatePairs {
            guard let source = allowedConvs[id],
                  let message = msgsByID[messageID],
                  message.conversation?.id == id, !message.isStreaming, !message.assistanceMetadata.isExcludedFromContext,
                  message.role == .user || message.role == .assistant,
                  let match = matchRange(for: keyword, in: message.content) else { continue }
            let origin = QuoteOrigin.message(conversationID: id, messageID: messageID)
            let label = SavedLibraryItem.quoteHeading(source.title)
            let content = message.content
            let start = content.index(match.lowerBound, offsetBy: -120, limitedBy: content.startIndex) ?? content.startIndex
            let end = content.index(match.upperBound, offsetBy: 200, limitedBy: content.endIndex) ?? content.endIndex
            let excerpt = (start == content.startIndex ? "" : "…") + String(content[start..<end]) +
                (end == content.endIndex ? "" : "…")
            found.append(.init(text: "《\(label)》 " + excerpt, origin: origin))
            if found.count >= limit { return found }
        }
        return found
    }

    @MainActor
    static func allows(_ candidate: Conversation, for chat: Conversation) -> Bool {
        !candidate.isDeleted && candidate.id != chat.id && chat.activeBookFriend == nil &&
        candidate.assistanceSettings.project?.id == chat.assistanceSettings.project?.id &&
        !candidate.isGroupMode && candidate.activeBookFriend == nil && candidate.assistanceSettings.privatePersona == nil
    }
}

struct MaterialPickerSheet: View {
    let chat: Conversation
    let draft: ChatDraftState
    let open: ((QuoteOrigin) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query(filter: #Predicate<ChatMessage> { $0.isBookmarked && !$0.isContextDivider },
           sort: \ChatMessage.createdAt, order: .reverse) private var bookmarks: [ChatMessage]
    @Query(sort: \ReadingAnnotation.updatedAt, order: .reverse) private var notes: [ReadingAnnotation]
    @State private var query = ""
    @State private var results: [ChatMaterial] = []
    @State private var selected: [ChatMaterial]
    @State private var original: [ChatMaterial]
    @State private var working = false
    @State private var error: String?
    @State private var pendingOrigin: QuoteOrigin?
    @State private var showingRecent = false

    init(chat: Conversation, draft: ChatDraftState, open: ((QuoteOrigin) -> Void)?) {
        self.chat = chat
        self.draft = draft
        self.open = open
        _selected = State(initialValue: draft.materials)
        _original = State(initialValue: draft.materials)
    }

    var body: some View {
        NavigationStack {
            List {
                if !selected.isEmpty {
                    Section("本次引用（\(selected.count)）") {
                        ForEach(selected, id: \.self) { item in
                            let index = selected.firstIndex(of: item)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: item.text).font(.callout)
                                HStack {
                                    if let origin = item.origin, open != nil {
                                        Button("查看出处") { pendingOrigin = origin; dismiss() }
                                            .frame(minHeight: DS.TouchTarget.minimum)
                                            .contentShape(Rectangle())
                                    }
                                    Spacer()
                                    Button {
                                        if let i = selected.firstIndex(of: item), i > 0 { selected.swapAt(i - 1, i) }
                                    } label: {
                                        Label("上移", systemImage: "arrow.up").labelStyle(.iconOnly)
                                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                                            .contentShape(Rectangle())
                                    }.disabled(index == nil || index == 0)
                                    Button {
                                        if let i = selected.firstIndex(of: item), i + 1 < selected.count { selected.swapAt(i + 1, i) }
                                    } label: {
                                        Label("下移", systemImage: "arrow.down").labelStyle(.iconOnly)
                                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                                            .contentShape(Rectangle())
                                    }.disabled(index == nil || index == selected.count - 1)
                                    Button {
                                        selected.removeAll { $0 == item }
                                    } label: {
                                        Label("移除引用", systemImage: "minus.circle").labelStyle(.iconOnly)
                                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                                            .contentShape(Rectangle())
                                    }
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
                if let project = chat.assistanceSettings.project, !project.notes.isEmpty {
                    Section("项目笔记") {
                        ForEach(project.noteMaterials, id: \.self) { item in
                            candidate(item)
                        }
                    }
                }
                Section {
                    if working { ProgressView() }
                    ForEach(results, id: \.self) { item in candidate(item) }
                    if !working && results.isEmpty { Text("没有相关资料").foregroundStyle(DS.Surface.inkSecondary) }
                } header: {
                    if showingRecent { Text("已保存资料", tableName: "SavedLibrary") }
                    else { Text(query.isEmpty ? "根据当前话题推荐" : "匹配的资料") }
                } footer: {
                    Text("仅在本机匹配其他对话、收藏和书摘，项目内只查本项目。选中后预览节选，点应用加入草稿，最多 8 条。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("关联资料")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索对话和摘录")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        do {
                            guard draft.materials == original else { throw ChatMaterial.Failure.changed }
                            try draft.replaceMaterials(selected)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }.accessibilityIdentifier("materials.apply")
                }
            }
            .task(id: query) { await refresh() }
            .alert("无法更新资料", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("好") { error = nil }
            } message: { Text(verbatim: error ?? "") }
        }
        .onDisappear { if let pendingOrigin { open?(pendingOrigin) } }
    }

    private func candidate(_ item: ChatMaterial) -> some View {
        let added = selected.contains(item)
        return Button {
            if added { selected.removeAll { $0 == item } }
            else if selected.count < ChatMaterial.maximum { selected.append(item) }
            else { error = ChatMaterial.Failure.limit.localizedDescription }
        } label: {
            HStack {
                Image(systemName: added ? "checkmark.circle.fill" : "circle")
                Text(verbatim: item.text).lineLimit(4).foregroundStyle(.primary)
            }
        }
        .accessibilityAddTraits(added ? .isSelected : [])
        .accessibilityIdentifier("materials.candidate")
    }

    private func refresh() async {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let automatic = keyword.isEmpty
        results = []
        showingRecent = false
        working = true
        defer { if !Task.isCancelled { working = false } }
        do {
            if !automatic { try await Task.sleep(for: .milliseconds(230)) }
            let topic = draft.hasText ? draft.text : chat.lastMessagePreview
            let terms = RelatedMaterials.terms(topic)
            let project = chat.assistanceSettings.project
            var saved = bookmarks.compactMap { message -> SavedLibraryItem? in
                guard let source = message.conversation, RelatedMaterials.allows(source, for: chat),
                      !message.isStreaming, !message.assistanceMetadata.isExcludedFromContext else { return nil }
                return SavedLibraryItem(message: message)
            }
            let allowed = chat.readingChapterLimits
            saved += notes.compactMap { note in
                let item = note.snapshot
                if let project, !project.bookIDs.contains(item.volumeID) { return nil }
                if let friend = chat.activeBookFriend, friend.bookID != item.volumeID { return nil }
                if let limit = allowed[item.volumeID], item.chapterIndex > limit { return nil }
                return SavedLibraryItem(note: item)
            }
            let snapshot = SavedLibrarySnapshot(saved.filter(\.canQuote))
            let matches = automatic ? try await RelatedMaterials.rank(snapshot.items, terms: terms)
                                    : try await snapshot.search(keyword)
            try Task.checkCancellation()
            var found = matches.prefix(40).map(\.material)
            let queries = automatic ? Array(terms.prefix(3)) : [keyword]
            if chat.activeBookFriend == nil {
                for search in queries where !search.isEmpty {
                    let prior = try await RelatedMaterials.priorMessages(for: chat, keyword: search, context: context)
                    for item in prior where !found.contains(where: { $0.origin == item.origin }) {
                        found.append(item)
                    }
                    if found.count >= 40 { break }
                }
            }
            if automatic && found.isEmpty { showingRecent = true; found = snapshot.items.prefix(12).map(\.material) }
            try Task.checkCancellation()
            results = found
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

extension ChatProject {
    var noteMaterials: [ChatMaterial] {
        var remainder = notes[...]
        var result: [ChatMaterial] = []
        while !remainder.isEmpty && result.count < ChatMaterial.maximum {
            let part = remainder.prefix(ChatQuote.limit)
            if !part.allSatisfy(\.isWhitespace) { result.append(.init(text: String(part), origin: nil)) }
            remainder = remainder.dropFirst(part.count)
        }
        return result
    }
}

/// Delay local lookup until typing pauses. Do not put a previous reply on screen
/// or in a request until the user asks to inspect it.
struct RelatedMaterialHint: View {
    let chat: Conversation
    let text: String
    let show: () -> Void
    @Environment(\.modelContext) private var context
    @State private var matchingText: String?

    var body: some View {
        Group {
            if matchingText == text {
                Button(action: show) {
                    Label("关联资料", systemImage: "link")
                        .labelStyle(.iconOnly)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(AppPreferences.shared.accentTheme.readableText)
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chatComposer.relatedHint")
            } else { Color.clear.frame(width: 0, height: 0) }
        }
        .task(id: text) {
            matchingText = nil
            guard text.utf8.count >= 4, text.utf8.count <= 2048, !text.hasPrefix("/") else { return }
            do {
                try await Task.sleep(for: .milliseconds(780))
                let terms = RelatedMaterials.terms(text)
                for term in terms.prefix(3) {
                    let prior = try await RelatedMaterials.priorMessages(for: chat, keyword: term, context: context, limit: 1)
                    try Task.checkCancellation()
                    if !prior.isEmpty {
                        matchingText = text
                        break
                    }
                }
            } catch { /* Suggestions never block composing. Manual search remains available. */ }
        }
    }
}
