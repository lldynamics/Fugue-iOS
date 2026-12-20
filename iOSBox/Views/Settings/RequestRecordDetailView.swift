import SwiftUI
import SwiftData
import FugueCore
import FuguePersistence

struct RequestRecordDetailView: View {
    let record: RequestRecord
    var provider: ProviderConfig? = nil
    @State private var showPricingSheet = false

    var body: some View {
        Form {
            Section("请求") {
                LabeledContent("服务商", value: record.providerName)
                LabeledContent("模型", value: record.modelID)
                LabeledContent("类型", value: record.kind.title)
                LabeledContent("状态", value: record.status.title)
                LabeledContent("尝试次数", value: String(record.attempt))
                if let status = record.httpStatus { LabeledContent("HTTP", value: String(status)) }
                Text(record.startedAt, format: .dateTime.year().month().day().hour().minute().second())
            }
            if record.kind == .webSearch {
                Section("搜索调用") {
                    metric("总耗时", value: record.durationMs)
                    Text("搜索不使用模型 Token 计价，费用请以所选搜索服务商的账单为准。成功结果的来源与返回额度保存在对应回答中。")
                }
            } else if record.kind == .mcpTool {
                Section("MCP 工具调用") {
                    metric("总耗时", value: record.durationMs)
                    Text("外部 MCP 工具调用不使用模型 Token 计价，参数与输出摘要保存在对应回答的工具记录中。")
                }
            } else {
                Section("耗时与用量") {
                    metric("首段输出", value: record.firstOutputMs)
                    metric("首段思考", value: record.firstReasoningMs)
                    metric("首段正文", value: record.firstContentMs)
                    metric("总耗时", value: record.durationMs)
                    LabeledContent("输入 Token", value: record.promptTokens.map(String.init) ?? String(localized: "未返回"))
                    LabeledContent("输出 Token", value: record.completionTokens.map(String.init) ?? String(localized: "未返回"))
                    if let meter = record.practiceMeter {
                        if let n = meter.audioInput { LabeledContent("其中音频输入 Token", value: n.formatted()) }
                        if let n = meter.audioOutput { LabeledContent("其中音频输出 Token", value: n.formatted()) }
                        if let seconds = meter.seconds { LabeledContent("转写时长", value: Duration.seconds(seconds).formatted()) }
                        if let chars = meter.characters { LabeledContent("合成字符数", value: chars.formatted()) }
                    }
                    if let cached = record.cachedTokens, cached > 0 {
                        LabeledContent("缓存命中 Token", value: String(cached))
                    }
                    if let cacheWrite = record.cacheWriteTokens, cacheWrite > 0 {
                        LabeledContent("缓存写入 Token", value: String(cacheWrite))
                    }
                    if let tps = record.tokensPerSecond {
                        LabeledContent("输出速率（估算）", value: String(format: "%.1f tok/s", tps))
                    }
                    if !record.isStreamed { Text("服务商返回了非流式结果，不计算输出速率。").font(.caption) }
                }
                Section("请求时的计价") {
                    if let currency = record.currency { LabeledContent("币种", value: currency) }
                    LabeledContent("每百万输入 Token 单价", value: record.inputPricePerMillion.map { $0.formatted() } ?? String(localized: "未设置"))
                    LabeledContent("每百万输出 Token 单价", value: record.outputPricePerMillion.map { $0.formatted() } ?? String(localized: "未设置"))
                    if let cacheReadPrice = record.cacheReadPricePerMillion {
                        LabeledContent("每百万缓存命中单价", value: cacheReadPrice.formatted())
                    }
                    if let cacheWritePrice = record.cacheWritePricePerMillion {
                        LabeledContent("每百万缓存写入单价", value: cacheWritePrice.formatted())
                    }
                    if let cost = record.estimatedCost, let currency = record.chargeCurrency {
                        LabeledContent("预估费用", value: RequestLedger.costText(cost, currency: currency))
                        if let saved = record.estimatedCacheSavings, let priceCurrency = record.currency {
                            LabeledContent("缓存已节省", value: RequestLedger.costText(saved, currency: priceCurrency))
                                .foregroundStyle(DS.StatusText.success)
                        }
                    } else {
                        Text("用量或单价不完整，费用未知。")
                        if !record.hasModelPricing, provider != nil {
                            Button {
                                showPricingSheet = true
                            } label: {
                                Label("设置该模型单价并补算", systemImage: "creditcard")
                            }
                        }
                    }
                    Text("按服务商返回用量与已设单价（含缓存单价快照）估算，不含阶梯价格和额外收费。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("请求详情")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPricingSheet) {
            if let provider {
                ModelPricingSheet(provider: provider, modelID: record.modelID, defaultBackfill: true, showsAudioRates: record.kind.usesAudioPricing)
            }
        }
    }

    private func metric(_ title: LocalizedStringKey, value: Int?) -> some View {
        LabeledContent(title, value: value.map(RequestLedger.seconds) ?? "—")
    }
}
