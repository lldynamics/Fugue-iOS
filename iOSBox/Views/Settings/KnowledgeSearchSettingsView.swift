import SwiftData
import SwiftUI
import FuguePersistence

struct KnowledgeSearchSettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @State private var embeddingConfig = KnowledgeEmbeddingConfig.shared
    @State private var stats = FullTextIndexStats()
    @State private var isRebuildingFTS = false
    @State private var statusMessage: String?
    @State private var statusIsError = false

    private var embeddingProviders: [ProviderConfig] {
        providers.filter { $0.isEnabled && !$0.usesChatGPTPlan && $0.protocolType != .anthropic }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("已索引对话 / 消息") {
                    Text("\(stats.conversationCount) / \(stats.messageCount)")
                        .monospacedDigit()
                }
                LabeledContent("已索引书架章节") {
                    Text("\(stats.bookChunkCount)")
                        .monospacedDigit()
                }
                LabeledContent("本地知识库检索切片") {
                    Text("\(stats.ragChunkCount)")
                        .monospacedDigit()
                }
                if stats.databaseBytes > 0 {
                    LabeledContent("索引库体积") {
                        Text(ByteCountFormatter.string(fromByteCount: stats.databaseBytes, countStyle: .file))
                            .monospacedDigit()
                    }
                }

                Button {
                    Task { await rebuildFullTextIndex() }
                } label: {
                    if isRebuildingFTS {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在重建全文索引…")
                        }
                    } else {
                        Label("立即重建 FTS5 全文索引", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(isRebuildingFTS)
            } header: {
                Text("SQLite FTS5 全文与知识库索引")
            } footer: {
                Text("纯本机运行，支持中英多词分词与 BM25 相关性排序，可一次搜索全部对话正文、思考过程、附件名与书架文档，无需配置外部向量 API。")
            }

            Section {
                Toggle("启用自定义 Embedding 向量混合检索", isOn: $embeddingConfig.isEnabled)
                    .accessibilityIdentifier("knowledge.byokEmbeddingToggle")

                if embeddingConfig.isEnabled {
                    Picker("向量服务商", selection: $embeddingConfig.providerID) {
                        Text("选择服务商").tag(UUID?.none)
                        ForEach(embeddingProviders) { provider in
                            Text(verbatim: "\(provider.name) (\(provider.protocolType.shortBadge))").tag(Optional(provider.id))
                        }
                    }

                    TextField("Embedding 模型 ID", text: $embeddingConfig.modelID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(KnowledgeEmbeddingConfig.suggestedModels, id: \.self) { model in
                                Button(model) {
                                    embeddingConfig.modelID = model
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                }
            } header: {
                Text("可选 BYOK 语义向量模型（混合检索）")
            } footer: {
                Text("支持 OpenAI 兼容 / Ollama（如 bge-m3、nomic-embed-text）与 Gemini 批量向量接口，计算结果自动缓存在本地 SQLite 中复用；离线或未配置时自动回退系统内置语义向量。")
            }

            if let statusMessage {
                Section("状态") {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(statusIsError ? .red : .primary)
                }
            }
        }
        .navigationTitle("全文检索与知识库索引")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await refreshStats()
        }
    }

    private func refreshStats() async {
        stats = await SearchRuntime.shared.indexStats()
    }

    private func rebuildFullTextIndex() async {
        isRebuildingFTS = true
        statusMessage = nil
        defer { isRebuildingFTS = false }
        do {
            stats = try await SearchRuntime.shared.historySearch.rebuildIndex(in: modelContext.container)
            statusIsError = false
            statusMessage = String(localized: "已完成 FTS5 全文索引重建：\(stats.messageCount) 条消息、\(stats.bookChunkCount) 个书架章节。")
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }
}
