import SwiftData
import SwiftUI
import FugueCore

/// The phone and tablet navigate differently but expose the same settings and search terms.
@MainActor
struct SettingsDirectory {
    let providers: [ProviderConfig]
    let searchText: String

    enum Destination: Hashable {
        case overview
        case provider(UUID)
        case newChatDefaults
        case appearance
        case voice
        case lab(LabMode)
        case usageLedger
        case modelBenchmark
        case tokenSavings
        case webSearch
        case mcpServers
        case personalMemory
        case knowledgeSearch
        case quickEntryGuide
        case scheduledTaskGroups
        case backupAndPrivacy
        case webDAV
        case privacyLock
        case about

        private static let fixedStorageKeys: [(Destination, String)] = [
            (.overview, "overview"), (.newChatDefaults, "newChatDefaults"), (.appearance, "appearance"),
            (.voice, "voice"), (.usageLedger, "usageLedger"), (.modelBenchmark, "modelBenchmark"), (.tokenSavings, "tokenSavings"),
            (.webSearch, "webSearch"), (.mcpServers, "mcpServers"), (.personalMemory, "personalMemory"),
            (.knowledgeSearch, "knowledgeSearch"), (.quickEntryGuide, "quickEntryGuide"), (.scheduledTaskGroups, "scheduledTaskGroups"),
            (.backupAndPrivacy, "backupAndPrivacy"), (.webDAV, "webDAV"),
            (.privacyLock, "privacyLock"), (.about, "about")
        ]

        var storageKey: String {
            switch self {
            case .provider(let id): return "provider:\(id.uuidString)"
            case .lab(let mode): return "lab:\(mode.rawValue)"
            default: return Self.fixedStorageKeys.first { $0.0 == self }?.1 ?? "overview"
            }
        }

        init?(storageKey: String) {
            if storageKey.hasPrefix("provider:"),
               let id = UUID(uuidString: String(storageKey.dropFirst("provider:".count))) {
                self = .provider(id)
            } else if storageKey.hasPrefix("lab:"),
                      let mode = LabMode(rawValue: String(storageKey.dropFirst("lab:".count))) {
                self = .lab(mode)
            } else if let match = Self.fixedStorageKeys.first(where: { $0.1 == storageKey }) {
                self = match.0
            } else {
                return nil
            }
        }
    }

    var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func matchesSearch(_ candidates: String...) -> Bool {
        guard !trimmedSearch.isEmpty else { return true }
        return candidates.contains { $0.localizedStandardContains(trimmedSearch) }
    }

    var accounts: [ProviderConfig] {
        providers.filter { $0.hasAuthentication || !$0.extraAPIKeys.isEmpty || NetworkLocation.isLocalOrPrivate(baseURL: $0.baseURL) }
    }

    private var pendingProviders: [ProviderConfig] {
        let ids = Set(accounts.map(\.id))
        return providers.filter { !ids.contains($0.id) }
    }

    private func filterProviders(_ list: [ProviderConfig]) -> [ProviderConfig] {
        guard !trimmedSearch.isEmpty else { return list }
        return list.filter { provider in
            matchesSearch(provider.name, provider.baseURL)
                || provider.models.contains { matchesSearch($0.displayName, $0.id) }
        }
    }

    var filteredAccounts: [ProviderConfig] { filterProviders(accounts) }
    var filteredPendingProviders: [ProviderConfig] { filterProviders(pendingProviders) }

    struct Item: Identifiable {
        let destination: Destination
        let title: String
        let keywords: String
        let symbol: String
        var id: Destination { destination }
    }

    private var chatAndDisplayCatalog: [Item] {
        [
            Item(destination: .newChatDefaults, title: String(localized: "新对话默认设置"), keywords: "默认 模型 斜杠 指令 模板 new chat default slash prompt", symbol: "bubble.left.and.text.bubble.right"),
            Item(destination: .appearance, title: String(localized: "阅读与交互偏好"), keywords: "外观 主题 字体 衬线 极简 模块 预设 场景 确认 appearance theme font preset review", symbol: "eyeglasses"),
            Item(destination: .voice, title: String(localized: "语音转写与自然朗读"), keywords: "语音 朗读 听写 TTS voice speech", symbol: "waveform")
        ]
    }

    private var usageAndBudgetCatalog: [Item] {
        [
            Item(destination: .tokenSavings, title: String(localized: "Token 用量与节省"), keywords: "token 节省 缓存 摘要 cache budget", symbol: "slider.horizontal.3"),
            Item(destination: .usageLedger, title: String(localized: "用量与费用账本"), keywords: "用量 费用 预算 账本 usage ledger cost budget", symbol: "chart.bar.xaxis"),
        ]
    }

    private var advancedCatalog: [Item] {
        let labs = LabMode.allCases.map { mode in
            Item(destination: .lab(mode), title: mode.title, keywords: "模型工具 实验室 lab workshop", symbol: mode.symbol)
        }
        return [
            Item(destination: .modelBenchmark, title: String(localized: "模型测速"), keywords: "模型 测速 基准 性能 benchmark speed", symbol: "bolt.horizontal.circle"),
            Item(destination: .webSearch, title: String(localized: "联网搜索"), keywords: "联网 搜索 tavily exa brave searxng web search grounding", symbol: "globe"),
            Item(destination: .mcpServers, title: String(localized: "MCP 外部工具服务"), keywords: "mcp tool remote plugin server 工具 插件", symbol: "puzzlepiece.extension"),
            Item(destination: .personalMemory, title: String(localized: "个人长期记忆"), keywords: "记忆 memory", symbol: "brain.head.profile"),
            Item(destination: .knowledgeSearch, title: String(localized: "全文检索与知识库索引"), keywords: "全文 检索 索引 知识库 FTS search index", symbol: "magnifyingglass.circle"),
            Item(destination: .scheduledTaskGroups, title: String(localized: "AI 任务组", table: "TaskGroups"), keywords: "定时 自动化 锁屏 快捷指令 scheduled tasks shortcuts", symbol: "clock.arrow.circlepath"),
            Item(destination: .quickEntryGuide, title: String(localized: "小组件、控制中心与操作按钮"), keywords: "小组件 快捷指令 控制中心 widget shortcut", symbol: "square.grid.2x2")
        ] + labs
    }

    private var securityCatalog: [Item] {
        [
            Item(destination: .backupAndPrivacy, title: String(localized: "导出与恢复备份"), keywords: "备份 导出 恢复 backup export import", symbol: "externaldrive.badge.timemachine"),
            Item(destination: .webDAV, title: String(localized: "WebDAV 加密云同步"), keywords: "webdav 云同步 sync", symbol: "icloud.and.arrow.up"),
            Item(destination: .privacyLock, title: String(localized: "隐私锁与防窥遮罩"), keywords: "隐私 锁 指纹 面容 touchid faceid privacy lock", symbol: AppLockController.shared.biometryKind.systemImage),
            Item(destination: .about, title: String(localized: "关于与隐私声明"), keywords: "关于 隐私 协议 版本 about privacy", symbol: "info.circle")
        ]
    }

    private func filteredItems(_ items: [Item]) -> [Item] {
        items.filter { matchesSearch($0.title, $0.keywords) }
    }

    var chatAndDisplayItems: [Item] { filteredItems(chatAndDisplayCatalog) }
    var usageAndBudgetItems: [Item] { filteredItems(usageAndBudgetCatalog) }
    var advancedItems: [Item] { filteredItems(advancedCatalog) }
    var securityItems: [Item] { filteredItems(securityCatalog) }

    var allDirectoryNavItems: [Item] {
        chatAndDisplayCatalog + usageAndBudgetCatalog + advancedCatalog + securityCatalog
    }

    var matchesLanguageButton: Bool {
        matchesSearch(String(localized: "应用语言"), AppLanguageSettings.currentDisplayName(), "language locale")
    }

    var hasAnyDirectorySearchMatches: Bool {
        !filteredAccounts.isEmpty
            || !filteredPendingProviders.isEmpty
            || !chatAndDisplayItems.isEmpty
            || matchesLanguageButton
            || !usageAndBudgetItems.isEmpty
            || !advancedItems.isEmpty
            || !securityItems.isEmpty
    }

}

struct SettingsDetailPanel: View {
    @Environment(\.modelContext) private var modelContext
    let selection: SettingsDirectory.Destination
    let workspace: SettingsWorkspaceController
    let onClose: (() -> Void)?

    var body: some View {
        switch selection {
        case .overview, .provider:
            EmptyView()
        case .newChatDefaults:
            NewChatDefaultsView()
        case .appearance:
            AppearanceSettingsView()
        case .voice:
            VoiceSettingsView()
        case .lab(let mode):
            ModelWorkshop(mode: mode)
                .id(mode)
        case .tokenSavings:
            TokenSavingsSettingsView()
        case .usageLedger:
            RequestLedgerView(onClose: nil)
        case .modelBenchmark:
            RequestLedgerView(benchmarkOnly: true, benchmarkWorkspace: workspace)
        case .webSearch:
            SearchSettingsView()
        case .mcpServers:
            MCPServersSettingsView()
        case .personalMemory:
            PersonalMemoryView()
        case .knowledgeSearch:
            KnowledgeSearchSettingsView()
        case .scheduledTaskGroups:
            ScheduledGroupsSettings()
        case .quickEntryGuide:
            SystemQuickEntryGuideView(onDismissSettings: onClose)
        case .backupAndPrivacy:
            backupPanel
        case .webDAV:
            WebDAVSyncView()
        case .privacyLock:
            PrivacyLockSettingsView()
        case .about:
            AboutAndPrivacyView()
        }
    }

    private var backupPanel: some View {
        List {
            Section {
                SettingsBackupActionRows(
                    workspace: workspace,
                    modelContext: modelContext,
                    directConnectSubtitle: "API Key 加密存储于 iOS 系统 Keychain，所有请求由本机直接发往你配置的 API 地址。",
                    shareTint: Color.accentColor
                )
            } header: {
                Text("导出与恢复备份")
            } footer: {
                Text("导入会补回缺失的对话、附件与分支，并保留本机已有配置。普通备份会省略密钥、敏感请求头及自定义路径地址；使用「加密导出完整备份」时才会以密码加密包含 API Key 与完整连接地址。")
                Text("导入会保留备份中的个人记忆。新恢复的对话默认不把记忆发给模型；需要时，在该对话的「系统提示词与参数」中重新开启和选择。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle("导出与恢复备份")
        .navigationBarTitleDisplayMode(.inline)
    }
}
