import SwiftUI

struct ConversationSearchSheet: View {
    let conversation: Conversation
    let timeline: ConversationTimelineSnapshot
    let anchor: UUID?
    @State private var showsDirectory = false
    let onSelectMessage: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var onlyBookmarked = false

    var body: some View {
        if showsDirectory {
            QuestionDirectorySheet(conversation: conversation, jump: onSelectMessage)
        } else { findMessages }
    }

    private var findMessages: some View {
        NavigationStack {
            List {
                let messages = timeline.activeMessages
                let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let adjacent = Self.neighboringQuestions(in: messages, at: anchor)
                Section("按提问跳转") {
                    Button { showsDirectory = true } label: { Label("问题目录", systemImage: "list.number") }
                    HStack {
                        questionButton("上一问", icon: "chevron.backward", target: adjacent.previous, key: .leftArrow)
                        Spacer()
                        questionButton("下一问", icon: "chevron.forward", target: adjacent.next, key: .rightArrow)
                    }
                    .buttonStyle(.borderless)
                }
                Section {
                    Toggle("仅显示已收藏消息", isOn: $onlyBookmarked)
                }

                if !keyword.isEmpty || onlyBookmarked {
                    MessageSearchSection(messages: messages, query: keyword, bookmarksOnly: onlyBookmarked) { id in
                        onSelectMessage(id)
                        dismiss()
                    }
                } else {
                    let prompts = timeline.promptMilestones
                    if prompts.isEmpty {
                        ContentUnavailableView(
                            String(localized: "输入关键词查找消息"),
                            systemImage: "magnifyingglass",
                            description: Text("支持按内容关键词检索，或开启上方「仅显示已收藏消息」。")
                        )
                    } else {
                        Section("问题目录 (\(prompts.count))") {
                            ForEach(prompts) { question in
                                Button {
                                    onSelectMessage(question.id)
                                    dismiss()
                                } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        Text("\(question.index + 1)")
                                            .font(.caption2.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(minWidth: 20, alignment: .trailing)
                                        Text(verbatim: question.preview)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                    }
                                    .padding(.vertical, 2)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "在当前会话中搜索")
            .navigationTitle("会话内查找与收藏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
    private func questionButton(_ title: LocalizedStringKey, icon: String, target: UUID?, key: KeyEquivalent) -> some View {
        Button {
            if let target { onSelectMessage(target); dismiss() }
        } label: { Label(title, systemImage: icon) }
            .keyboardShortcut(key, modifiers: [.command, .option])
            .accessibilityLabel(Text(title))
            .disabled(target == nil)
    }

    static func neighboringQuestions(in messages: [ChatMessage], at anchor: UUID?) -> (previous: UUID?, next: UUID?) {
        let index = messages.firstIndex { $0.id == anchor } ?? messages.endIndex
        let question = ChatTopicScrubberView.PromptMilestone.isQuestion
        let previous = messages[..<index].last(where: question)?.id
        let next = index < messages.endIndex ? messages[(index + 1)...].first(where: question)?.id : nil
        return (previous, next)
    }

}

/// Shared by the modal search and the docked iPad outline.
struct MessageSearchSection: View {
    let messages: [ChatMessage]
    let query: String
    let bookmarksOnly: Bool
    var inspectorAccent: Color?
    let select: (UUID) -> Void

    private struct Request: Equatable {
        let query: String
        let bookmarksOnly: Bool
        let rows: [MessageSearchText]
    }

    @State private var completed: Request?
    @State private var snapshot = MessageSearchText.Snapshot()
    @State private var matches: [MessageSearchText.Match] = []

    var body: some View {
        let request = Request(query: query, bookmarksOnly: bookmarksOnly, rows: snapshot.read(messages))
        if completed != request {
            ProgressView("正在搜索…")
                .task(id: request) {
                    do {
                        if !query.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
                        let found = try await MessageSearchText.matches(in: request.rows, query: query, bookmarksOnly: bookmarksOnly)
                        try Task.checkCancellation()
                        matches = found
                        completed = request
                    } catch is CancellationError { }
                    catch { assertionFailure(String(describing: error)) }
                }
        } else if matches.isEmpty {
            ContentUnavailableView(
                query.isEmpty ? String(localized: "暂无收藏消息") : String(localized: "未找到匹配消息"),
                systemImage: bookmarksOnly ? "bookmark" : "magnifyingglass",
                description: Text(query.isEmpty
                                  ? String(localized: "长按或点击消息收藏按钮即可将重要回答加入收藏。")
                                  : String(localized: "尝试更换关键词，或关闭收藏筛选。"))
            )
        } else {
            Section("匹配结果 (\(matches.count))") {
                ForEach(matches) { match in
                    if messages.indices.contains(match.index), messages[match.index].id == match.id {
                        row(messages[match.index], match: match)
                    }
                }
            }
        }
    }

    private func row(_ message: ChatMessage, match: MessageSearchText.Match) -> some View {
        Button { select(message.id) } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(message.role == .user ? String(localized: "提问") : ArenaSynthesis.visibleSpeakerName(for: message))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(message.role == .user ? inspectorAccent ?? Color.accentColor : .secondary)
                    if message.isBookmarked || message.assistanceMetadata.isBookmarked {
                        Image(systemName: "bookmark.fill").font(.caption2).foregroundStyle(DS.StatusText.warning)
                    }
                    Spacer()
                    Text(message.createdAt, format: .dateTime.month().day().hour().minute())
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                Text(match.excerpt?.highlighted ?? AttributedString(message.content.isEmpty
                    ? message.attachments.map(\.fileName).joined(separator: ", ") : message.content))
                    .font(inspectorAccent == nil ? .subheadline : .caption)
                    .foregroundStyle(.primary)
                    .lineLimit(3)
            }
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}
