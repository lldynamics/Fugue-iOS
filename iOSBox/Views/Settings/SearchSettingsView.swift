import SwiftUI
import UIKit
import FugueCore

struct SearchSettingsKeyManager {
    let engine: WebSearchEngine
    let account: String

    init(account: String = TavilySearchClient.keychainAccount, engine: WebSearchEngine = .tavily) {
        self.engine = engine
        self.account = account
    }

    init(engine: WebSearchEngine) {
        self.engine = engine
        self.account = engine.keychainAccount
    }

    func loadSavedKey() -> String {
        ProviderCredentialStore.loadSearchSecret(account: account)
    }

    @discardableResult
    func saveKey(_ rawDraftKey: String) -> Bool {
        ProviderCredentialStore.saveSearchSecret(rawDraftKey, account: account)
    }

    func hasUnsavedChanges(draftKey: String, savedKey: String) -> Bool {
        draftKey.trimmingCharacters(in: .whitespacesAndNewlines) != savedKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func needsSearXNGTokenReview(draftURL: String, savedURL: String, token: String) -> Bool {
        !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !WebSearchClient.sameSearXNGDestination(draftURL, savedURL)
    }

    static func commitSearXNGConfiguration(token: String, address: String,
                                          saveToken: (String) -> Bool, saveAddress: (String) -> Void) -> Bool {
        guard saveToken(token) else { return false }
        saveAddress(address.trimmingCharacters(in: .whitespacesAndNewlines))
        return true
    }

    func testDraftKey(
        _ rawDraftKey: String,
        savedKey: String,
        baseURL: String? = nil,
        query: String = "Swift programming language",
        session: URLSession? = nil
    ) async -> (isError: Bool, message: String) {
        let trimmed = rawDraftKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasUnsaved = hasUnsavedChanges(draftKey: trimmed, savedKey: savedKey)
        do {
            let evidence: SearchEvidence
            if engine == .tavily {
                evidence = try await TavilySearchClient.search(query: query, apiKey: trimmed, session: session)
            } else {
                evidence = try await WebSearchClient.search(
                    query: query,
                    engine: engine,
                    apiKeyOverride: trimmed,
                    baseURLOverride: baseURL,
                    session: session
                )
            }
            if hasUnsaved {
                return (false, String(localized: "测试成功，返回 \(evidence.sources.count) 条有效来源。请点按「保存」以保存此密钥。"))
            }
            return (false, String(localized: "测试成功，返回 \(evidence.sources.count) 条有效来源。"))
        } catch {
            return (true, error.localizedDescription)
        }
    }
}

struct SearchSettingsView: View {
    @State private var preferences = AppPreferences.shared
    @State private var apiKey = ""
    @State private var savedAPIKey = ""
    @State private var searxngURL = ""
    @State private var savedSearxngURL = ""
    @State private var showKey = false
    @State private var notice: String?
    @State private var isTesting = false
    @State private var testResult: (isError: Bool, message: String)?
    @State private var confirmedSearxngTokenTransfer = false

    private var keyManager: SearchSettingsKeyManager {
        SearchSettingsKeyManager(engine: preferences.activeWebSearchEngine)
    }

    private var hasUnsavedKeyEdits: Bool {
        keyManager.hasUnsavedChanges(draftKey: apiKey, savedKey: savedAPIKey)
            || (preferences.activeWebSearchEngine == .searxng
                && searxngURL.trimmingCharacters(in: .whitespacesAndNewlines) != savedSearxngURL.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var keyPlaceholder: String {
        switch preferences.activeWebSearchEngine {
        case .tavily: return "Tavily API Key"
        case .exa: return "Exa API Key"
        case .brave: return "Brave Search API Key"
        case .searxng: return String(localized: "可选访问令牌（Bearer Token）")
        }
    }

    private var needsSearxngTokenReview: Bool {
        preferences.activeWebSearchEngine == .searxng &&
            SearchSettingsKeyManager.needsSearXNGTokenReview(draftURL: searxngURL, savedURL: savedSearxngURL, token: apiKey)
    }

    var body: some View {
        Form {
            Section("搜索引擎") {
                Picker("第三方搜索引擎", selection: $preferences.activeWebSearchEngine) {
                    ForEach(WebSearchEngine.allCases) { engine in
                        Text(verbatim: engine.displayName).tag(engine)
                    }
                }
                .accessibilityIdentifier("search.enginePicker")
            }

            Section {
                if preferences.activeWebSearchEngine == .searxng {
                    TextField("SearXNG 实例地址（例如 https://search.example.com）", text: $searxngURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: searxngURL) { _, _ in
                            notice = nil
                            confirmedSearxngTokenTransfer = false
                        }
                        .accessibilityIdentifier("search.searxngURL")
                }

                HStack(spacing: 8) {
                    Group {
                        if showKey {
                            TextField(keyPlaceholder, text: $apiKey)
                        } else {
                            SecureField(keyPlaceholder, text: $apiKey)
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: apiKey) { _, _ in
                        notice = nil
                        confirmedSearxngTokenTransfer = false
                    }

                    Button {
                        showKey.toggle()
                    } label: {
                        Image(systemName: showKey ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(showKey ? String(localized: "隐藏密钥") : String(localized: "显示密钥"))

                    Button("粘贴") {
                        if let text = UIPasteboard.general.string {
                            apiKey = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.borderless)
                }

                if needsSearxngTokenReview {
                    Toggle("允许将此令牌发送至所填写的 SearXNG 地址", isOn: $confirmedSearxngTokenTransfer)
                }

                Button("保存") {
                    let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let ok: Bool
                    if preferences.activeWebSearchEngine == .searxng {
                        ok = SearchSettingsKeyManager.commitSearXNGConfiguration(token: trimmed, address: searxngURL,
                            saveToken: { keyManager.saveKey($0) }, saveAddress: { cleanURL in
                                preferences.searxngBaseURL = cleanURL
                                searxngURL = cleanURL
                                savedSearxngURL = cleanURL
                            })
                    } else {
                        ok = keyManager.saveKey(trimmed)
                    }
                    NotificationCenter.default.post(name: .iosBoxCredentialsChanged, object: nil)
                    if ok {
                        apiKey = trimmed
                        savedAPIKey = trimmed
                        if preferences.activeWebSearchEngine == .searxng {
                            notice = savedSearxngURL.isEmpty ? String(localized: "已清空 SearXNG 配置") : String(localized: "已保存")
                        } else {
                            notice = trimmed.isEmpty ? String(localized: "已移除已保存的密钥") : String(localized: "已保存")
                        }
                    } else {
                        notice = String(localized: "无法保存到钥匙串，请重试。")
                    }
                }
                .disabled(needsSearxngTokenReview && !confirmedSearxngTokenTransfer)

                Button {
                    Task { await runTestSearch() }
                } label: {
                    HStack(spacing: 8) {
                        if isTesting {
                            ProgressView().controlSize(.small)
                        }
                        Text("测试搜索")
                    }
                }
                .disabled(isTesting || (needsSearxngTokenReview && !confirmedSearxngTokenTransfer))

                if let notice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if hasUnsavedKeyEdits {
                    Text("配置已修改，点击「保存」后正式生效。")
                        .font(.footnote)
                        .foregroundStyle(DS.StatusText.warning)
                }
                if let testResult {
                    Label(testResult.message, systemImage: testResult.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(testResult.isError ? .orange : .green)
                }
                if let console = preferences.activeWebSearchEngine.consoleURL {
                    Link("\(preferences.activeWebSearchEngine.displayName) 控制台 / 文档", destination: console)
                }
            } header: {
                Text("第三方联网搜索（\(preferences.activeWebSearchEngine.displayName)）")
            } footer: {
                Text("密钥仅存入本机钥匙串，不写入普通备份或分享扩展。「测试搜索」仅验证当前输入框中的配置，不会覆盖已保存的配置；清空后点击「保存」可移除。")
            }

            Section {
                Text("发送前打开「联网搜索」并确认搜索词。只把该搜索词发给所选搜索引擎，不发送记忆、附件或聊天历史；来源摘要会发给回答模型。")
                Text("每次最多保留 5 个 HTTPS 来源。失败时停止本次回答；请修改搜索词，或关闭联网搜索重新发送。")
            }

            Section("服务商原生联网（免第三方搜索 Key）") {
                Text("未配置第三方搜索时，在对话输入栏点按「联网」或在「发送选项」开启「服务商原生联网」，会直接向支持联网的接口请求内置检索（Gemini Google Search、Anthropic Web Search、OpenAI / OpenRouter Web Search），如网关不支持则自动回退。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle("联网搜索")
        .onAppear {
            loadCurrentEngineDraft()
        }
        .onChange(of: preferences.activeWebSearchEngine) { _, _ in
            loadCurrentEngineDraft()
            NotificationCenter.default.post(name: .iosBoxCredentialsChanged, object: nil)
        }
    }

    private func loadCurrentEngineDraft() {
        let loaded = keyManager.loadSavedKey()
        apiKey = loaded
        savedAPIKey = loaded
        let loadedURL = preferences.searxngBaseURL
        searxngURL = loadedURL
        savedSearxngURL = loadedURL
        notice = nil
        testResult = nil
        confirmedSearxngTokenTransfer = false
    }

    private func runTestSearch() async {
        guard !needsSearxngTokenReview || confirmedSearxngTokenTransfer else { return }
        isTesting = true
        testResult = nil
        defer { isTesting = false }
        testResult = await keyManager.testDraftKey(
            apiKey,
            savedKey: savedAPIKey,
            baseURL: preferences.activeWebSearchEngine == .searxng ? searxngURL : nil
        )
    }
}
