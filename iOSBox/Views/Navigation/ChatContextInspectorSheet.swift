import SwiftUI
import SwiftData
import FugueCore
import FuguePersistence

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
    let timeline: ConversationTimelineSnapshot
    let onJumpToMessage: (UUID) -> Void
    let onOpenQuestionDirectory: () -> Void

    @State private var query = ""
    @State private var onlyBookmarked = false
    @State private var preferences = AppPreferences.shared

    private var theme: DS.AccentTheme { preferences.accentTheme }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isFiltering: Bool { !trimmedQuery.isEmpty || onlyBookmarked }

    var body: some View {
        List {
            Section {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .accessibilityHidden(true)
                    TextField("在当前会话中搜索", text: $query,
                              prompt: Text("在当前会话中搜索").foregroundColor(DS.Surface.inputHint))
                        .font(.subheadline)
                        .textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .frame(minHeight: DS.TouchTarget.minimum)
                Toggle("仅显示已收藏消息", isOn: $onlyBookmarked)
                    .font(.subheadline)
            }

            if isFiltering {
                MessageSearchSection(messages: timeline.activeMessages, query: trimmedQuery, bookmarksOnly: onlyBookmarked,
                                     inspectorAccent: theme.readableText, select: onJumpToMessage)
            } else {
                let questions = timeline.promptMilestones
                let otherBranchCount = timeline.totalMessageCount - timeline.activeMessages.count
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
                                        if let variants = timeline.branchSiblingsByID[question.id], variants.count > 1 {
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
    }
}

/// Inline prompt & sampling parameter editor hosted inside the iPad docked inspector.
struct ChatInspectorSettingsContent: View {
    @Bindable var conversation: Conversation
    let onOpenFullSettings: () -> Void

    @State private var preferences = AppPreferences.shared

    private var theme: DS.AccentTheme { preferences.accentTheme }

    var body: some View {
        List {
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
/// panel and inside the compact modal sheet.
struct ChatContextInspectorContent: View {
    @Bindable var conversation: Conversation
    let timeline: ConversationTimelineSnapshot
    @Binding var omitKnowledgeOnce: Bool
    let modal: Bool
    @Environment(\.dismiss) private var dismiss
    let onOpenModelPicker: () -> Void
    let onOpenKnowledgePicker: () -> Void
    let onOpenFullSettings: () -> Void
    let onOpenCitation: (ReadingCitation) -> Void

    @Query private var boundBooks: [BookVolume]
    @Query private var conversationRecords: [RequestRecord]
    @State private var preferences = AppPreferences.shared

    init(
        conversation: Conversation,
        timeline: ConversationTimelineSnapshot,
        omitKnowledgeOnce: Binding<Bool>,
        modal: Bool,
        onOpenModelPicker: @escaping () -> Void,
        onOpenKnowledgePicker: @escaping () -> Void,
        onOpenFullSettings: @escaping () -> Void,
        onOpenCitation: @escaping (ReadingCitation) -> Void
    ) {
        self.conversation = conversation
        self.timeline = timeline
        self._omitKnowledgeOnce = omitKnowledgeOnce
        self.modal = modal
        self.onOpenModelPicker = onOpenModelPicker
        self.onOpenKnowledgePicker = onOpenKnowledgePicker
        self.onOpenFullSettings = onOpenFullSettings
        self.onOpenCitation = onOpenCitation
        let ids = conversation.assistanceSettings.knowledgeVolumeIDs
        _boundBooks = Query(filter: #Predicate<BookVolume> { ids.contains($0.id) }, sort: \.importedAt, order: .reverse)
        let convID = conversation.id
        _conversationRecords = Query(filter: #Predicate<RequestRecord> { $0.conversationID == convID })
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private func latestEvidence(in messages: [ChatMessage]) -> (ReadingEvidenceReport, ReadingClaimReport?)? {
        guard let last = messages.last(where: { $0.role == .assistant && !$0.isStreaming }) else { return nil }
        let meta = last.assistanceMetadata
        let references = ReadingReferences(knowledge: meta.knowledgeEvidence, book: meta.bookReply,
                                           friend: conversation.activeBookFriend, limits: conversation.readingChapterLimits)
        let checks = ReadingClaimReport.latest(meta.claimChecks, allowedBook: conversation.activeBookFriend?.bookID,
                                              chapterLimits: conversation.readingChapterLimits)
        guard !references.sources.isEmpty || checks != nil else { return nil }
        return (ReadingEvidenceReport(references, reply: last.content), checks)
    }

    private func tokenTotals(in messages: [ChatMessage]) -> (prompt: Int, completion: Int, cached: Int) {
        messages.reduce(into: (0, 0, 0)) { acc, msg in
            if let p = msg.promptTokens { acc.0 = LLMUsage.saturatedSum(acc.0, p) }
            if let c = msg.completionTokens { acc.1 = LLMUsage.saturatedSum(acc.1, c) }
            if let k = msg.cachedTokens { acc.2 = LLMUsage.saturatedSum(acc.2, k) }
        }
    }

    private func modalAction(_ action: @escaping () -> Void) {
        if modal { dismiss() }
        action()
    }

    private func modelPickerRow(title: LocalizedStringKey, systemImage: String, detail: String, detailColor: Color) -> some View {
        Button { modalAction(onOpenModelPicker) } label: {
            HStack {
                Label(title, systemImage: systemImage)
                Spacer()
                Text(detail).foregroundStyle(detailColor)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .foregroundStyle(.primary)
    }

    var body: some View {
        if modal {
            NavigationStack {
                inspector
                    .navigationTitle("会话检视器")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { dismiss() }.fontWeight(.medium)
                        }
                    }
            }
        } else { inspector }
    }

    private var inspector: some View {
        let messages = timeline.activeMessages
        let evidence = latestEvidence(in: messages)
        let tokens = tokenTotals(in: messages)

        return List {
            if let (report, checks) = evidence {
                Section("最近回答的参考资料") {
                    Text(verbatim: report.summary).font(.subheadline)
                    if let checks {
                        Text(verbatim: checks.summary)
                            .font(.footnote)
                            .foregroundStyle(checks.needsReview ? DS.StatusText.warning : DS.Surface.inkSecondary)
                        Text("仅统计本版最近一次送核的内容。模型判断可能有误，请对照原文。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(report.references.sources, id: \.number) { source in
                        ReadingCitationButton(citation: source, status: report.label(for: source)) { citation in
                            modalAction { onOpenCitation(citation) }
                        }
                    }
                }
            }

            Section {
                if conversation.isGroupMode {
                    LabeledContent("会话模式", value: String(localized: "圆桌群聊 (\(conversation.activeGroupMembers.count) 人)"))
                } else {
                    modelPickerRow(
                        title: "主回答模型",
                        systemImage: "cpu",
                        detail: conversation.primaryTarget?.modelDisplayName ?? String(localized: "未选择"),
                        detailColor: theme.readableText
                    )
                }
            } header: {
                Text("当前模型", tableName: "AdvancedSettings")
            }

            if !conversation.isGroupMode {
                Section("高级功能") { ModelRoutingLink(conversation: conversation) }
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

                    Button { modalAction(onOpenKnowledgePicker) } label: {
                        Label("管理绑定书目 (\(boundBooks.count))", systemImage: "books.vertical")
                            .fontWeight(.medium)
                    }
                }
            }

            if !conversation.isGroupMode {
                Section("推演与辅助能力") {
                    Toggle("启用深度思考链", isOn: $conversation.enableThinking)
                    Toggle("启用智能工具", isOn: $conversation.assistanceSettings.enableAgentTools)
                    Toggle("服务商原生联网 Grounding", isOn: $conversation.assistanceSettings.enableNativeGrounding)
                    Toggle("携带个人长期记忆", isOn: $conversation.assistanceSettings.usePersonalMemory)
                }
            }

            Section("本会话脉络与 Token 统计") {
                LabeledContent("当前分支消息数", value: "\(messages.count)")
                if timeline.totalMessageCount > messages.count {
                    LabeledContent("全部分支总节点", value: "\(timeline.totalMessageCount)")
                }
                LabeledContent("累计输入 Token", value: tokens.prompt.formatted())
                LabeledContent("累计输出 Token", value: tokens.completion.formatted())
                if tokens.cached > 0 {
                    LabeledContent("累计缓存命中", value: tokens.cached.formatted())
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
                Button { modalAction(onOpenFullSettings) } label: {
                    Label("打开完整系统提示词与采样参数…", systemImage: "slider.horizontal.3")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
    }
}
