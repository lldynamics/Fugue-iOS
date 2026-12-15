import SwiftData
import SwiftUI
import FugueCore

struct AboutAndPrivacyView: View {
    @Environment(\.modelContext) private var modelContext
    @AppStorage(AppCompliance.consentKey, store: AppCompliance.consentDefaults) private var hasConsent = false
    @AppStorage(AppCompliance.appleSpeechConsentKey, store: AppCompliance.consentDefaults) private var allowsAppleSpeech = false
    @AppStorage(SpotlightIndexService.enabledKey) private var spotlightEnabled = false
    @AppStorage(WidgetSnapshotService.showRecentTitlesKey) private var widgetShowRecentTitles = false
    @State private var preferences = AppPreferences.shared
    @State private var diagnosticsLogURL: URL?
    @State private var diagnosticsExportError: String?
    @State private var isExportingDiagnostics = false

    private var appVersion: String {
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(ver) (\(build))"
    }

    var body: some View {
        Form {
            Section("应用信息") {
                LabeledContent("版本", value: appVersion)
                LabeledContent("连接架构", value: String(localized: "纯客户端本地直连 (BYOK)"))
            }

            Section("第三方 AI 数据传输说明") {
                Text("本应用不设任何中间转发服务器，也不收集账号、遥测或聊天数据。当你发起对话时，消息、附件及启用的个人记忆会直接由设备发往你自行配置的目标 API 服务商。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                if hasConsent {
                    Button("撤回发送授权", role: .destructive) {
                        AppCompliance.setAcceptedAIDisclosure(false)
                        SpeechService.shared.stopDictationIfActive()
                        CoachSpeechRuntime.shared.stopRecording()
                        LiveVoiceRegistry.shared.stopAllForPrivacyLock()
                    }
                } else {
                    Text("尚未授权，下次发送前会显示接收方并请你确认。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section("Apple 语音识别") {
                Toggle("允许 Apple 联网语音识别", isOn: $allowsAppleSpeech)
                    .disabled(!hasConsent)
                Text("设备无法离线听写时，开启此项会将听写和回合练习的麦克风音频发送给 Apple。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .onChange(of: allowsAppleSpeech) { _, allowed in
                if !allowed {
                    SpeechService.shared.stopDictationIfActive()
                    CoachSpeechRuntime.shared.stopRecording()
                }
            }

            Section("锁屏与灵动岛") {
                Toggle("显示对话标题和回答预览", isOn: Binding(
                    get: { LiveActivityCoordinator.shared.showsPreviews },
                    set: { LiveActivityCoordinator.shared.setShowsPreviews($0) }
                ))
                .disabled(preferences.appLockEnabled)
                Text(preferences.appLockEnabled
                     ? String(localized: "已开启隐私锁：锁屏与灵动岛将始终隐藏对话标题与回答预览。")
                     : String(localized: "默认仅显示生成进度。开启后，新的实时活动可显示标题、发言者和回答片段。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section("桌面与锁屏小组件") {
                Toggle("在桌面小组件显示最近对话标题", isOn: Binding(
                    get: { widgetShowRecentTitles },
                    set: { enabled in
                        widgetShowRecentTitles = enabled
                        WidgetSnapshotService.shared.setShowsRecentTitles(enabled, context: modelContext)
                    }
                ))
                .disabled(preferences.appLockEnabled)
                Text(preferences.appLockEnabled
                     ? String(localized: "已开启隐私锁：桌面小组件将始终隐藏最近对话标题与收藏数量。")
                     : String(localized: "默认关闭。开启后，中号（2 条）、大号（4 条）及 iPad 超大号（5 条）桌面小组件会显示最近对话标题，且会自动响应系统隐私隐藏开关。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("系统搜索与本地索引") {
                Toggle("允许系统 Spotlight 索引对话", isOn: $spotlightEnabled)
                    .disabled(preferences.appLockEnabled)
                Text(preferences.appLockEnabled
                     ? String(localized: "已开启隐私锁：已暂停系统 Spotlight 对话索引。系统清理完成前，已有索引可能仍可搜索。")
                     : String(localized: "默认关闭。开启后，最近对话标题与收藏片段会写入本机 CoreSpotlight；关闭后将请求清理，系统暂不可用时会重试，清理完成前已有索引可能仍可搜索。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .onChange(of: spotlightEnabled) { _, enabled in
                SpotlightIndexService.shared.handlePreferenceChange(enabled: enabled)
            }

            Section("本地存储与权限边界") {
                Text("API Key 与标记为敏感的请求头保存在本机 iOS 钥匙串（Keychain）中。对话、附件、请求记录与个人记忆保存在本机。普通 .fuguebackup 备份省略密钥，密码加密备份使用 AES-256-GCM，可包含凭据。你可以删除记录、清空对话或移除服务商及其凭据。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Text("相机、相册、麦克风、语音识别与局域网权限仅在你主动点击拍照、选图、语音听写或连接本地模型地址时按需请求，不会在后台静默采集。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("免责声明") {
                Text("对话回复由你接入的第三方人工智能模型生成，可能存在虚构或滞后信息，仅供参考，不构成专业医疗、法律或投资建议。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("支持与政策") {
                NavigationLink {
                    BuiltInPrivacyPolicyView()
                } label: {
                    Label("查看完整隐私政策说明", systemImage: "doc.text.magnifyingglass")
                }

                if let policyURL = AppCompliance.privacyPolicyURL {
                    Link(destination: policyURL) {
                        Label("查看隐私政策网页", systemImage: "hand.raised")
                    }
                }

                if let email = AppCompliance.supportEmail,
                   let mailURL = URL(string: "mailto:\(email)") {
                    Link(destination: mailURL) {
                        Label("联系与反馈 (\(email))", systemImage: "envelope")
                    }
                }

                Button {
                    exportRedactedDiagnostics()
                } label: {
                    if isExportingDiagnostics {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在生成诊断日志…")
                        }
                    } else {
                        Label("导出脱敏诊断日志", systemImage: "doc.badge.gearshape")
                    }
                }
                .disabled(isExportingDiagnostics)

                if let diagnosticsLogURL {
                    ShareLink(item: diagnosticsLogURL) {
                        Label("分享脱敏诊断日志", systemImage: "square.and.arrow.up")
                    }
                }

                if let diagnosticsExportError {
                    Text(verbatim: diagnosticsExportError)
                        .font(.caption)
                        .foregroundStyle(DS.StatusText.error)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle("关于与隐私声明")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func exportRedactedDiagnostics() {
        isExportingDiagnostics = true
        diagnosticsExportError = nil
        diagnosticsLogURL = nil
        let version = appVersion
        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try DiagnosticLogExporter.exportTemporaryFile(appVersion: version)
                }.value
                diagnosticsLogURL = url
            } catch {
                diagnosticsExportError = error.localizedDescription
            }
            isExportingDiagnostics = false
        }
    }
}

struct BuiltInPrivacyPolicyView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Group {
                    Text("隐私与数据处理说明")
                        .font(.title3.bold())

                    policyBlock(
                        title: String(localized: "1. 零自建后端与零数据收集"),
                        detail: String(localized: "夜奔（Fugue）是纯本地运行的自带密钥（BYOK）客户端。开发者不运营账号系统、不转发明文请求、不接入第三方广告或行为分析 SDK，也不会向开发者服务器上传任何提示词、回复、电子书或 API 密钥。")
                    )

                    policyBlock(
                        title: String(localized: "2. 向第三方服务商的直连传输"),
                        detail: ChatGPTPlan.isEnabled
                            ? String(localized: "确认发送后，所选模型会收到消息、上下文、附件及启用的记忆。连接 ChatGPT 会向 OpenAI 授权并在本机钥匙串保存令牌。实时语音将麦克风音频发往所选语音服务。你可在隐私设置中撤回发送授权。")
                            : String(localized: "确认发送后，所选模型会收到消息、上下文、附件及启用的记忆。实时语音将麦克风音频发往所选语音服务。你可在隐私设置中撤回发送授权。")
                    )

                    Text(AIDataConsentSheet.webSearchGroundingSummary)
                        .font(.subheadline)
                    Text("已批准的 MCP 工具名及参数会发送至配置的服务器，结果可交给回答模型。启用 BYOK 向量检索后，检索词和用于建立索引的书籍片段会发往选定的向量接口。")
                        .font(.subheadline)

                    policyBlock(
                        title: String(localized: "3. 本机存储、备份加密与删除控制"),
                        detail: String(localized: "所有 API 密钥、备用密钥与敏感自定义请求头均存储在受系统硬件级保护的 iOS Keychain 中；会话、知识库与用量账本保存在沙盒内 SwiftData 数据库。普通备份会自动剥离全部密钥与含私密凭据的端点；加密备份采用 Apple CryptoKit（PBKDF2-HMAC-SHA256 + AES-256-GCM）在本地完成加解密，密码仅由你本人掌握。删除对话、清空历史或移除服务商将同步清理对应本地记录与钥匙串凭据。")
                    )

                    Text("启用 WebDAV 同步时，所选主机会保存加密快照并接收连接信息。你可关闭同步，并在该主机删除远程副本。")
                        .font(.subheadline)

                    policyBlock(
                        title: String(localized: "4. 系统扩展、权限与安全防护"),
                        detail: String(localized: "分享扩展通过本机 App Group 与主应用交换数据。实时活动默认只显示生成进度，你可以在隐私设置中开启或关闭回答预览。夜奔不会自行访问网页或订阅源。通过服务商读取时，只接受公开 HTTPS 网址，并在发送前显示目的地。Spotlight 索引默认关闭。脱敏诊断日志在本机生成，分享时由你选择接收方。")
                    )
                }
            }
            .padding()
        }
        .navigationTitle("隐私政策说明")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func policyBlock(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
