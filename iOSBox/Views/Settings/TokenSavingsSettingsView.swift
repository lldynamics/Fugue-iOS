import SwiftData
import SwiftUI

struct TokenSavingsSettingsView: View {
    @State private var preferences = AppPreferences.shared
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query private var records: [RequestRecord]

    init(now: Date = .now) {
        let month = Calendar.current.dateInterval(of: .month, for: now) ?? DateInterval(start: now, duration: 0)
        let start = month.start
        let end = month.end
        _records = Query(filter: #Predicate<RequestRecord> { $0.startedAt >= start && $0.startedAt < end })
    }

    var body: some View {
        Form {
            Section {
                Picker("历史文本预算", selection: $preferences.historyTextBudget) {
                    Text("不限").tag(0)
                    ForEach([2048, 8192, 16384], id: \.self) { limit in
                        Text(verbatim: limit.formatted() + " token").tag(limit)
                    }
                }
                Toggle("摘录较早的长附件", isOn: $preferences.excerptHistoricalDocuments)
            } footer: {
                Text("预算用于当前提问之前的聊天正文，优先保留最近的消息。当前提问完整发送。会话选择「全部历史」时，两项限制均跳过。")
            }

            Section {
                Toggle("重复工具结果只发引用", isOn: $preferences.deduplicateToolResults)
                Toggle("按提问筛选个人记忆", isOn: $preferences.relevantMemoryOnly)
            } footer: {
                Text("同一轮内重复的网页和文档片段可复用首次结果。记忆在本机按关键词匹配，最多选 4 条；手动指定的记忆优先。")
            }

            Section {
                Toggle("长对话自动滚动摘要", isOn: $preferences.autoRollingSummaryEnabled)
                if preferences.autoRollingSummaryEnabled {
                    Toggle("合并摘要更新", isOn: $preferences.batchRollingSummaries)
                }
            } footer: {
                Text("合并更新时，累计 6 条移出上下文的消息再生成摘要。等待期间，最近尚未摘要的消息继续参与对话。")
            }

            Section {
                Picker("好友记忆提取频率", selection: $preferences.friendMemoryInterval) {
                    Text("每 4 条新消息").tag(4)
                    Text("每 8 条新消息").tag(8)
                    Text("仅手动").tag(0)
                }
                .accessibilityIdentifier("savings.friendInterval")
                Picker("每次回答的工具轮数", selection: $preferences.toolRoundLimit) {
                    ForEach([1, 3, 6], id: \.self) { rounds in
                        Text("\(rounds) 轮").tag(rounds)
                    }
                }
                .accessibilityIdentifier("savings.toolRounds")
            } footer: {
                Text("自动提取仅对已开启自动提炼的好友生效。达到工具轮数上限后，模型会使用已有结果回答。")
            }

            Section {
                Picker("知识库引用量", selection: $preferences.compactKnowledgeReferences) {
                    Text("标准").tag(false)
                    Text("精简").tag(true)
                }
                .accessibilityValue(preferences.compactKnowledgeReferences ? Text("精简") : Text("标准"))
                .accessibilityIdentifier("savings.knowledge")
                Picker("图片和 PDF 原件", selection: $preferences.mediaMessageLimit) {
                    Text("仅发送本次附件").tag(0)
                    Text("最近 1 条附件消息").tag(1)
                    Text("最近 2 条附件消息").tag(2)
                }
                .accessibilityIdentifier("savings.media")
            } footer: {
                Text("标准模式自动引用最多 4 段，工具每次最多检索 5 段；精简模式每次最多 2 段。较早的附件仍可携带已提取的文本。")
            }

            Section("快捷设置") {
                UtilityModelPicker(targets: ProviderConfig.readyTargets(in: providers))
                ImageUploadQualityPicker()
            }

            Section {
                DisclosureGroup("按用途查看本月用量") {
                    let groups = Dictionary(grouping: records, by: \.kind)
                    if groups.isEmpty { Text("暂无请求记录").foregroundStyle(.secondary) }
                    ForEach(groups.keys.sorted { $0.rawValue < $1.rawValue }, id: \.self) { kind in
                        let rows = groups[kind] ?? []
                        VStack(alignment: .leading, spacing: 4) {
                            LabeledContent(kind.title) { Text("\(rows.count) 次请求") }
                            Text("输入 \(tokenTotal(rows.compactMap(\.promptTokens))) · 输出 \(tokenTotal(rows.compactMap(\.completionTokens))) token")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                Text("仅合计服务商已报告的 token。旧记录中的滚动摘要和好友记忆提取仍归在「裁判汇总」。")
            }
        }
        .navigationTitle("Token 用量与节省")
    }

    private func tokenTotal(_ values: [Int]) -> String {
        values.isEmpty ? "—" : values.reduce(0) { LLMUsage.saturatedSum($0, $1) }.formatted()
    }
}
