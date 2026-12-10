import SwiftUI

/// Explicit third-party AI data transmission disclosure required by App Store Review Guideline 5.1.2(i).
struct AIDataConsentSheet: View {
    let targetSummary: String
    let includesWebSearch: Bool
    let includesTools: Bool
    let automaticRecipients: [String]
    var confirmationTitle = String(localized: "同意并继续发送")
    let onAccept: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showFullDataScope = false

    static var transmittedDataSummary: String {
        String(localized: "本次及后续主动发起的操作可能发送：对话消息、选用的历史上下文、引用、图片/文档附件与系统提示词；启用个人记忆时适用的记忆条目；圆桌人物参考片段、书中好友选取的原书片段、好友持续记忆中的共同脉络，以及英语陪练中的口语/文本练习与纠错请求。若你主动选择云端语音转写（如 Whisper）或开启云端语音朗读（TTS），相应的录音音频或待朗读回复文本也会发送至你指定的语音服务商（设备本地语音识别与系统朗读默认在本机完成）。")
    }

    static var compactTransmittedDataSummary: String {
        String(localized: "• 当前消息、选用上下文、引用、附件与系统提示词\n• 启用后适用的个人记忆、书架/人物参考片段与口语练习文本\n• 仅在你主动启用云端语音时发送对应音频或待朗读文本")
    }

    static var webSearchGroundingSummary: String {
        String(localized: "搜索词会发往你选择的 Tavily、Exa、Brave、SearXNG 或模型服务商。选择「读取网址」会把你确认的链接发给 Tavily；返回的内容可发给回答模型。")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        Image(systemName: "hand.raised.fill")
                            .font(.title2)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 44, height: 44)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        VStack(alignment: .leading, spacing: 3) {
                            Text("第三方 AI 数据直连说明")
                                .font(.headline)
                            Text("首次发送前请确认数据流向与隐私保护机制")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        disclosureBlock(
                            icon: "doc.text.magnifyingglass",
                            title: String(localized: "将发送哪些数据"),
                            detail: showFullDataScope ? Self.transmittedDataSummary : Self.compactTransmittedDataSummary
                        )
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showFullDataScope.toggle()
                            }
                        } label: {
                            Text(showFullDataScope ? String(localized: "收起完整覆盖范围") : String(localized: "查看完整覆盖范围"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                                .padding(.leading, 36)
                        }
                        .buttonStyle(.plain)
                    }

                    disclosureBlock(
                        icon: "arrow.up.right.square",
                        title: String(localized: "数据发送到哪里"),
                        detail: targetSummary
                    )
                    if !automaticRecipients.isEmpty {
                        disclosureBlock(
                            icon: "clock.arrow.circlepath",
                            title: String(localized: "自动后台请求"),
                            detail: automaticRecipients.joined(separator: "\n\n")
                        )
                    }
                    if includesWebSearch {
                        disclosureBlock(
                            icon: "globe",
                            title: String(localized: "联网搜索数据流向"),
                            detail: Self.webSearchGroundingSummary
                        )
                    } else {
                        Text(Self.webSearchGroundingSummary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if includesTools {
                        disclosureBlock(
                            icon: "wrench.and.screwdriver",
                            title: String(localized: "智能工具读取与检索"),
                            detail: String(localized: "使用远程 MCP 工具时，已批准的工具名和参数会发送至所选服务器。工具返回的数据可能发给回答模型。")
                        )
                    }
                    Text("同意后，今后主动发起的 AI 操作将使用你选择的服务商。你可以在「关于与隐私声明」中撤回授权。")
                        .font(.footnote).foregroundStyle(.secondary)

                    disclosureBlock(
                        icon: "key.fill",
                        title: String(localized: "密钥与本地存储"),
                        detail: String(localized: "API Key 与敏感请求头仅加密保存在本机 iOS 系统钥匙串（Keychain）中，开发者无法读取或收集你的任何对话与凭据。")
                    )

                    Text("AI 模型生成的内容可能存在不准确之处，涉及医疗、法律、财务等重要决策时请独立核实。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                }
                .padding(20)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    Button {
                        onAccept()
                    } label: {
                        Text(confirmationTitle)
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)

                    Button("暂不发送") {
                        dismiss()
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
            .navigationTitle("数据与隐私确认")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private func disclosureBlock(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
            }
        }
    }
}
