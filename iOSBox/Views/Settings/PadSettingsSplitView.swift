import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Dual-column iPadOS Settings.app-style workspace that renders the full Provider & Settings
/// directory on the left and displays the selected provider or setting panel live on the right.
struct PadSettingsSplitView: View {
    enum Destination: Hashable {
        case overview
        case provider(UUID)
        case newChatDefaults
        case appearance
        case voice
        case lab(LabMode)
        case usageLedger
        case tokenSavings
        case webSearch
        case mcpServers
        case personalMemory
        case knowledgeSearch
        case quickEntryGuide
        case backupAndPrivacy
        case webDAV
        case s3Sync
        case privacyLock
        case about

        var storageKey: String {
            switch self {
            case .overview: return "overview"
            case .provider(let id): return "provider:\(id.uuidString)"
            case .newChatDefaults: return "newChatDefaults"
            case .appearance: return "appearance"
            case .voice: return "voice"
            case .lab(let mode): return "lab:\(mode.rawValue)"
            case .usageLedger: return "usageLedger"
            case .tokenSavings: return "tokenSavings"
            case .webSearch: return "webSearch"
            case .mcpServers: return "mcpServers"
            case .personalMemory: return "personalMemory"
            case .knowledgeSearch: return "knowledgeSearch"
            case .quickEntryGuide: return "quickEntryGuide"
            case .backupAndPrivacy: return "backupAndPrivacy"
            case .webDAV: return "webDAV"
            case .s3Sync: return "s3Sync"
            case .privacyLock: return "privacyLock"
            case .about: return "about"
            }
        }

        init?(storageKey: String) {
            if storageKey.hasPrefix("provider:"),
               let id = UUID(uuidString: String(storageKey.dropFirst("provider:".count))) {
                self = .provider(id)
                return
            }
            if storageKey.hasPrefix("lab:"),
               let mode = LabMode(rawValue: String(storageKey.dropFirst("lab:".count))) {
                self = .lab(mode)
                return
            }
            switch storageKey {
            case "overview": self = .overview
            case "newChatDefaults": self = .newChatDefaults
            case "appearance": self = .appearance
            case "voice": self = .voice
            case "usageLedger": self = .usageLedger
            case "tokenSavings": self = .tokenSavings
            case "webSearch": self = .webSearch
            case "mcpServers": self = .mcpServers
            case "personalMemory": self = .personalMemory
            case "knowledgeSearch": self = .knowledgeSearch
            case "quickEntryGuide": self = .quickEntryGuide
            case "backupAndPrivacy": self = .backupAndPrivacy
            case "webDAV": self = .webDAV
            case "s3Sync": self = .s3Sync
            case "privacyLock": self = .privacyLock
            case "about": self = .about
            default: return nil
            }
        }
    }

    private struct ActionAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @Binding var selection: Destination
    @State private var searchText = ""
    @State private var showAddSheet = false
    @State private var connectionDraft: ProviderSetupDraft?
    @State private var isBatchProbing = false
    @State private var probeTimes: [UUID: Int] = [:]
    @State private var exportedBackupURL: URL?
    @State private var isExporting = false
    @State private var isImporting = false
    @State private var showImporter = false
    @State private var showExportPasswordAlert = false
    @State private var includeDraftsInBackup = false
    @State private var recoveryPlan: BackupRecoveryPlan?
    @State private var exportPassword = ""
    @State private var pendingEncryptedImportURL: URL?
    @State private var importPassword = ""
    @State private var actionAlert: ActionAlert?
    @State private var providerPendingDeletion: ProviderConfig?
    @State private var preferences = AppPreferences.shared
    @State private var balanceStore = ProviderBalanceStore.shared
    @State private var webDAVCoordinator = CloudSyncRuntime.shared.webDAV
    @State private var s3Coordinator = CloudSyncRuntime.shared.s3
    @State private var mcpStore = MCPServerStore.shared

    private var webDAVStatusBadge: (text: String, color: Color) {
        if webDAVCoordinator.isSyncing {
            return (String(localized: "同步中…"), .secondary)
        }
        if webDAVCoordinator.lastSyncError != nil {
            return (String(localized: "同步异常"), DS.StatusText.error)
        }
        if preferences.webDAVServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (String(localized: "未配置"), .secondary)
        }
        if let lastSync = preferences.webDAVLastSyncAt {
            return (lastSync.formatted(.relative(presentation: .named)), DS.StatusText.success)
        }
        return (preferences.webDAVAutoSyncEnabled ? String(localized: "已开启") : String(localized: "已配置"), .secondary)
    }

    private var s3StatusBadge: (text: String, color: Color) {
        if s3Coordinator.isSyncing {
            return (String(localized: "同步中…"), .secondary)
        }
        if s3Coordinator.lastError != nil {
            return (String(localized: "同步异常"), DS.StatusText.error)
        }
        if !s3Coordinator.isConfigured {
            return (String(localized: "未配置"), .secondary)
        }
        if let lastSync = s3Coordinator.lastSyncAt {
            return (lastSync.formatted(.relative(presentation: .named)), DS.StatusText.success)
        }
        return (s3Coordinator.autoSyncEnabled ? String(localized: "已开启") : String(localized: "已配置"), .secondary)
    }

    private var mcpStatusBadge: String {
        let enabledCount = mcpStore.servers.filter(\.isEnabled).count
        if mcpStore.servers.isEmpty {
            return String(localized: "未配置")
        }
        return String(localized: "已启用 \(enabledCount)/\(mcpStore.servers.count)")
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matchesSearch(_ candidates: String...) -> Bool {
        guard !trimmedSearch.isEmpty else { return true }
        return candidates.contains { $0.localizedStandardContains(trimmedSearch) }
    }

    private var accounts: [ProviderConfig] {
        providers.filter { $0.hasAuthentication || !$0.extraAPIKeys.isEmpty || NetworkLocation.isLocalOrPrivate(baseURL: $0.baseURL) }
    }

    private var pendingProviders: [ProviderConfig] {
        let ids = Set(accounts.map(\.id))
        return providers.filter { !ids.contains($0.id) }
    }

    private var filteredAccounts: [ProviderConfig] {
        guard !trimmedSearch.isEmpty else { return accounts }
        return accounts.filter { provider in
            matchesSearch(provider.name, provider.baseURL)
                || provider.models.contains { matchesSearch($0.displayName, $0.id) }
        }
    }

    private var filteredPendingProviders: [ProviderConfig] {
        guard !trimmedSearch.isEmpty else { return pendingProviders }
        return pendingProviders.filter { provider in
            matchesSearch(provider.name, provider.baseURL)
                || provider.models.contains { matchesSearch($0.displayName, $0.id) }
        }
    }

    private var showsProviderToolbarActions: Bool {
        switch selection {
        case .overview, .provider:
            return true
        default:
            return false
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 720
            NavigationStack {
                HStack(spacing: 0) {
                    if wide || selection == .overview {
                        VStack(spacing: 0) {
                            PadDirectorySearchBar(
                                text: $searchText,
                                placeholder: String(localized: "搜索设置或服务商")
                            )
                            .padding(.horizontal, DS.Spacing.sm)
                            .padding(.top, DS.Spacing.xs)
                            leftDirectory
                        }
                        .frame(width: wide ? min(336, max(268, geometry.size.width * 0.34)) : nil)
                        .background(DS.Surface.grouped)
                    }
                    if wide { Divider() }
                    if wide || selection != .overview {
                        constrainedRightDetail
                            .id(selection)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .navigationTitle(activeNavigationTitle)
                .navigationBarTitleDisplayMode(.inline)
                .navigationBarBackButtonHidden(!wide && selection != .overview)
                .toolbar {
                    if !wide && selection != .overview {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { selection = .overview } label: {
                                Label("设置目录", systemImage: "chevron.backward")
                                    .labelStyle(.titleAndIcon)
                            }
                            .hoverEffect(.highlight)
                        }
                    } else {
                        PadCompactSpaceToolbarContent()
                    }
                    if showsProviderToolbarActions && (wide || selection == .overview) {
                        settingsToolbarItems
                    }
                }
            }
        }
        .sheet(isPresented: $showAddSheet) {
            AddProviderSheet { created in
                selection = .provider(created.id)
            }
        }
        .sheet(item: $connectionDraft) { draft in
            QuickKeySetupSheet(draft: draft) { provider, _ in
                selection = .provider(provider.id)
            }
        }
        .sheet(item: $recoveryPlan) { plan in
            BackupRecoverySheet(plan: plan) { selected in
                recoveryPlan = nil
                do {
                    let summary = try plan.apply(selected, in: modelContext)
                    actionAlert = ActionAlert(title: summary.title, message: summary.description)
                } catch {
                    actionAlert = ActionAlert(title: String(localized: "导入失败"), message: error.localizedDescription)
                }
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [
                UTType(filenameExtension: FugueV2Constants.backupFileExtension) ?? .data,
                .zip,
                .json
            ]
        ) { result in
            switch result {
            case .success(let url):
                Task { await importBackup(from: url) }
            case .failure(let error):
                actionAlert = ActionAlert(title: String(localized: "无法打开文件"), message: error.localizedDescription)
            }
        }
        .alert(item: $actionAlert) { alert in
            Alert(title: Text(alert.title), message: Text(alert.message), dismissButton: .default(Text("好")))
        }
        .alert("设置加密备份密码", isPresented: $showExportPasswordAlert) {
            SecureField("至少 8 位字符的密码", text: $exportPassword)
            Button("取消", role: .cancel) { exportPassword = "" }
            Button("加密生成") {
                let pwd = exportPassword
                exportPassword = ""
                Task { await exportEncryptedBackup(password: pwd) }
            }
        } message: {
            Text("将使用 AES-GCM 加密导出所有对话、服务商自定义地址及 API Key。请设置至少 8 位密码并妥善保管，遗忘后无法恢复。")
        }
        .alert(
            "确认删除服务商？",
            isPresented: Binding(get: { providerPendingDeletion != nil }, set: { if !$0 { providerPendingDeletion = nil } }),
            presenting: providerPendingDeletion
        ) { provider in
            Button("取消", role: .cancel) { providerPendingDeletion = nil }
            Button("删除并清除密钥", role: .destructive) {
                providerPendingDeletion = nil
                do {
                    let deletedID = try SystemIntegration.shared.deleteProvider(provider, in: modelContext)
                    if selection == .provider(deletedID) {
                        selection = .overview
                    }
                } catch {
                    actionAlert = ActionAlert(title: String(localized: "删除服务商失败"), message: error.localizedDescription)
                }
            }
        } message: { provider in
            Text("将移除「\(provider.name)」及其保存在本机钥匙串中的 API Key 与敏感请求头。")
        }
        .alert(
            "输入备份解密密码",
            isPresented: Binding(
                get: { pendingEncryptedImportURL != nil },
                set: {
                    if !$0 {
                        if let temp = pendingEncryptedImportURL { try? FileManager.default.removeItem(at: temp) }
                        pendingEncryptedImportURL = nil
                        importPassword = ""
                    }
                }
            )
        ) {
            SecureField("加密备份密码", text: $importPassword)
            Button("取消", role: .cancel) {
                if let temp = pendingEncryptedImportURL { try? FileManager.default.removeItem(at: temp) }
                pendingEncryptedImportURL = nil
                importPassword = ""
            }
            Button("解密并预览") {
                if let fileURL = pendingEncryptedImportURL {
                    let pwd = importPassword
                    pendingEncryptedImportURL = nil
                    importPassword = ""
                    Task { await applyEncryptedBackup(from: fileURL, password: pwd) }
                }
            }
        } message: {
            Text("输入密码后可以查看备份中的资料并选择要恢复的项目。")
        }
    }

    @ToolbarContentBuilder
    private var settingsToolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if accounts.contains(where: \.isReadyForChat) {
                Button {
                    Task { await probeAllReadyProviders() }
                } label: {
                    if isBatchProbing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("一键测速", systemImage: "bolt.horizontal.circle")
                    }
                }
                .disabled(isBatchProbing)
            }

            Button {
                showAddSheet = true
            } label: {
                Label("手动添加服务商", systemImage: "plus")
            }
        }
    }

    private struct SettingNavItem: Identifiable {
        let destination: Destination
        let title: String
        let keywords: String
        let symbol: String
        var id: Destination { destination }
    }

    private var chatAndDisplayItems: [SettingNavItem] {
        [
            SettingNavItem(destination: .newChatDefaults, title: String(localized: "新对话默认设置"), keywords: "默认 模型 助手 new chat default", symbol: "bubble.left.and.text.bubble.right"),
            SettingNavItem(destination: .appearance, title: String(localized: "阅读与交互偏好"), keywords: "外观 主题 字体 衬线 极简 模块 appearance theme font", symbol: "textformat.size"),
            SettingNavItem(destination: .voice, title: String(localized: "语音转写与自然朗读"), keywords: "语音 朗读 听写 TTS voice speech", symbol: "waveform")
        ].filter { matchesSearch($0.title, $0.keywords) }
    }

    private var usageAndNetworkItems: [SettingNavItem] {
        [
            SettingNavItem(destination: .tokenSavings, title: String(localized: "Token 用量与节省"), keywords: "token 节省 缓存 摘要 cache budget", symbol: "slider.horizontal.3"),
            SettingNavItem(destination: .usageLedger, title: String(localized: "用量与费用账本"), keywords: "用量 费用 测速 账本 usage ledger cost", symbol: "chart.bar.xaxis"),
            SettingNavItem(destination: .webSearch, title: String(localized: "联网搜索"), keywords: "联网 搜索 tavily exa brave searxng web search grounding", symbol: "globe"),
            SettingNavItem(destination: .mcpServers, title: String(localized: "MCP 外部工具服务"), keywords: "mcp tool remote plugin server 工具 插件", symbol: "puzzlepiece.extension")
        ].filter { matchesSearch($0.title, $0.keywords) }
    }

    private var labItems: [LabMode] {
        LabMode.allCases.filter { matchesSearch($0.title, "模型工具 实验室 lab workshop") }
    }

    private var advancedItems: [SettingNavItem] {
        [
            SettingNavItem(destination: .personalMemory, title: String(localized: "个人长期记忆"), keywords: "记忆 memory", symbol: "brain.head.profile"),
            SettingNavItem(destination: .knowledgeSearch, title: String(localized: "全文检索与知识库索引"), keywords: "全文 检索 索引 知识库 FTS search index", symbol: "magnifyingglass.circle"),
            SettingNavItem(destination: .quickEntryGuide, title: String(localized: "小组件、控制中心与操作按钮"), keywords: "小组件 快捷指令 控制中心 widget shortcut", symbol: "square.grid.2x2")
        ].filter { matchesSearch($0.title, $0.keywords) }
    }

    private var securityItems: [SettingNavItem] {
        [
            SettingNavItem(destination: .backupAndPrivacy, title: String(localized: "导出与恢复备份"), keywords: "备份 导出 恢复 backup export import", symbol: "externaldrive.badge.timemachine"),
            SettingNavItem(destination: .webDAV, title: String(localized: "WebDAV 加密云同步"), keywords: "webdav 云同步 sync", symbol: "icloud.and.arrow.up"),
            SettingNavItem(destination: .s3Sync, title: String(localized: "S3 / R2 加密对象存储同步"), keywords: "s3 r2 b2 minio cloudflare 对象存储 云同步 sync", symbol: "externaldrive.badge.icloud"),
            SettingNavItem(destination: .privacyLock, title: String(localized: "隐私锁与防窥遮罩"), keywords: "隐私 锁 面容 faceid privacy lock", symbol: "faceid"),
            SettingNavItem(destination: .about, title: String(localized: "关于与隐私声明"), keywords: "关于 隐私 协议 版本 about privacy", symbol: "info.circle")
        ].filter { matchesSearch($0.title, $0.keywords) }
    }

    private var matchesLanguageButton: Bool {
        matchesSearch(String(localized: "应用语言"), AppLanguageSettings.currentDisplayName(), "language locale")
    }

    private var hasAnyDirectorySearchMatches: Bool {
        !filteredAccounts.isEmpty
            || !filteredPendingProviders.isEmpty
            || !chatAndDisplayItems.isEmpty
            || matchesLanguageButton
            || !usageAndNetworkItems.isEmpty
            || !labItems.isEmpty
            || !advancedItems.isEmpty
            || !securityItems.isEmpty
    }

    private var leftDirectory: some View {
        List {
            if trimmedSearch.isEmpty {
                Section {
                    Button {
                        connectionDraft = ProviderSetupDraft()
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("连接模型").font(.subheadline.weight(.semibold))
                                Text("OpenAI 官方、OpenRouter 或其他服务商")
                                    .font(.caption)
                                    .foregroundStyle(DS.Surface.inkSecondary)
                            }
                        } icon: {
                            Image(systemName: "plus.circle.fill")
                                .foregroundStyle(theme.readableText)
                        }
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("settings.connectModel")
                }
            }

            if !trimmedSearch.isEmpty && !hasAnyDirectorySearchMatches {
                ContentUnavailableView.search(text: trimmedSearch)
                    .listRowBackground(Color.clear)
            }

            if !filteredAccounts.isEmpty {
                Section("已保存的服务商") {
                    ForEach(filteredAccounts) { provider in
                        providerRow(provider)
                    }
                }
            }

            if !filteredPendingProviders.isEmpty {
                Section("待配置的服务商（\(filteredPendingProviders.count)）") {
                    ForEach(filteredPendingProviders) { provider in
                        providerRow(provider)
                    }
                }
            }

            if !chatAndDisplayItems.isEmpty || matchesLanguageButton {
                Section {
                    ForEach(chatAndDisplayItems) { item in
                        navRowVerbatim(item.destination, title: item.title, symbol: item.symbol)
                    }
                    if matchesLanguageButton {
                        AppLanguageSettingsButton(font: .subheadline)
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                            .hoverEffect(.highlight)
                            .listRowInsets(EdgeInsets(top: 7, leading: 14, bottom: 7, trailing: 14))
                            .listRowBackground(
                                RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                                    .fill(DS.Surface.card)
                                    .padding(.vertical, 1)
                            )
                    }
                } header: {
                    Text("对话与显示").foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            if !usageAndNetworkItems.isEmpty {
                Section {
                    ForEach(usageAndNetworkItems) { item in
                        navRowVerbatim(item.destination, title: item.title, symbol: item.symbol)
                    }
                } header: {
                    Text("用量与联网").foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            if !labItems.isEmpty {
                Section {
                    ForEach(labItems) { mode in
                        navRowVerbatim(.lab(mode), title: mode.title, symbol: "wrench.and.screwdriver")
                    }
                } header: {
                    Text("模型工具").foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            if !advancedItems.isEmpty {
                Section {
                    ForEach(advancedItems) { item in
                        navRowVerbatim(item.destination, title: item.title, symbol: item.symbol)
                    }
                } header: {
                    Text("高级功能").foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            if !securityItems.isEmpty {
                Section {
                    ForEach(securityItems) { item in
                        navRowVerbatim(item.destination, title: item.title, symbol: item.symbol)
                    }
                } header: {
                    Text("数据与隐私安全").foregroundStyle(DS.Surface.inkSecondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("settings.providerList")
    }

    private func providerRow(_ provider: ProviderConfig) -> some View {
        let isSelected = selection == .provider(provider.id)
        return Button {
            selection = .provider(provider.id)
        } label: {
            HStack(spacing: DS.Spacing.sm) {
                DSIconTile(
                    systemImage: provider.iconSymbol,
                    tint: provider.isEnabled ? Color(hex: provider.accentHex) : .secondary,
                    size: 34,
                    cornerRadius: DS.Radius.xs
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: provider.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(provider.isEnabled ? .primary : .secondary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text("已启用 \(provider.enabledModels.count) 个模型")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let ms = probeTimes[provider.id] {
                            Text("\(ms) ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(DS.StatusText.success)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .listRowBackground(
            RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                .fill(isSelected ? theme.softFill : DS.Surface.card)
                .padding(.vertical, 1)
        )
        .contextMenu {
            Button(role: .destructive) {
                providerPendingDeletion = provider
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func navRowVerbatim(_ dest: Destination, title: String, symbol: String) -> some View {
        let isSelected = selection == dest
        return Button {
            selection = dest
        } label: {
            HStack(spacing: DS.Spacing.xs) {
                Label { Text(verbatim: title) } icon: { Image(systemName: symbol) }
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? theme.readableText : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if dest == .webDAV {
                    Text(webDAVStatusBadge.text)
                        .font(.caption2)
                        .foregroundStyle(webDAVStatusBadge.color)
                        .lineLimit(1)
                } else if dest == .s3Sync {
                    Text(s3StatusBadge.text)
                        .font(.caption2)
                        .foregroundStyle(s3StatusBadge.color)
                        .lineLimit(1)
                } else if dest == .mcpServers {
                    Text(mcpStatusBadge)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("settings.\(dest.storageKey)")
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .listRowInsets(EdgeInsets(top: 7, leading: 14, bottom: 7, trailing: 14))
        .listRowBackground(
            RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                .fill(isSelected ? theme.softFill : DS.Surface.card)
                .padding(.vertical, 1)
        )
    }

    private var activeNavigationTitle: String {
        switch selection {
        case .overview:
            return String(localized: "服务商与设置")
        case .provider(let id):
            return providers.first(where: { $0.id == id })?.name ?? String(localized: "服务商与设置")
        case .newChatDefaults:
            return String(localized: "新对话默认设置")
        case .appearance:
            return String(localized: "阅读与交互偏好")
        case .voice:
            return String(localized: "语音转写与自然朗读")
        case .lab(let mode):
            return mode.title
        case .tokenSavings:
            return String(localized: "Token 用量与节省")
        case .usageLedger:
            return String(localized: "用量与测速")
        case .webSearch:
            return String(localized: "联网搜索")
        case .mcpServers:
            return String(localized: "MCP 外部工具服务")
        case .personalMemory:
            return String(localized: "个人长期记忆")
        case .knowledgeSearch:
            return String(localized: "全文检索与知识库索引")
        case .quickEntryGuide:
            return String(localized: "小组件、控制中心与操作按钮")
        case .backupAndPrivacy:
            return String(localized: "导出与恢复备份")
        case .webDAV:
            return String(localized: "WebDAV 加密云同步")
        case .s3Sync:
            return String(localized: "S3 / R2 加密对象存储同步")
        case .privacyLock:
            return String(localized: "隐私锁与防窥遮罩")
        case .about:
            return String(localized: "关于与隐私声明")
        }
    }

    @ViewBuilder
    private var constrainedRightDetail: some View {
        if case .overview = selection {
            rightDetail
        } else {
            rightDetail
                .frame(maxWidth: 920)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Surface.grouped.ignoresSafeArea())
        }
    }

    @ViewBuilder
    private var rightDetail: some View {
        switch selection {
        case .overview:
            providersOverviewPanel
        case .provider(let id):
            if let provider = providers.first(where: { $0.id == id }) {
                ProviderDetailView(provider: provider, correctKey: { connectionDraft = $0 })
                    .id(provider.credentialID)
            } else {
                providersOverviewPanel
            }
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
        case .webSearch:
            SearchSettingsView()
        case .mcpServers:
            MCPServersSettingsView()
        case .personalMemory:
            PersonalMemoryView()
        case .knowledgeSearch:
            KnowledgeSearchSettingsView()
        case .quickEntryGuide:
            SystemQuickEntryGuideView(onDismissSettings: nil)
        case .backupAndPrivacy:
            backupPanel
        case .webDAV:
            WebDAVSyncView()
        case .s3Sync:
            S3SyncSettingsView()
        case .privacyLock:
            PrivacyLockSettingsView()
        case .about:
            AboutAndPrivacyView()
        }
    }

    private var providersOverviewPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                HStack(alignment: .top, spacing: DS.Spacing.md) {
                    DSIconTile(systemImage: "lock.shield.fill", tint: DS.StatusText.success, size: 44, cornerRadius: DS.Radius.md)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("纯客户端本地直连")
                            .font(.headline)
                        Text("API Key 加密存储于 iOS 系统 Keychain，所有请求由本机直接发往你配置的 API 地址。")
                            .font(.subheadline)
                            .foregroundStyle(DS.Surface.inkSecondary)
                    }
                    Spacer()
                    Button {
                        connectionDraft = ProviderSetupDraft()
                    } label: {
                        Text("连接模型")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.solidForeground)
                            .padding(.horizontal, DS.Spacing.lg)
                            .frame(minHeight: DS.TouchTarget.minimum)
                            .background(theme.solidFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.lift)
                }
                .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)

                if accounts.isEmpty {
                    ContentUnavailableView {
                        Label("尚未配置服务商账号", systemImage: "bolt.horizontal.circle")
                    } description: {
                        Text("点击「连接模型」选择服务商并验证密钥，或从左侧进入阅读偏好、用量与加密同步设置。")
                    }
                    .padding(.vertical, 32)
                } else {
                    VStack(alignment: .leading, spacing: DS.Spacing.md) {
                        Text("已保存的服务商")
                            .font(.headline)

                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: DS.Spacing.md)],
                            spacing: DS.Spacing.md
                        ) {
                            ForEach(accounts) { provider in
                                Button {
                                    selection = .provider(provider.id)
                                } label: {
                                    VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                                        HStack {
                                            DSIconTile(
                                                systemImage: provider.iconSymbol,
                                                tint: provider.isEnabled ? Color(hex: provider.accentHex) : .secondary,
                                                size: 36,
                                                cornerRadius: DS.Radius.sm
                                            )
                                            Spacer()
                                            if let ms = probeTimes[provider.id] {
                                                Text("\(ms) ms")
                                                    .font(.caption.monospacedDigit().weight(.semibold))
                                                    .foregroundStyle(DS.StatusText.success)
                                            }
                                        }
                                        Text(verbatim: provider.name)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("已启用 \(provider.enabledModels.count) 个模型")
                                            .font(.caption)
                                            .foregroundStyle(DS.Surface.inkSecondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    Text("数据与隐私安全")
                        .font(.headline)

                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(minimum: 220), spacing: DS.Spacing.md),
                            GridItem(.flexible(minimum: 220), spacing: DS.Spacing.md)
                        ],
                        spacing: DS.Spacing.md
                    ) {
                        overviewShortcutCard(
                            dest: .backupAndPrivacy,
                            title: "导出与恢复备份",
                            symbol: "externaldrive.badge.timemachine",
                            tint: .teal
                        )
                        overviewShortcutCard(
                            dest: .webDAV,
                            title: "WebDAV 加密云同步",
                            symbol: "icloud.and.arrow.up",
                            tint: .blue
                        )
                        overviewShortcutCard(
                            dest: .privacyLock,
                            title: "隐私锁与防窥遮罩",
                            symbol: "faceid",
                            tint: theme.readableText
                        )
                        overviewShortcutCard(
                            dest: .about,
                            title: "关于与隐私声明",
                            symbol: "info.circle",
                            tint: .orange
                        )
                    }
                }
            }
            .frame(maxWidth: 880, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(DS.Spacing.xl)
        }
        .background(DS.Surface.canvas)
    }

    private func overviewShortcutCard(
        dest: Destination,
        title: LocalizedStringKey,
        symbol: String,
        tint: Color
    ) -> some View {
        Button {
            selection = dest
        } label: {
            HStack(spacing: DS.Spacing.md) {
                DSIconTile(systemImage: symbol, tint: tint, size: 36, cornerRadius: DS.Radius.sm)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    private var backupPanel: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(DS.StatusText.success)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("纯客户端本地直连")
                            .font(.footnote.weight(.semibold))
                        Text("API Key 加密存储于 iOS 系统 Keychain，所有请求由本机直接发往你配置的 API 地址。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    Task { await exportBackup() }
                } label: {
                    if isExporting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在生成备份…")
                        }
                    } else {
                        Label("导出普通备份 (.fuguebackup)", systemImage: "square.and.arrow.up")
                    }
                }
                .disabled(isExporting || !PersistenceController.canCommitUserData(in: modelContext))

                Toggle("加密换机备份包含未发送草稿", isOn: $includeDraftsInBackup)

                Button {
                    exportPassword = ""
                    showExportPasswordAlert = true
                } label: {
                    Label("导出密码加密备份 (含 API Key)", systemImage: "lock.doc.fill")
                }
                .disabled(isExporting || !PersistenceController.canCommitUserData(in: modelContext))

                if let url = exportedBackupURL {
                    ShareLink(item: url) {
                        Label("点击分享或保存导出的备份文件", systemImage: "arrow.up.doc.fill")
                            .foregroundStyle(theme.readableText)
                    }
                }

                Button {
                    showImporter = true
                } label: {
                    if isImporting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在导入…")
                        }
                    } else {
                        Label("从备份文件导入", systemImage: "square.and.arrow.down")
                    }
                }
                .disabled(isImporting)
            } header: {
                Text("导出与恢复备份")
            } footer: {
                Text("导入会补回缺失的对话、附件与分支，并保留本机已有配置。普通备份会省略密钥、敏感请求头及自定义路径地址；使用「加密导出完整备份」时才会以密码加密包含 API Key 与完整连接地址。")
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle("导出与恢复备份")
        .navigationBarTitleDisplayMode(.inline)
    }

    @MainActor
    private func probeAllReadyProviders() async {
        let targets = accounts.filter(\.isReadyForChat)
        guard !targets.isEmpty else { return }
        isBatchProbing = true
        defer { isBatchProbing = false }
        var tasks: [Task<Void, Never>] = []
        for item in targets {
            tasks.append(Task { @MainActor in
                guard let spec = item.enabledModels.first, item.hasConfiguredChatAPI else { return }
                if let result = try? await LLMTransportRuntime.shared.pingModel(
                    providerName: item.name,
                    protocolType: item.protocolType,
                    baseURL: item.baseURL,
                    apiKey: LLMHTTPPolicy.sanitizedAPIKey(item.apiKey),
                    apiKeys: item.extraAPIKeys,
                    customHeaders: item.resolvedCustomHeaders,
                    modelID: spec.id,
                    supportsReasoning: spec.supportsReasoning,
                    idleTimeoutSeconds: item.customIdleTimeout
                ) {
                    probeTimes[item.id] = result.ttftMs
                }
            })
            if ProviderBalanceService.supportsBalanceQuery(protocolType: item.protocolType, baseURL: item.baseURL) {
                tasks.append(Task { @MainActor in
                    await balanceStore.refresh(provider: item)
                })
            }
        }
        let running = tasks
        await withTaskCancellationHandler {
            for task in running {
                await task.value
            }
        } onCancel: {
            for task in running {
                task.cancel()
            }
        }
    }

    private func exportBackup() async {
        exportedBackupURL = nil
        isExporting = true
        defer { isExporting = false }
        do {
            exportedBackupURL = try await BackupService.exportPlainV2TemporaryFile(context: modelContext)
        } catch {
            actionAlert = ActionAlert(title: String(localized: "导出失败"), message: error.localizedDescription)
        }
    }

    private func exportEncryptedBackup(password: String) async {
        exportedBackupURL = nil
        isExporting = true
        defer { isExporting = false }
        do {
            let url = try await EncryptedBackupService.exportEncryptedTemporaryFile(
                context: modelContext,
                password: password,
                includeDrafts: includeDraftsInBackup
            )
            exportedBackupURL = url
        } catch {
            actionAlert = ActionAlert(title: String(localized: "导出失败"), message: error.localizedDescription)
        }
    }

    private func importBackup(from url: URL) async {
        isImporting = true
        defer { isImporting = false }
        do {
            let (stagedURL, isEncrypted) = try await Task.detached(priority: .userInitiated) {
                let tempURL = try BackupService.stageImportFile(from: url)
                return (tempURL, EncryptedBackupService.isEncryptedBackupFile(at: tempURL))
            }.value
            if isEncrypted {
                importPassword = ""
                pendingEncryptedImportURL = stagedURL
                return
            }
            defer { try? FileManager.default.removeItem(at: stagedURL) }
            let staging = ZIPFoundationContainerReader.isZipFile(at: stagedURL) ? BackupBlobStaging() : nil
            let decoded = try await Task.detached(priority: .userInitiated) {
                try BackupService.decodeFile(at: stagedURL, staging: staging)
            }.value
            recoveryPlan = try BackupRecoveryPlan(.plain(decoded), in: modelContext, staging: staging)
        } catch {
            actionAlert = ActionAlert(title: String(localized: "导入失败"), message: error.localizedDescription)
        }
    }

    private func applyEncryptedBackup(from url: URL, password: String) async {
        isImporting = true
        defer { isImporting = false }
        do {
            let staging = ZIPFoundationContainerReader.isZipFile(at: url) ? BackupBlobStaging() : nil
            let payload = try await Task.detached(priority: .userInitiated) {
                try EncryptedBackupService.decryptFile(at: url, password: password, staging: staging)
            }.value
            try? FileManager.default.removeItem(at: url)
            pendingEncryptedImportURL = nil
            recoveryPlan = try BackupRecoveryPlan(.encrypted(payload), in: modelContext, staging: staging)
        } catch {
            if case .wrongPasswordOrCorrupted = error as? EncryptedBackupError {
                pendingEncryptedImportURL = url
            } else {
                try? FileManager.default.removeItem(at: url)
                pendingEncryptedImportURL = nil
            }
            actionAlert = ActionAlert(title: String(localized: "导入失败"), message: error.localizedDescription)
        }
    }
}
