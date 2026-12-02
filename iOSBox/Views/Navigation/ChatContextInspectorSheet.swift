import SwiftUI
import SwiftData

enum PadInspectorTab: String, CaseIterable, Identifiable {
    case overview
    case outline
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return String(localized: "概览")
        case .outline: return String(localized: "目录")
        case .settings: return String(localized: "参数")
        }
    }
}

/// Inline outline & in-conversation search tab hosted inside the iPad docked inspector.
struct ChatInspectorOutlineContent: View {
    let conversation: Conversation
    let messages: [ChatMessage]
    let onJumpToMessage: (UUID) -> Void
    let onOpenQuestionDirectory: () -> Void

    @Environment(\.modelContext) private var context
    @State private var query = ""
    @State private var onlyBookmarked = false
    @State private var matches: [MessageSearchText.Match] = []
    @State private var completedQuery: String = ""
    @State private var completedBookmarksOnly: Bool = false
    @State private var preferences = AppPreferences.shared

    private var theme: DS.AccentTheme { preferences.accentTheme }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isFiltering: Bool { !trimmedQuery.isEmpty || onlyBookmarked }

    private struct SearchKey: Equatable {
        let query: String
        let bookmarksOnly: Bool
        let count: Int
        let lastID: UUID?
    }

    var body: some View {
        let questions = ChatTopicScrubberView.PromptMilestone.questions(in: messages)
        let siblings = ConversationTree.branchSiblingsMap(in: conversation)
        let otherBranchCount = max(0, conversation.messages.count - messages.count)
        let searchKey = SearchKey(
            query: trimmedQuery,
            bookmarksOnly: onlyBookmarked,
            count: messages.count,
            lastID: messages.last?.id
        )

        List {
            Section {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    TextField("在当前会话中搜索", text: $query)
                        .font(.subheadline)
                        .textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .accessibilityLabel("清除搜索")
                    }
                }
                Toggle("仅显示已收藏消息", isOn: $onlyBookmarked)
                    .font(.subheadline)
            }

            if isFiltering {
                if completedQuery != trimmedQuery || completedBookmarksOnly != onlyBookmarked {
                    ProgressView("正在搜索…")
                } else if matches.isEmpty {
                    ContentUnavailableView(
                        onlyBookmarked && trimmedQuery.isEmpty ? String(localized: "暂无收藏消息") : String(localized: "未找到匹配消息"),
                        systemImage: onlyBookmarked ? "bookmark" : "magnifyingglass"
                    )
                    .listRowBackground(Color.clear)
                } else {
                    Section("匹配结果 (\(matches.count))") {
                        let byID = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
                        ForEach(matches) { match in
                            if let msg = byID[match.id] {
                                Button {
                                    onJumpToMessage(msg.id)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(msg.role == .user
                                                 ? String(localized: "提问")
                                                 : ArenaSynthesis.visibleSpeakerName(for: msg))
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(msg.role == .user ? theme.readableText : .secondary)
                                            if msg.assistanceMetadata.isBookmarked {
                                                Image(systemName: "bookmark.fill")
                                                    .font(.caption2)
                                                    .foregroundStyle(DS.StatusText.warning)
                                            }
                                            Spacer()
                                            Text(msg.createdAt, format: .dateTime.month().day().hour().minute())
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                        Text(match.excerpt?.highlighted ?? AttributedString(msg.content))
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                            .lineLimit(3)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                            }
                        }
                    }
                }
            } else {
                if questions.isEmpty {
                    Section("问题目录") {
                        Text("发出提问后，这里会按顺序列出本会话的问题大纲。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section("问题目录 (\(questions.count))") {
                        ForEach(questions) { question in
                            Button {
                                onJumpToMessage(question.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: DS.Spacing.xs) {
                                        Text("第 \(question.index + 1) 问")
                                            .font(.caption2.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(theme.readableText)
                                        if let variants = siblings[question.id], variants.count > 1 {
                                            DSBadge(text: String(localized: "\(variants.count) 个分支"), icon: "arrow.triangle.branch", style: .neutral)
                                        }
                                    }
                                    Text(verbatim: question.preview)
                                        .font(.footnote)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                        }
                    }
                }

                if otherBranchCount > 0 {
                    Section {
                        Button(action: onOpenQuestionDirectory) {
                            Label("查看其他分支（\(otherBranchCount) 条节点）", systemImage: "arrow.triangle.branch")
                                .font(.footnote.weight(.medium))
                        }
                        .hoverEffect(.highlight)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .task(id: searchKey) {
            guard isFiltering else {
                matches = []
                completedQuery = ""
                completedBookmarksOnly = false
                return
            }
            if !trimmedQuery.isEmpty {
                try? await Task.sleep(for: .milliseconds(160))
            }
            guard !Task.isCancelled else { return }
            let found = (try? await MessageSearchText.matches(
                in: messages.map(MessageSearchText.init),
                query: trimmedQuery,
                bookmarksOnly: onlyBookmarked
            )) ?? []
            guard !Task.isCancelled else { return }
            matches = found
            completedQuery = trimmedQuery
            completedBookmarksOnly = onlyBookmarked
        }
    }
}

/// Inline prompt & sampling parameter editor hosted inside the iPad docked inspector.
struct ChatInspectorSettingsContent: View {
    @Bindable var conversation: Conversation
    let onOpenFullSettings: () -> Void

    @Query(sort: \AssistantPreset.sortOrder) private var presets: [AssistantPreset]
    @State private var preferences = AppPreferences.shared

    private var theme: DS.AccentTheme { preferences.accentTheme }

    var body: some View {
        List {
            if !presets.isEmpty && !conversation.isGroupMode {
                Section("一键套用助手角色") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DS.Spacing.xs) {
                            ForEach(presets) { preset in
                                let active = conversation.assistantID == preset.id
                                Button {
                                    conversation.applyPreset(preset)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(preset.iconEmoji)
                                        Text(preset.name)
                                            .font(.caption.weight(.medium))
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(active ? theme.softFill : DS.Surface.subtle, in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(
                                            active ? theme.tintColor : DS.Surface.hairline,
                                            lineWidth: 1
                                        )
                                    )
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("系统提示词 (System Prompt)") {
                TextField("输入系统提示词（System Prompt）…", text: $conversation.systemPrompt, axis: .vertical)
                    .font(.footnote)
                    .lineLimit(3...8)
            }

            Section("采样与上下文") {
                Toggle("自定义温度 (Temperature)", isOn: $conversation.useCustomTemperature)
                    .font(.subheadline)
                if conversation.useCustomTemperature {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Temperature")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(conversation.temperature, format: .number.precision(.fractionLength(2)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(theme.readableText)
                        }
                        Slider(value: $conversation.temperature, in: 0...2, step: 0.05)
                    }
                }

                Picker("历史上下文轮数", selection: $conversation.contextMessageLimit) {
                    ForEach(ContextLimitOptions.values(including: conversation.contextMessageLimit), id: \.self) { value in
                        Text(ContextLimitOptions.label(for: value)).tag(value)
                    }
                }
                .font(.subheadline)
            }

            if !conversation.isGroupMode {
                Section("推理预算") {
                    Toggle("启用深度思考链", isOn: $conversation.enableThinking)
                        .font(.subheadline)
                    if conversation.enableThinking {
                        Picker("思考预算", selection: $conversation.thinkingBudgetTokens) {
                            Text("2K").tag(2048)
                            Text("8K").tag(8192)
                            Text("16K").tag(16384)
                            Text("32K").tag(32768)
                        }
                        .pickerStyle(.segmented)
                    }
                }
            }

            Section {
                Button(action: onOpenFullSettings) {
                    Label("打开完整高级参数设置…", systemImage: "slider.horizontal.3")
                        .font(.footnote.weight(.medium))
                }
                .hoverEffect(.highlight)
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
    }
}

/// Reusable inspector body used both inside iPad's native `.inspector(isPresented:)`
/// panel and inside iPhone's modal `ChatContextInspectorSheet`.
struct ChatContextInspectorContent: View {
    @Bindable var conversation: Conversation
    let providers: [ProviderConfig]
    @Binding var omitKnowledgeOnce: Bool
    var onDismissIfModal: (() -> Void)? = nil
    let onOpenModelPicker: () -> Void
    let onOpenKnowledgePicker: () -> Void
    let onOpenFullSettings: () -> Void
    let onOpenCitation: (ReadingCitation) -> Void

    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @Query private var conversationRecords: [RequestRecord]
    @State private var preferences = AppPreferences.shared

    init(
        conversation: Conversation,
        providers: [ProviderConfig],
        omitKnowledgeOnce: Binding<Bool>,
        onDismissIfModal: (() -> Void)? = nil,
        onOpenModelPicker: @escaping () -> Void,
        onOpenKnowledgePicker: @escaping () -> Void,
        onOpenFullSettings: @escaping () -> Void,
        onOpenCitation: @escaping (ReadingCitation) -> Void
    ) {
        self.conversation = conversation
        self.providers = providers
        self._omitKnowledgeOnce = omitKnowledgeOnce
        self.onDismissIfModal = onDismissIfModal
        self.onOpenModelPicker = onOpenModelPicker
        self.onOpenKnowledgePicker = onOpenKnowledgePicker
        self.onOpenFullSettings = onOpenFullSettings
        self.onOpenCitation = onOpenCitation
        let convID = conversation.id
        _conversationRecords = Query(filter: #Predicate<RequestRecord> { $0.conversationID == convID })
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var activeMessages: [ChatMessage] {
        ConversationTree.activeMessages(in: conversation)
    }

    private var boundBooks: [BookVolume] {
        let ids = Set(conversation.assistanceSettings.knowledgeVolumeIDs)
        return books.filter { ids.contains($0.id) }
    }

    private var latestSources: [ReadingCitation] {
        guard let last = activeMessages.last(where: { $0.role == .assistant && !$0.isStreaming }) else { return [] }
        return ReadingReferences(knowledge: last.assistanceMetadata.knowledgeEvidence,
                                 book: last.assistanceMetadata.bookReply,
                                 friend: conversation.activeBookFriend,
                                 limits: conversation.readingChapterLimits).sources
    }

    private var totalPromptTokens: Int {
        activeMessages.compactMap(\.promptTokens).reduce(0) { LLMUsage.saturatedSum($0, $1) }
    }

    private var totalCompletionTokens: Int {
        activeMessages.compactMap(\.completionTokens).reduce(0) { LLMUsage.saturatedSum($0, $1) }
    }

    private var totalCachedTokens: Int {
        activeMessages.compactMap(\.cachedTokens).reduce(0) { LLMUsage.saturatedSum($0, $1) }
    }

    var body: some View {
        List {
            if !latestSources.isEmpty {
                Section("最近回答实际使用的资料") {
                    ForEach(latestSources, id: \.number) { source in
                        ReadingCitationButton(citation: source) { citation in
                            onDismissIfModal?()
                            onOpenCitation(citation)
                        }
                    }
                }
            }

            Section("当前模型与路由") {
                if conversation.isGroupMode {
                    LabeledContent("会话模式", value: String(localized: "圆桌群聊 (\(conversation.activeGroupMembers.count) 人)"))
                } else if conversation.isArenaMode {
                    Button {
                        onDismissIfModal?()
                        onOpenModelPicker()
                    } label: {
                        HStack {
                            Label("并发对比模型", systemImage: "square.split.2x1")
                            Spacer()
                            Text("\(conversation.arenaTargets.count) 个模型")
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .foregroundStyle(.primary)
                } else {
                    Button {
                        onDismissIfModal?()
                        onOpenModelPicker()
                    } label: {
                        HStack {
                            Label("主回答模型", systemImage: "cpu")
                            Spacer()
                            Text(conversation.primaryTarget?.modelDisplayName ?? String(localized: "未选择"))
                                .foregroundStyle(theme.readableText)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .foregroundStyle(.primary)

                    ModelRoutingLink(conversation: conversation)
                }
            }

            if conversation.activeBookFriend == nil {
                Section("挂载参考知识库") {
                    if boundBooks.isEmpty {
                        Text("暂未绑定本地书架文档")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(boundBooks) { book in
                            Label(book.title, systemImage: "book.closed.fill")
                                .font(.footnote)
                                .foregroundStyle(.primary)
                        }
                        Toggle("下一条提问临时跳过知识库", isOn: $omitKnowledgeOnce)
                    }

                    Button {
                        onDismissIfModal?()
                        onOpenKnowledgePicker()
                    } label: {
                        Label("管理绑定书目 (\(boundBooks.count))", systemImage: "books.vertical")
                            .fontWeight(.medium)
                    }
                }
            }

            if !conversation.isGroupMode {
                Section("推演与辅助能力") {
                    Toggle("启用深度思考链", isOn: $conversation.enableThinking)
                    if !conversation.isArenaMode {
                        Toggle("启用智能工具", isOn: $conversation.assistanceSettings.enableAgentTools)
                    }
                    Toggle("服务商原生联网 Grounding", isOn: $conversation.assistanceSettings.enableNativeGrounding)
                    Toggle("携带个人长期记忆", isOn: $conversation.assistanceSettings.usePersonalMemory)
                }
            }

            Section("本会话脉络与 Token 统计") {
                LabeledContent("当前分支消息数", value: "\(activeMessages.count)")
                if conversation.messages.count > activeMessages.count {
                    LabeledContent("全部分支总节点", value: "\(conversation.messages.count)")
                }
                LabeledContent("累计输入 Token", value: totalPromptTokens.formatted())
                LabeledContent("累计输出 Token", value: totalCompletionTokens.formatted())
                if totalCachedTokens > 0 {
                    LabeledContent("累计缓存命中", value: totalCachedTokens.formatted())
                }
                if !conversationRecords.isEmpty {
                    LabeledContent("累计发起请求数", value: "\(conversationRecords.count)")
                    let modelRecords = conversationRecords.filter { $0.kind != .webSearch }
                    let sessionCosts = RequestLedger.costs(modelRecords)
                    if sessionCosts.isEmpty {
                        LabeledContent(
                            "本会话预估总费",
                            value: RequestLedger.costOverviewText(
                                totals: sessionCosts,
                                modelRecords: modelRecords,
                                requestCount: conversationRecords.count
                            )
                        )
                    } else {
                        ForEach(RequestLedger.sortedCurrencies(sessionCosts), id: \.self) { currency in
                            LabeledContent("本会话预估总费", value: RequestLedger.costText(sessionCosts[currency] ?? 0, currency: currency))
                        }
                        let missingCount = modelRecords.filter {
                            $0.status != .running && $0.status != .blocked && (!$0.hasModelPricing || $0.estimatedCost == nil)
                        }.count
                        if missingCount > 0 {
                            Text("缺少用量或单价：\(missingCount) 次（不按零费用计算）")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section {
                Button {
                    onDismissIfModal?()
                    onOpenFullSettings()
                } label: {
                    Label("打开完整系统提示词与采样参数…", systemImage: "slider.horizontal.3")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
    }
}

/// Unified Context Inspector sheet for compact screens.
struct ChatContextInspectorSheet: View {
    @Bindable var conversation: Conversation
    let providers: [ProviderConfig]
    @Binding var omitKnowledgeOnce: Bool
    let onOpenModelPicker: () -> Void
    let onOpenKnowledgePicker: () -> Void
    let onOpenFullSettings: () -> Void
    let onOpenCitation: (ReadingCitation) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ChatContextInspectorContent(
                conversation: conversation,
                providers: providers,
                omitKnowledgeOnce: $omitKnowledgeOnce,
                onDismissIfModal: { dismiss() },
                onOpenModelPicker: onOpenModelPicker,
                onOpenKnowledgePicker: onOpenKnowledgePicker,
                onOpenFullSettings: onOpenFullSettings,
                onOpenCitation: onOpenCitation
            )
            .navigationTitle("会话检视器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.medium)
                }
            }
        }
    }
}
