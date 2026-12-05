import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct ProviderListView: View {
    var onClose: (() -> Void)? = nil

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @State private var workspace = SettingsWorkspaceController()
    @State private var preferences = AppPreferences.shared
    @State private var navigationPath = NavigationPath()

    var body: some View {
        NavigationStack(path: $navigationPath) {
            List {
                Section {
                    Button {
                        workspace.connectionDraft = ProviderSetupDraft()
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                                Text("连接模型").font(.headline)
                                Text("OpenAI 官方、OpenRouter 或其他服务商")
                                    .font(.subheadline).foregroundStyle(Color(uiColor: .label))
                            }
                        } icon: {
                            Image(systemName: "plus.circle")
                        }
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.connectModel")
                }

                let accounts = providers.filter { $0.hasAuthentication || !$0.extraAPIKeys.isEmpty || NetworkLocation.isLocalOrPrivate(baseURL: $0.baseURL) }
                let accountIDs = Set(accounts.map(\.id))
                let pending = providers.filter { !accountIDs.contains($0.id) }
                if !accounts.isEmpty {
                    Section {
                        providerRows(accounts)
                    } header: {
                        HStack {
                            Text("已保存的服务商")
                            Spacer()
                            if accounts.contains(where: \.isReadyForChat) {
                                Button {
                                    Task { await workspace.probeAllReadyProviders(accounts) }
                                } label: {
                                    HStack(spacing: 4) {
                                        if workspace.isBatchProbing {
                                            ProgressView().controlSize(.mini)
                                        } else {
                                            Image(systemName: "bolt.horizontal.circle")
                                        }
                                        Text(workspace.isBatchProbing ? String(localized: "巡检中…") : String(localized: "一键测速"))
                                    }
                                    .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .disabled(workspace.isBatchProbing)
                            }
                        }
                    }
                }
                if !pending.isEmpty {
                    Section {
                        DisclosureGroup("待配置的服务商（\(pending.count)）") { providerRows(pending) }
                    }
                }

                Section("对话与显示") {
                    NavigationLink { NewChatDefaultsView() } label: {
                        Label("新对话默认设置", systemImage: "bubble.left.and.text.bubble.right")
                    }
                    NavigationLink { AppearanceSettingsView() } label: { Label("阅读与交互偏好", systemImage: "textformat.size") }
                    NavigationLink { VoiceSettingsView() } label: { Label("语音转写与自然朗读", systemImage: "waveform") }
                    AppLanguageSettingsButton()
                }

                Section("模型工具") {
                    ForEach(LabMode.allCases) { mode in
                        NavigationLink(mode.title) { ModelWorkshop(mode: mode) }
                    }
                }

                Section("用量与联网") {
                    NavigationLink { TokenSavingsSettingsView() } label: { Label("Token 用量与节省", systemImage: "slider.horizontal.3") }
                    NavigationLink { RequestLedgerView() } label: { Label("用量与费用账本", systemImage: "chart.bar.xaxis") }
                    NavigationLink { SearchSettingsView() } label: { Label("联网搜索", systemImage: "globe") }
                }

                Section("高级功能") {
                    NavigationLink { MCPServersSettingsView() } label: {
                        HStack {
                            Label("MCP 外部工具服务", systemImage: "puzzlepiece.extension")
                            Spacer()
                            Text(workspace.mcpStatusBadge)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .accessibilityIdentifier("settings.mcpServers")
                    NavigationLink { PersonalMemoryView() } label: { Label("个人长期记忆", systemImage: "brain.head.profile") }
                    NavigationLink { KnowledgeSearchSettingsView() } label: { Label("全文检索与知识库索引", systemImage: "magnifyingglass.circle") }
                        .accessibilityIdentifier("settings.knowledgeSearch")
                    NavigationLink { SystemQuickEntryGuideView(onDismissSettings: onClose) } label: { Label("小组件、控制中心与操作按钮", systemImage: "square.grid.2x2") }
                    DisclosureGroup("查看支持的 API 协议说明") {
                        ForEach(APIProtocolType.allCases) { proto in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: proto.symbolName)
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(proto.displayName)
                                        .font(.footnote.weight(.semibold))
                                    Text(proto.subtitle)
                                        .font(.caption)
                                }
                            }
                            .padding(.vertical, 2)
                            .foregroundStyle(.primary)
                        }
                    }
                }

                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(DS.StatusText.success)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("纯客户端本地直连")
                                .font(.footnote.weight(.semibold))
                            Text("API Key 加密存储于 iOS 系统 Keychain，所有请求由手机直接发往你配置的 API 地址。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        Task { await workspace.exportBackup(in: modelContext) }
                    } label: {
                        if workspace.isExporting {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在生成备份…")
                            }
                            .font(.subheadline)
                        } else {
                            Label("导出普通备份 (.fuguebackup)", systemImage: "square.and.arrow.up")
                                .font(.subheadline)
                        }
                    }
                    .disabled(workspace.isExporting || !PersistenceController.canCommitUserData(in: modelContext))

                    Toggle("加密换机备份包含未发送草稿", isOn: $workspace.includeDraftsInBackup)
                    Button {
                        workspace.exportPassword = ""
                        workspace.showExportPasswordAlert = true
                    } label: {
                        Label("导出密码加密备份 (含 API Key)", systemImage: "lock.doc.fill")
                            .font(.subheadline)
                    }
                    .disabled(workspace.isExporting || !PersistenceController.canCommitUserData(in: modelContext))

                    if let url = workspace.exportedBackupURL {
                        ShareLink(item: url) {
                            Label("点击分享或保存导出的备份文件", systemImage: "arrow.up.doc.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    Button {
                        workspace.showImporter = true
                    } label: {
                        if workspace.isImporting {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在导入…")
                            }
                            .font(.subheadline)
                        } else {
                            Label("从备份文件导入", systemImage: "square.and.arrow.down")
                                .font(.subheadline)
                        }
                    }
                    .disabled(workspace.isImporting)

                    NavigationLink {
                        WebDAVSyncView()
                    } label: {
                        HStack {
                            Label("WebDAV 加密云同步", systemImage: "icloud.and.arrow.up")
                                .font(.subheadline)
                            Spacer()
                            Text(workspace.webDAVStatusBadge.text)
                                .font(.caption)
                                .foregroundStyle(workspace.webDAVStatusBadge.color)
                                .lineLimit(1)
                        }
                    }
                    .accessibilityIdentifier("settings.webDAV")

                    NavigationLink {
                        S3SyncSettingsView()
                    } label: {
                        HStack {
                            Label("S3 / R2 加密对象存储同步", systemImage: "externaldrive.badge.icloud")
                                .font(.subheadline)
                            Spacer()
                            Text(workspace.s3StatusBadge.text)
                                .font(.caption)
                                .foregroundStyle(workspace.s3StatusBadge.color)
                                .lineLimit(1)
                        }
                    }
                    .accessibilityIdentifier("settings.s3Sync")

                    NavigationLink {
                        PrivacyLockSettingsView()
                    } label: {
                        Label("隐私锁与防窥遮罩", systemImage: "faceid")
                            .font(.subheadline)
                    }

                    NavigationLink {
                        AboutAndPrivacyView()
                    } label: {
                        Label("关于与隐私声明", systemImage: "info.circle")
                            .font(.subheadline)
                    }
                } header: {
                    Text("数据与隐私安全")
                } footer: {
                    Text("导入会补回缺失的对话、附件与分支，并保留本机已有配置。普通备份会省略密钥、敏感请求头及自定义路径地址；使用「加密导出完整备份」时才会以密码加密包含 API Key 与完整连接地址。")
                }
            }
            .accessibilityIdentifier("settings.providerList")
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("服务商与设置")
            .toolbar {
                ToolbarItem(placement: onClose != nil ? .cancellationAction : .topBarLeading) {
                    if let onClose {
                        Button("完成", action: onClose)
                            .tint(.primary)
                    } else if !providers.isEmpty {
                        EditButton()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if onClose != nil && !providers.isEmpty {
                        EditButton()
                    }
                    Button {
                        workspace.showAddSheet = true
                    } label: {
                        Label("手动添加服务商", systemImage: "plus")
                    }
                }
            }
            .navigationDestination(for: ProviderConfig.self) { provider in
                ProviderDetailView(provider: provider, correctKey: { workspace.connectionDraft = $0 })
                    .id(provider.credentialID)
            }
        }
        .settingsWorkspaceModals(
            controller: workspace,
            modelContext: modelContext,
            onProviderCreated: { created in
                navigationPath.append(created)
            },
            onQuickSetupCompleted: { provider in
                navigationPath = NavigationPath([provider])
            }
        )
    }

    // MARK: - Provider Operations

    private func toggleProviderEnabled(_ provider: ProviderConfig) {
        let next = !provider.isEnabled
        provider.isEnabled = next
        if let pending = try? PendingProviderActivation.find(provider.id, in: modelContext) { modelContext.delete(pending) }
        if !next {
            try? SystemIntegration.shared.setEnabled(false, provider: provider, context: modelContext)
        }
        try? modelContext.save()
    }

    private func cloneProvider(_ source: ProviderConfig) {
        let baseName = "\(source.name) " + String(localized: "副本")
        var candidateName = baseName
        let existingNames = Set(providers.map(\.name))
        var suffix = 2
        while existingNames.contains(candidateName) {
            candidateName = "\(baseName) \(suffix)"
            suffix += 1
        }
        let nonSecretHeaders = source.customHeaders.filter { !$0.isSecret }
        let cloned = ProviderConfig(
            name: candidateName,
            protocolType: source.protocolType,
            baseURL: source.baseURL,
            iconSymbol: source.iconSymbol,
            accentHex: source.accentHex,
            isEnabled: true,
            sortOrder: Int(Date().timeIntervalSince1970),
            models: source.models,
            customHeaders: nonSecretHeaders,
            notes: source.notes
        )
        if source.idleTimeoutSeconds > 0 {
            cloned.idleTimeoutSeconds = source.idleTimeoutSeconds
        }
        modelContext.insert(cloned)
        do {
            try modelContext.save()
            navigationPath.append(cloned)
        } catch {
            modelContext.delete(cloned)
            cloned.deleteAllSecrets()
        }
    }

    private func providerRows(_ displayed: [ProviderConfig]) -> some View {
        ForEach(displayed) { provider in
            NavigationLink(value: provider) { providerRow(provider) }
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button {
                        toggleProviderEnabled(provider)
                    } label: {
                        Label(
                            provider.isEnabled ? String(localized: "停用") : String(localized: "启用"),
                            systemImage: provider.isEnabled ? "pause.circle" : "play.circle"
                        )
                    }
                    .tint(provider.isEnabled ? .orange : .green)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) { workspace.providerPendingDeletion = provider } label: {
                        Label("删除", systemImage: "trash")
                    }
                    Button {
                        cloneProvider(provider)
                    } label: {
                        Label("克隆", systemImage: "doc.on.doc")
                    }
                    .tint(.indigo)
                }
                .contextMenu {
                    Button {
                        toggleProviderEnabled(provider)
                    } label: {
                        Label(
                            provider.isEnabled ? String(localized: "停用该服务商") : String(localized: "启用该服务商"),
                            systemImage: provider.isEnabled ? "pause.circle" : "play.circle"
                        )
                    }
                    if provider.isReadyForChat {
                        Button {
                            Task { await workspace.probeSingleProvider(provider) }
                        } label: {
                            Label("测试连通性", systemImage: "bolt.horizontal.circle")
                        }
                    }
                    Button {
                        cloneProvider(provider)
                    } label: {
                        Label("克隆服务商配置", systemImage: "doc.on.doc")
                    }
                    Divider()
                    Button(role: .destructive) {
                        workspace.providerPendingDeletion = provider
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
        }
        .onMove { offsets, destination in
            moveProviders(displayed, from: offsets, to: destination)
        }
    }

    private func moveProviders(_ displayed: [ProviderConfig], from source: IndexSet, to destination: Int) {
        var moved = displayed
        moved.move(fromOffsets: source, toOffset: destination)
        let shownIDs = Set(displayed.map(\.id))
        var iterator = moved.makeIterator()
        let reordered = providers.map { shownIDs.contains($0.id) ? (iterator.next() ?? $0) : $0 }
        for (index, provider) in reordered.enumerated() where provider.sortOrder != index {
            provider.sortOrder = index
        }
        try? modelContext.save()
    }

    @ViewBuilder
    private func providerRow(_ provider: ProviderConfig) -> some View {
        let keyCount = provider.allAPIKeys.count
        let hasKey = provider.hasAuthentication
        let isLocal = NetworkLocation.isLocalOrPrivate(baseURL: provider.baseURL)
        let statusText: String = {
            if !provider.isEnabled { return String(localized: "已停用") }
            if keyCount >= 2 { return String(localized: "Key 池 (\(keyCount))") }
            if hasKey { return String(localized: "Key 已配置") }
            if isLocal { return String(localized: "本地地址") }
            return String(localized: "待填 Key")
        }()
        let statusColor: Color = {
            if !provider.isEnabled { return .secondary }
            return (hasKey || isLocal) ? .green : .orange
        }()
        let trimmedNote = provider.notes.trimmingCharacters(in: .whitespacesAndNewlines)

        HStack(spacing: DS.Spacing.md) {
            DSIconTile(
                systemImage: provider.iconSymbol,
                tint: provider.isEnabled ? Color(hex: provider.accentHex) : .secondary,
                size: 40,
                cornerRadius: DS.Radius.sm
            )

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                let titleLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xxs))
                    : AnyLayout(HStackLayout(spacing: DS.Spacing.xs))
                titleLayout {
                    Text(provider.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(provider.isEnabled ? .primary : .secondary)

                    DSBadge(text: provider.protocolType.shortBadge, style: .neutral)
                }

                let statusLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xxs))
                    : AnyLayout(HStackLayout(spacing: DS.Spacing.sm))
                statusLayout {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(statusText)
                            .font(.caption2)
                            .foregroundStyle(provider.isEnabled ? .primary : .secondary)
                    }

                    Text("已启用 \(provider.enabledModels.count) 个模型")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    let coolingCount = provider.isEnabled
                        ? APIKeyPoolRouter.shared.coolingKeyCount(
                            keys: provider.allAPIKeys,
                            protocolType: provider.protocolType,
                            baseURL: provider.baseURL
                        )
                        : 0
                    if coolingCount > 0 {
                        Text("冷却 \(coolingCount)")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.orange)
                    }

                    if let balance = workspace.balanceStore.snapshot(for: provider) {
                        Text(verbatim: balance.formattedAvailable)
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    if let probe = workspace.probeStates[provider.id] {
                        switch probe {
                        case .testing:
                            ProgressView().controlSize(.mini)
                        case .ok(let ms):
                            Text("\(ms) ms")
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(DS.StatusText.success)
                        case .failed:
                            Text("连接异常")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(DS.StatusText.error)
                        }
                    }
                }

                if !trimmedNote.isEmpty {
                    Text(trimmedNote)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
