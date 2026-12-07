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

        private static let fixedStorageKeys: [(Destination, String)] = [
            (.overview, "overview"), (.newChatDefaults, "newChatDefaults"), (.appearance, "appearance"),
            (.voice, "voice"), (.usageLedger, "usageLedger"), (.tokenSavings, "tokenSavings"),
            (.webSearch, "webSearch"), (.mcpServers, "mcpServers"), (.personalMemory, "personalMemory"),
            (.knowledgeSearch, "knowledgeSearch"), (.quickEntryGuide, "quickEntryGuide"),
            (.backupAndPrivacy, "backupAndPrivacy"), (.webDAV, "webDAV"), (.s3Sync, "s3Sync"),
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

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @Binding var selection: Destination
    @State private var searchText = ""
    @State private var workspace = SettingsWorkspaceController()
    @State private var preferences = AppPreferences.shared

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

    private func filterProviders(_ list: [ProviderConfig]) -> [ProviderConfig] {
        guard !trimmedSearch.isEmpty else { return list }
        return list.filter { provider in
            matchesSearch(provider.name, provider.baseURL)
                || provider.models.contains { matchesSearch($0.displayName, $0.id) }
        }
    }

    private var filteredAccounts: [ProviderConfig] { filterProviders(accounts) }
    private var filteredPendingProviders: [ProviderConfig] { filterProviders(pendingProviders) }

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
        .settingsWorkspaceModals(
            controller: workspace,
            modelContext: modelContext,
            onProviderCreated: { created in
                selection = .provider(created.id)
            },
            onProviderDeleted: { deletedID in
                if selection == .provider(deletedID) {
                    selection = .overview
                }
            }
        )
    }

    @ToolbarContentBuilder
    private var settingsToolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if accounts.contains(where: \.isReadyForChat) {
                Button {
                    Task { await workspace.probeAllReadyProviders(accounts) }
                } label: {
                    if workspace.isBatchProbing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("一键测速", systemImage: "bolt.horizontal.circle")
                    }
                }
                .disabled(workspace.isBatchProbing)
            }

            Button {
                workspace.showAddSheet = true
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

    private var chatAndDisplayCatalog: [SettingNavItem] {
        [
            SettingNavItem(destination: .newChatDefaults, title: String(localized: "新对话默认设置"), keywords: "默认 模型 助手 new chat default", symbol: "bubble.left.and.text.bubble.right"),
            SettingNavItem(destination: .appearance, title: String(localized: "阅读与交互偏好"), keywords: "外观 主题 字体 衬线 极简 模块 appearance theme font", symbol: "textformat.size"),
            SettingNavItem(destination: .voice, title: String(localized: "语音转写与自然朗读"), keywords: "语音 朗读 听写 TTS voice speech", symbol: "waveform")
        ]
    }

    private var usageAndNetworkCatalog: [SettingNavItem] {
        [
            SettingNavItem(destination: .tokenSavings, title: String(localized: "Token 用量与节省"), keywords: "token 节省 缓存 摘要 cache budget", symbol: "slider.horizontal.3"),
            SettingNavItem(destination: .usageLedger, title: String(localized: "用量与费用账本"), keywords: "用量 费用 测速 账本 usage ledger cost", symbol: "chart.bar.xaxis"),
            SettingNavItem(destination: .webSearch, title: String(localized: "联网搜索"), keywords: "联网 搜索 tavily exa brave searxng web search grounding", symbol: "globe"),
            SettingNavItem(destination: .mcpServers, title: String(localized: "MCP 外部工具服务"), keywords: "mcp tool remote plugin server 工具 插件", symbol: "puzzlepiece.extension")
        ]
    }

    private var advancedCatalog: [SettingNavItem] {
        [
            SettingNavItem(destination: .personalMemory, title: String(localized: "个人长期记忆"), keywords: "记忆 memory", symbol: "brain.head.profile"),
            SettingNavItem(destination: .knowledgeSearch, title: String(localized: "全文检索与知识库索引"), keywords: "全文 检索 索引 知识库 FTS search index", symbol: "magnifyingglass.circle"),
            SettingNavItem(destination: .quickEntryGuide, title: String(localized: "小组件、控制中心与操作按钮"), keywords: "小组件 快捷指令 控制中心 widget shortcut", symbol: "square.grid.2x2")
        ]
    }

    private var securityCatalog: [SettingNavItem] {
        [
            SettingNavItem(destination: .backupAndPrivacy, title: String(localized: "导出与恢复备份"), keywords: "备份 导出 恢复 backup export import", symbol: "externaldrive.badge.timemachine"),
            SettingNavItem(destination: .webDAV, title: String(localized: "WebDAV 加密云同步"), keywords: "webdav 云同步 sync", symbol: "icloud.and.arrow.up"),
            SettingNavItem(destination: .s3Sync, title: String(localized: "S3 / R2 加密对象存储同步"), keywords: "s3 r2 b2 minio cloudflare 对象存储 云同步 sync", symbol: "externaldrive.badge.icloud"),
            SettingNavItem(destination: .privacyLock, title: String(localized: "隐私锁与防窥遮罩"), keywords: "隐私 锁 面容 faceid privacy lock", symbol: "faceid"),
            SettingNavItem(destination: .about, title: String(localized: "关于与隐私声明"), keywords: "关于 隐私 协议 版本 about privacy", symbol: "info.circle")
        ]
    }

    private func filteredItems(_ items: [SettingNavItem]) -> [SettingNavItem] {
        items.filter { matchesSearch($0.title, $0.keywords) }
    }

    private var chatAndDisplayItems: [SettingNavItem] { filteredItems(chatAndDisplayCatalog) }
    private var usageAndNetworkItems: [SettingNavItem] { filteredItems(usageAndNetworkCatalog) }
    private var labItems: [LabMode] {
        LabMode.allCases.filter { matchesSearch($0.title, "模型工具 实验室 lab workshop") }
    }
    private var advancedItems: [SettingNavItem] { filteredItems(advancedCatalog) }
    private var securityItems: [SettingNavItem] { filteredItems(securityCatalog) }

    private var allDirectoryNavItems: [SettingNavItem] {
        chatAndDisplayCatalog + usageAndNetworkCatalog + advancedCatalog + securityCatalog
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
                        workspace.connectionDraft = ProviderSetupDraft()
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
                directorySection("对话与显示", items: chatAndDisplayItems) {
                    if matchesLanguageButton {
                        AppLanguageSettingsButton(font: .subheadline)
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                            .hoverEffect(.highlight)
                            .listRowInsets(EdgeInsets(top: 7, leading: 14, bottom: 7, trailing: 14))
                            .listRowBackground(directoryRowBackground(selected: false))
                    }
                }
            }

            directorySectionIfNonEmpty("用量与联网", items: usageAndNetworkItems)

            if !labItems.isEmpty {
                Section {
                    ForEach(labItems) { mode in
                        navRowVerbatim(.lab(mode), title: mode.title, symbol: "wrench.and.screwdriver")
                    }
                } header: {
                    Text("模型工具").foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            directorySectionIfNonEmpty("高级功能", items: advancedItems)
            directorySectionIfNonEmpty("数据与隐私安全", items: securityItems)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("settings.providerList")
    }

    @ViewBuilder
    private func directorySectionIfNonEmpty(_ header: LocalizedStringKey, items: [SettingNavItem]) -> some View {
        if !items.isEmpty {
            directorySection(header, items: items) { EmptyView() }
        }
    }

    private func directorySection<Extra: View>(
        _ header: LocalizedStringKey,
        items: [SettingNavItem],
        @ViewBuilder extra: () -> Extra
    ) -> some View {
        Section {
            ForEach(items) { item in
                navRowVerbatim(item.destination, title: item.title, symbol: item.symbol)
            }
            extra()
        } header: {
            Text(header).foregroundStyle(DS.Surface.inkSecondary)
        }
    }

    private func directoryRowBackground(selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
            .fill(selected ? theme.softFill : DS.Surface.card)
            .padding(.vertical, 1)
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
                        if let ms = workspace.probeTimeMs(for: provider.id) {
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
        .listRowBackground(directoryRowBackground(selected: isSelected))
        .contextMenu {
            Button(role: .destructive) {
                workspace.providerPendingDeletion = provider
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func navBadge(for dest: Destination) -> (text: String, color: Color)? {
        switch dest {
        case .webDAV: return workspace.webDAVStatusBadge
        case .s3Sync: return workspace.s3StatusBadge
        case .mcpServers: return (workspace.mcpStatusBadge, .secondary)
        default: return nil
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
                if let badge = navBadge(for: dest) {
                    Text(badge.text)
                        .font(.caption2)
                        .foregroundStyle(badge.color)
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
        .listRowBackground(directoryRowBackground(selected: isSelected))
    }

    private var activeNavigationTitle: String {
        switch selection {
        case .overview:
            return String(localized: "服务商与设置")
        case .provider(let id):
            return providers.first(where: { $0.id == id })?.name ?? String(localized: "服务商与设置")
        case .lab(let mode):
            return mode.title
        case .usageLedger:
            return String(localized: "用量与测速")
        default:
            return allDirectoryNavItems.first(where: { $0.destination == selection })?.title ?? String(localized: "服务商与设置")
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
                ProviderDetailView(provider: provider, correctKey: { workspace.connectionDraft = $0 })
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
                        workspace.connectionDraft = ProviderSetupDraft()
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
                                            if let ms = workspace.probeTimeMs(for: provider.id) {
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
                SettingsBackupActionRows(
                    workspace: workspace,
                    modelContext: modelContext,
                    directConnectSubtitle: "API Key 加密存储于 iOS 系统 Keychain，所有请求由本机直接发往你配置的 API 地址。",
                    shareTint: theme.readableText
                )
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
}
