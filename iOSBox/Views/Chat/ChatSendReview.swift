import SwiftUI

struct ChatSendReview: Identifiable {
    let id = UUID()
    let action: TurnReviewPrompt.Action
    let historySelection: TurnHistorySelection?
    let messageCount: Int
    let quoteCount: Int
    let toolNames: [String]
    let route: String?
    let previousSearch: Bool
    let answerRecipients: [String]
    let titleRecipient: String?
    let attachmentCount: Int
    let knowledgeCount: Int
    let searchRecipient: String?
    let searchQuery: String?
    let requestCount: String?
    var estimateSelection: ((Set<UUID>) -> Costs)?
    var adjustModels: (() -> Void)?
    var memories: [MemoryItem] = []
    var automaticRecipients: [String] = []
    let send: (Set<UUID>?) -> Void

    struct MemoryItem: Identifiable, Equatable {
        let id: UUID
        let content: String
        var included = true
    }

    struct InputEstimate: Identifiable {
        let id: String
        let name: String
        let cost: String?
        let tokens: Int
    }

    struct Costs {
        let inputs: [InputEstimate]
        let budgetNotice: String?
        let spendingNotice: String?
    }
}

struct ChatSendReviewSheet: View {
    let review: ChatSendReview
    let confirm: (Set<UUID>?) -> Void
    @State private var selected: Set<UUID>
    @State private var costs: ChatSendReview.Costs?
    @Environment(\.dismiss) private var dismiss

    init(review: ChatSendReview, confirm: @escaping (Set<UUID>?) -> Void) {
        self.review = review
        self.confirm = confirm
        let initial = Set(review.memories.filter(\.included).map(\.id))
        _selected = State(initialValue: initial)
        _costs = State(initialValue: nil)
    }

    private var confirmLabel: LocalizedStringKey {
        switch review.action {
        case .send: "发送"
        case .edit: "重新发送"
        case .retry: "重新生成"
        case .continuation: "续写"
        }
    }

    private var scope: String {
        switch review.historySelection {
        case .question: String(localized: "仅本次提问")
        case .recent: String(localized: "最近 6 条")
        case .selected: String(localized: "手动选择")
        case nil: String(localized: "按对话设置")
        }
    }

    private func toolLabel(_ name: String) -> String {
        switch name {
        case "search_documents": String(localized: "检索资料")
        case "web_search": String(localized: "联网搜索")
        case "propose_memory": String(localized: "建议保存记忆")
        default: name
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("回答模型与可能用到的备用模型") {
                    ForEach(Array(review.answerRecipients.enumerated()), id: \.offset) { index, recipient in
                        LabeledContent(index == 0 ? String(localized: "回答模型") : String(localized: "备用模型"),
                                       value: recipient)
                    }
                    if let route = review.route { Text(verbatim: route).font(.footnote) }
                    if let recipient = review.titleRecipient {
                        LabeledContent("生成标题的模型", value: recipient)
                    }
                }
                if let notice = costs?.spendingNotice {
                    Section("预算提醒") {
                        Text(notice).foregroundStyle(DS.StatusText.warning)
                        if let adjust = review.adjustModels { Button("切换模型", action: adjust) }
                    }
                }
                if !review.automaticRecipients.isEmpty {
                    Section("自动后台请求") {
                        ForEach(review.automaticRecipients, id: \.self) { Text($0) }
                    }
                }
                Section {
                    LabeledContent("历史范围", value: scope)
                    LabeledContent("上下文消息（含本次提问）", value: String(review.messageCount))
                        .accessibilityIdentifier("sendReview.history")
                    if review.quoteCount > 0 {
                        LabeledContent("引用片段", value: String(review.quoteCount))
                            .accessibilityIdentifier("sendReview.quotes")
                    }
                    if review.attachmentCount > 0 {
                        LabeledContent("随上下文发送的附件", value: String(review.attachmentCount))
                    }
                    if !review.memories.isEmpty {
                        DisclosureGroup {
                            ForEach(review.memories) { item in
                                Toggle(item.content, isOn: Binding(get: { selected.contains(item.id) }, set: { included in
                                    if included { selected.insert(item.id) } else { selected.remove(item.id) }
                                }))
                            }
                        } label: {
                            LabeledContent("个人记忆", value: String(selected.count))
                                .accessibilityIdentifier("sendReview.memory")
                        }
                    }
                    if review.knowledgeCount > 0 {
                        LabeledContent("检索相关片段的资料", value: String(review.knowledgeCount))
                    }
                    if !review.toolNames.isEmpty {
                        DisclosureGroup("可用工具") {
                            ForEach(review.toolNames, id: \.self) { name in Text(verbatim: toolLabel(name)) }
                        }
                    }
                } header: {
                    Text("随对话请求发送")
                } footer: {
                    if review.previousSearch {
                        Text("不会重复上次手动搜索或网页读取，也不会带上那次检索结果。需要最新来源时，请取消并在输入框重新发起搜索。现有工具和模型联网仍按请求授权处理。")
                    }
                }
                if let search = review.searchRecipient {
                    Section("联网搜索") {
                        LabeledContent("搜索数据接收方", value: search)
                        if let query = review.searchQuery { Text(query).foregroundStyle(.secondary) }
                    }
                }
                if let count = review.requestCount {
                    Section {
                        LabeledContent("回答模型与备用模型数", value: count)
                        if let budgetNotice = costs?.budgetNotice {
                            Text(verbatim: budgetNotice).font(.subheadline.weight(.medium))
                                .accessibilityIdentifier("sendReview.budget")
                        }
                        ForEach(costs?.inputs ?? []) { estimate in
                            LabeledContent(estimate.name) {
                                VStack(alignment: .trailing) {
                                    Text("约 \(estimate.tokens) Token")
                                    Text(estimate.cost ?? String(localized: "输入价格未知")).font(.caption)
                                }
                            }
                        }
                    } header: {
                        Text("请求数与输入费用估算")
                    } footer: {
                        Text("每个模型单列输入估算。备用模型仅在需要时调用，检索结果、输出、标题、重试和联网按实际用量计费。")
                    }
                }
            }
            .navigationTitle("发送前确认")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmLabel) { confirm(selected) }
                        .accessibilityIdentifier("sendReview.confirm")
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        .onChange(of: selected, initial: true) { costs = review.estimateSelection?(selected) }
    }
}
