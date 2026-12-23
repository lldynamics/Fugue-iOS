import SwiftUI
import FugueCore

enum ComposerTool: String, Identifiable {
    case context, materials
    var id: Self { self }
}

extension ComposerBarView {
    func presentComposerTool(_ tool: ComposerTool) {
        inputFocus.wrappedValue = false
        isCapabilityDrawerOpen = false
        composerTool = tool
    }

    @ViewBuilder func composerToolSheet(_ tool: ComposerTool) -> some View {
        switch tool {
        case .context:
            TurnContextSheet(chat: conversation, draft: draft, providers: providers, target: effectiveTarget, options: $requestOptions)
        case .materials:
            MaterialPickerSheet(chat: conversation, draft: draft, open: onOpenQuoteOrigin)
        }
    }
}

struct TurnContextSheet: View {
    let chat: Conversation
    let draft: ChatDraftState
    let providers: [ProviderConfig]
    let target: ResolvedModelTarget?
    @Binding var options: ComposerRequestOptions
    @Environment(\.dismiss) private var dismiss
    @State private var history: TurnHistorySelection?
    @State private var skipMemory: Bool
    @State private var skipKnowledge: Bool
    @State private var available: [ChatMessage] = []

    init(chat: Conversation, draft: ChatDraftState, providers: [ProviderConfig],
         target: ResolvedModelTarget?, options: Binding<ComposerRequestOptions>) {
        self.chat = chat
        self.draft = draft
        self.providers = providers
        self.target = target
        _options = options
        _history = State(initialValue: options.wrappedValue.historySelection)
        _skipMemory = State(initialValue: options.wrappedValue.omitMemory)
        _skipKnowledge = State(initialValue: options.wrappedValue.omitKnowledge)
    }

    var body: some View {
        NavigationStack {
            List {
                breakdown
                if !chat.isGroupMode { historyOptions }
                if chat.hasPersonalMemoryOptions || !chat.assistanceSettings.knowledgeVolumeIDs.isEmpty {
                    Section("随问题发送") {
                        if chat.hasPersonalMemoryOptions {
                            Toggle("本次跳过个人记忆", isOn: $skipMemory)
                        }
                        if !chat.assistanceSettings.knowledgeVolumeIDs.isEmpty {
                            Toggle("本次不使用知识库", isOn: $skipKnowledge)
                        }
                    }
                }
                sendPreview
                if !draft.attachments.isEmpty {
                    Section("本条附件") {
                        ForEach(draft.attachments) { attachment in
                            LabeledContent {
                                Text(verbatim: attachment.draftDeliveryLabel)
                            } label: { Text(verbatim: attachment.fileName) }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("本次上下文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        options.historySelection = history
                        options.omitMemory = skipMemory
                        options.omitKnowledge = skipKnowledge
                        draft.save()
                        dismiss()
                    }
                    .accessibilityIdentifier("context.apply")
                }
            }
            .onAppear {
                let active = TurnRetry.prior(in: chat, replyID: options.retryReplyID)
                available = PromptAssembler.eligiblePromptContext(active)
            }
        }
    }

    @ViewBuilder private var sendPreview: some View {
        if (!chat.isGroupMode && target != nil) || !draft.materials.isEmpty || options.useSearch ||
            (!skipKnowledge && !chat.assistanceSettings.knowledgeVolumeIDs.isEmpty) ||
            (!chat.isGroupMode && chat.assistanceSettings.enableNativeGrounding) {
            Section("发送内容预览") {
                if !chat.isGroupMode, let target {
                    LabeledContent("使用模型", value: target.providerName + " · " + target.modelDisplayName)
                }
                if !skipKnowledge, !chat.assistanceSettings.knowledgeVolumeIDs.isEmpty {
                    LabeledContent("知识库", value: chat.assistanceSettings.knowledgeVolumeIDs.count.formatted())
                }
                if options.useSearch {
                    LabeledContent("联网搜索", value: options.searchQuery)
                }
                if !chat.isGroupMode, chat.assistanceSettings.enableNativeGrounding {
                    Label("回答模型的原生联网", systemImage: "globe")
                }
                let materials = draft.materials
                ForEach(Array(materials.enumerated()), id: \.element) { index, item in
                    DisclosureGroup {
                        Text(verbatim: item.text).font(.subheadline).textSelection(.enabled)
                    } label: {
                        HStack {
                            Text("引用")
                            Text(verbatim: "[\(index + 1)] " + String(item.text.prefix(64)))
                                .lineLimit(1).foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }
                }
            }
        }
    }

    private var breakdown: some View {
        let estimate = TokenEstimator.estimateUpcomingInput(
            conversation: chat, providers: providers, draftText: draft.text, attachments: draft.attachments,
            quotedText: draft.quotedText, target: target, omitMemory: skipMemory, omitKnowledge: skipKnowledge,
            selectedMemoryIDs: options.retryMemoryIDs.map { Set($0) }, quotedMaterials: draft.quotedMaterials,
            historySelection: history, retryReplyID: options.retryReplyID
        )
        return Section {
            LabeledContent("当前问题", value: estimate.question.formatted())
            LabeledContent("历史消息", value: estimate.history.formatted())
            LabeledContent("系统提示与辅助内容", value: estimate.instructions.formatted())
            if estimate.references > 0 { LabeledContent("引用", value: estimate.references.formatted()) }
            if estimate.memory > 0 { LabeledContent("个人记忆", value: estimate.memory.formatted()) }
            if estimate.attachments > 0 { LabeledContent("本条附件", value: estimate.attachments.formatted()) }
            LabeledContent("预计输入", value: "\(estimate.inputTokens.formatted()) Token").fontWeight(.semibold)
            if let cost = estimate.estimatedCostText { LabeledContent("预计输入费用", value: cost) }
        } footer: {
            Text("估算不含尚未检索的内容、输出和重试。选项仅影响本轮回答，系统提示、角色设定、当前引用和附件仍会保留。")
        }
    }

    private var historyOptions: some View {
        Section {
            option("沿用对话设置", selected: history == nil) { history = nil }
            option("精简到最近 6 条", selected: history == .recent) { history = .recent }
            option("不带历史消息", selected: history == .question) { history = .question }
                .accessibilityIdentifier("context.question")
            let custom: Set<UUID>? = {
                if case .selected(let ids) = history { return ids }
                return nil
            }()
            option("逐条选择历史", selected: custom != nil) {
                if custom == nil { history = .selected([]) }
            }
            if let custom {
                ForEach(available.reversed(), id: \.id) { message in
                    Toggle(isOn: Binding(get: { custom.contains(message.id) }, set: { on in
                        var ids = custom
                        if on { ids.insert(message.id) } else { ids.remove(message.id) }
                        history = .selected(ids)
                    })) {
                        VStack(alignment: .leading) {
                            Text(message.role == .user ? "我的提问" : "模型回复").font(.caption).foregroundStyle(DS.Surface.inkSecondary)
                            Text(verbatim: String(PromptAssembler.promptContent(message.content,
                                quotedExcerpt: message.assistanceMetadata.quotedExcerpt).prefix(200))).lineLimit(3)
                            if !message.attachments.isEmpty {
                                Text(verbatim: message.attachments.map(\.fileName).joined(separator: " · ")).font(.caption).foregroundStyle(DS.Surface.inkSecondary)
                            }
                        }
                    }
                    .disabled(custom.count >= BackupArchiveValidator.maximumImportedMessagesPerConversation && !custom.contains(message.id))
                }
            }
        } header: { Text("历史消息") } footer: {
            Text("精简或手动选择时，本轮不附加滚动摘要。只能选取当前分支中允许发送的消息。")
        }
    }

    private func option(_ label: LocalizedStringKey, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).foregroundStyle(.primary)
                Spacer()
                if selected { Image(systemName: "checkmark") }
            }
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }
}
