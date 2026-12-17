import SwiftUI

struct ChatSendReview: Identifiable {
    let id = UUID()
    let answerRecipients: [String]
    let titleRecipient: String?
    let attachmentCount: Int
    let knowledgeCount: Int
    let searchRecipient: String?
    let searchQuery: String?
    let requestCount: String?
    var estimateSelection: ((Set<UUID>) -> Costs)?
    var adjustModels: (() -> Void)?
    var spendingNotice: String?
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
    }

    struct Costs {
        let inputs: [InputEstimate]
        let budgetNotice: String?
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

    var body: some View {
        NavigationStack {
            List {
                Section("回答模型与可能用到的备用模型") {
                    ForEach(review.answerRecipients, id: \.self) { Text($0) }
                    if let recipient = review.titleRecipient {
                        LabeledContent("生成标题的模型", value: recipient)
                    }
                }
                if let notice = review.spendingNotice {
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
                if review.attachmentCount > 0 || !review.memories.isEmpty || review.knowledgeCount > 0 {
                    Section("随对话请求发送") {
                        if review.attachmentCount > 0 {
                            LabeledContent("本条附件", value: String(review.attachmentCount))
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
                            }
                        }
                        if review.knowledgeCount > 0 {
                            LabeledContent("检索相关片段的资料", value: String(review.knowledgeCount))
                        }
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
                        LabeledContent("预计请求", value: count)
                        if let budgetNotice = costs?.budgetNotice {
                            Text(verbatim: budgetNotice).font(.subheadline.weight(.medium))
                                .accessibilityIdentifier("sendReview.budget")
                            if let adjustModels = review.adjustModels {
                                Button("调整参与模型或发言设置", action: adjustModels)
                            }
                        }
                        ForEach(costs?.inputs ?? []) { estimate in
                            LabeledContent(estimate.name, value: estimate.cost ?? String(localized: "输入价格未知"))
                        }
                    } header: {
                        Text("请求数与输入费用估算")
                    } footer: {
                        Text("仅估算已安排发言的输入费用。后续接力、检索结果、输出、标题、重试及联网费用按实际用量计费。")
                    }
                }
            }
            .navigationTitle("发送前确认")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送") { confirm(selected) }
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        .onChange(of: selected, initial: true) { costs = review.estimateSelection?(selected) }
    }
}
