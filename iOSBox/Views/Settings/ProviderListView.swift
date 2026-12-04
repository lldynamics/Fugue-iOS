import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct ProviderListView: View {
    var onClose: (() -> Void)? = nil

    private struct ActionAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private enum ProbeState: Equatable {
        case testing
        case ok(ttftMs: Int)
        case failed(String)
    }

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @State private var showAddSheet = false
    @State private var connectionDraft: ProviderSetupDraft?
    @State private var preferences = AppPreferences.shared
    @State private var navigationPath = NavigationPath()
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
    @State private var probeStates: [UUID: ProbeState] = [:]
    @State private var isBatchProbing = false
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

    var body: some View {
        NavigationStack(path: $navigationPath) {
            List {
                Section {
                    Button {
                        connectionDraft = ProviderSetupDraft()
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
                                    Task { await probeAllReadyProviders(accounts) }
                                } label: {
                                    HStack(spacing: 4) {
                                        if isBatchProbing {
                                            ProgressView().controlSize(.mini)
                                        } else {
                                            Image(systemName: "bolt.horizontal.circle")
                                        }
                                        Text(isBatchProbing ? String(localized: "巡检中…") : String(localized: "一键测速"))
                                    }
                                    .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .disabled(isBatchProbing)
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
                            Text(mcpStatusBadge)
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
                        Task { await exportBackup() }
                    } label: {
                        if isExporting {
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
                    .disabled(isExporting || !PersistenceController.canCommitUserData(in: modelContext))

                    Toggle("加密换机备份包含未发送草稿", isOn: $includeDraftsInBackup)
                    Button {
                        exportPassword = ""
                        showExportPasswordAlert = true
                    } label: {
                        Label("导出密码加密备份 (含 API Key)", systemImage: "lock.doc.fill")
                            .font(.subheadline)
                    }
                    .disabled(isExporting || !PersistenceController.canCommitUserData(in: modelContext))

                    if let url = exportedBackupURL {
                        ShareLink(item: url) {
                            Label("点击分享或保存导出的备份文件", systemImage: "arrow.up.doc.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.accentColor)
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
                            .font(.subheadline)
                        } else {
                            Label("从备份文件导入", systemImage: "square.and.arrow.down")
                                .font(.subheadline)
                        }
                    }
                    .disabled(isImporting)

                    NavigationLink {
                        WebDAVSyncView()
                    } label: {
                        HStack {
                            Label("WebDAV 加密云同步", systemImage: "icloud.and.arrow.up")
                                .font(.subheadline)
                            Spacer()
                            Text(webDAVStatusBadge.text)
                                .font(.caption)
                                .foregroundStyle(webDAVStatusBadge.color)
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
                            Text(s3StatusBadge.text)
                                .font(.caption)
                                .foregroundStyle(s3StatusBadge.color)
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
                        showAddSheet = true
                    } label: {
                        Label("手动添加服务商", systemImage: "plus")
                    }
                }
            }
            .navigationDestination(for: ProviderConfig.self) { provider in
                ProviderDetailView(provider: provider, correctKey: { connectionDraft = $0 })
                    .id(provider.credentialID)
            }
            .sheet(isPresented: $showAddSheet) {
                AddProviderSheet { created in
                    navigationPath.append(created)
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
                isPresented: Binding(
                    get: { providerPendingDeletion != nil },
                    set: { if !$0 { providerPendingDeletion = nil } }
                ),
                presenting: providerPendingDeletion
            ) { provider in
                Button("取消", role: .cancel) {
                    providerPendingDeletion = nil
                }
                Button("删除并清除密钥", role: .destructive) {
                    providerPendingDeletion = nil
                    do {
                        let deletedProviderID = try SystemIntegration.shared.deleteProvider(provider, in: modelContext)
                        probeStates.removeValue(forKey: deletedProviderID)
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
        .sheet(item: $connectionDraft) { draft in
            QuickKeySetupSheet(draft: draft) { provider, _ in
                navigationPath = NavigationPath([provider])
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

    @MainActor
    private func probeSingleProvider(_ provider: ProviderConfig) async {
        guard let spec = provider.enabledModels.first, provider.hasConfiguredChatAPI else { return }
        probeStates[provider.id] = .testing
        do {
            let result = try await LLMTransportRuntime.shared.pingModel(
                providerName: provider.name,
                protocolType: provider.protocolType,
                baseURL: provider.baseURL,
                apiKey: LLMHTTPPolicy.sanitizedAPIKey(provider.apiKey),
                apiKeys: provider.extraAPIKeys,
                customHeaders: provider.resolvedCustomHeaders,
                modelID: spec.id,
                supportsReasoning: spec.supportsReasoning,
                idleTimeoutSeconds: provider.customIdleTimeout
            )
            probeStates[provider.id] = .ok(ttftMs: result.ttftMs)
        } catch {
            probeStates[provider.id] = .failed(ModelSetup.verificationAdvice(for: error, checkingModel: true))
        }
    }

    @MainActor
    private func probeAllReadyProviders(_ displayed: [ProviderConfig]) async {
        let targets = displayed.filter(\.isReadyForChat)
        guard !targets.isEmpty else { return }
        isBatchProbing = true
        defer { isBatchProbing = false }
        var tasks: [Task<Void, Never>] = []
        for item in targets {
            tasks.append(Task { @MainActor in
                await probeSingleProvider(item)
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

    // MARK: - Backup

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
            // Keep staged encrypted file alive on wrong password so the user can retry without re-picking from Files.
            if case .wrongPasswordOrCorrupted = error as? EncryptedBackupError {
                pendingEncryptedImportURL = url
            } else {
                try? FileManager.default.removeItem(at: url)
                pendingEncryptedImportURL = nil
            }
            actionAlert = ActionAlert(title: String(localized: "导入失败"), message: error.localizedDescription)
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
                    Button(role: .destructive) { providerPendingDeletion = provider } label: {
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
                            Task { await probeSingleProvider(provider) }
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
                        providerPendingDeletion = provider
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

                    if let balance = balanceStore.snapshot(for: provider) {
                        Text(verbatim: balance.formattedAvailable)
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    if let probe = probeStates[provider.id] {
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
