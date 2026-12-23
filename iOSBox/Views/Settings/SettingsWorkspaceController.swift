import Foundation
import FugueCore
import FugueLLM
import FuguePersistence
import Observation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Shared `@Observable` state and workflow controller unifying backup export/import,
/// provider connectivity probing, deletion, and sync/MCP status badges across both
/// iPhone (`ProviderListView`) and iPad (`PadSettingsSplitView`).
@MainActor
@Observable
final class SettingsWorkspaceController {
    struct ActionAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        var memoryReview: BackupRecoveryResult? = nil
    }

    enum ProbeState: Equatable {
        case testing
        case ok(ttftMs: Int)
        case failed(String)
    }

    var showAddSheet = false
    var connectionDraft: ProviderSetupDraft?
    var exportedBackupURL: URL? {
        didSet {
            if let oldValue, oldValue != exportedBackupURL { try? FileManager.default.removeItem(at: oldValue) }
        }
    }
    var isExporting = false
    var isImporting = false
    var showImporter = false
    var showExportPasswordAlert = false
    var includeDraftsInBackup = false
    var recoveryPlan: BackupRecoveryPlan?
    var recoveryMemoryReview: BackupRecoveryResult?
    var exportPassword = ""
    private(set) var importPasswordError: String?
    var pendingEncryptedImportURL: URL?
    var importPassword = ""
    var actionAlert: ActionAlert?
    var providerPendingDeletion: ProviderConfig?
    var probeStates: [UUID: ProbeState] = [:]
    var isBatchProbing = false

    @ObservationIgnored let preferences: AppPreferences
    @ObservationIgnored let balanceStore: ProviderBalanceStore
    @ObservationIgnored let webDAVCoordinator: WebDAVSyncChannel
    @ObservationIgnored let mcpStore: MCPServerStore

    init(
        preferences: AppPreferences = .shared,
        balanceStore: ProviderBalanceStore = .shared,
        sync: CloudSyncRuntime = .shared,
        mcpStore: MCPServerStore = .shared
    ) {
        self.preferences = preferences
        self.balanceStore = balanceStore
        self.webDAVCoordinator = sync.webDAV
        self.mcpStore = mcpStore
    }

    isolated deinit {
        if let exportedBackupURL { try? FileManager.default.removeItem(at: exportedBackupURL) }
        if let pendingEncryptedImportURL { try? FileManager.default.removeItem(at: pendingEncryptedImportURL) }
    }

    var webDAVStatusBadge: (text: String, color: Color) {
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

    var mcpStatusBadge: String {
        let enabledCount = mcpStore.servers.filter(\.isEnabled).count
        if mcpStore.servers.isEmpty {
            return String(localized: "未配置")
        }
        return String(localized: "已启用 \(enabledCount)/\(mcpStore.servers.count)")
    }

    func badge(for dest: SettingsDirectory.Destination) -> (text: String, color: Color)? {
        switch dest {
        case .webDAV: return webDAVStatusBadge
        case .mcpServers: return (mcpStatusBadge, .secondary)
        default: return nil
        }
    }

    func probeTimeMs(for providerID: UUID) -> Int? {
        if case .ok(let ms) = probeStates[providerID] {
            return ms
        }
        return nil
    }

    func probeSingleProvider(_ provider: ProviderConfig) async {
        guard let spec = provider.enabledModels.first, provider.hasConfiguredChatAPI else { return }
        probeStates[provider.id] = .testing
        do {
            let validate = provider.transmissionCheck(for: spec.id)
            let result = try await ProviderConnectivityService.pingModel(
                providerName: provider.name,
                protocolType: provider.protocolType,
                baseURL: provider.baseURL,
                apiKey: LLMHTTPPolicy.sanitizedAPIKey(provider.apiKey),
                apiKeys: provider.extraAPIKeys,
                customHeaders: provider.resolvedCustomHeaders,
                modelID: spec.id,
                supportsReasoning: spec.supportsReasoning,
                idleTimeoutSeconds: provider.customIdleTimeout, chatGPTPlanToken: provider.planToken,
                validateBeforeSending: validate
            )
            probeStates[provider.id] = .ok(ttftMs: result.ttftMs)
        } catch {
            probeStates[provider.id] = .failed(ModelSetup.verificationAdvice(for: error, checkingModel: true))
        }
    }

    func probeAllReadyProviders(_ displayed: [ProviderConfig]) async {
        let targets = displayed.filter(\.isReadyForChat)
        guard !targets.isEmpty else { return }
        isBatchProbing = true
        defer { isBatchProbing = false }
        var tasks: [Task<Void, Never>] = []
        for item in targets {
            tasks.append(Task { @MainActor in
                await self.probeSingleProvider(item)
            })
            if ProviderBalanceService.supportsBalanceQuery(protocolType: item.protocolType, baseURL: item.baseURL) {
                tasks.append(Task { @MainActor in
                    await self.balanceStore.refresh(provider: item)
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

    func exportBackup(in modelContext: ModelContext) async {
        exportedBackupURL = nil
        isExporting = true
        defer { isExporting = false }
        do {
            exportedBackupURL = try await BackupService.exportPlainV2TemporaryFile(context: modelContext)
        } catch {
            actionAlert = ActionAlert(title: String(localized: "导出失败"), message: error.localizedDescription)
        }
    }

    func exportEncryptedBackup(password: String, in modelContext: ModelContext) async {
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

    func importBackup(from url: URL, in modelContext: ModelContext) async {
        isImporting = true
        defer { isImporting = false }
        do {
            let (stagedURL, isEncrypted) = try await Task.detached(priority: .userInitiated) {
                let tempURL = try BackupService.stageImportFile(from: url)
                return (tempURL, EncryptedBackupService.isEncryptedBackupFile(at: tempURL))
            }.value
            if isEncrypted {
                discardPendingEncryptedImport()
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

    func applyEncryptedBackup(from url: URL, password: String, in modelContext: ModelContext) async {
        importPasswordError = nil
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
                importPasswordError = error.localizedDescription
                importPassword = ""
                pendingEncryptedImportURL = url
                return
            } else {
                try? FileManager.default.removeItem(at: url)
                pendingEncryptedImportURL = nil
            }
            actionAlert = ActionAlert(title: String(localized: "导入失败"), message: error.localizedDescription)
        }
    }

    func discardPendingEncryptedImport() {
        if let temp = pendingEncryptedImportURL {
            try? FileManager.default.removeItem(at: temp)
        }
        importPasswordError = nil
        pendingEncryptedImportURL = nil
        importPassword = ""
    }
}

private struct SettingsWorkspaceModalsModifier: ViewModifier {
    @Bindable var controller: SettingsWorkspaceController
    let modelContext: ModelContext
    let onProviderCreated: (ProviderConfig) -> Void
    let onQuickSetupCompleted: (ProviderConfig) -> Void
    let onProviderDeleted: (UUID) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $controller.showAddSheet) {
                AddProviderSheet { created in
                    onProviderCreated(created)
                }
            }
            .sheet(item: $controller.connectionDraft) { draft in
                QuickKeySetupSheet(draft: draft) { provider, _ in
                    onQuickSetupCompleted(provider)
                }
            }
            .sheet(item: $controller.recoveryPlan) { plan in
                BackupRecoverySheet(plan: plan) { selected, connections in
                    controller.recoveryPlan = nil
                    controller.isImporting = true
                    Task { @MainActor in
                        defer { controller.isImporting = false }
                        do {
                            try await plan.prepareBlobFiles(for: selected)
                            let result = try plan.applyWithMemoryReview(selected, in: modelContext, connections: connections)
                            SearchIndexer.shared.scheduleRebuild(in: modelContext.container)
                            controller.actionAlert = .init(title: result.summary.title, message: result.message,
                                                           memoryReview: result.shouldOfferReview ? result : nil)
                        } catch {
                            controller.actionAlert = .init(title: String(localized: "导入失败"), message: error.localizedDescription)
                        }
                    }
                }
            }
            .fileImporter(
                isPresented: $controller.showImporter,
                allowedContentTypes: [
                    UTType(filenameExtension: FugueV2Constants.backupFileExtension) ?? .data,
                    .zip,
                    .json
                ]
            ) { result in
                switch result {
                case .success(let url):
                    Task { await controller.importBackup(from: url, in: modelContext) }
                case .failure(let error):
                    controller.actionAlert = .init(title: String(localized: "无法打开文件"), message: error.localizedDescription)
                }
            }
            .sheet(item: $controller.recoveryMemoryReview) { result in
                BackupRecoveryMemoryReviewSheet(result: result)
            }
            .alert(item: $controller.actionAlert) { alert in
                if let result = alert.memoryReview {
                    Alert(
                        title: Text(alert.title), message: Text(alert.message),
                        primaryButton: .default(Text("查看记忆设置")) {
                            controller.recoveryMemoryReview = result
                        },
                        secondaryButton: .cancel(Text("完成"))
                    )
                } else {
                    Alert(title: Text(alert.title), message: Text(alert.message), dismissButton: .default(Text("好")))
                }
            }
            .alert("设置加密备份密码", isPresented: $controller.showExportPasswordAlert) {
                SecureField("至少 8 位字符的密码", text: $controller.exportPassword)
                Button("取消", role: .cancel) { controller.exportPassword = "" }
                Button("加密生成") {
                    let pwd = controller.exportPassword
                    controller.exportPassword = ""
                    Task { await controller.exportEncryptedBackup(password: pwd, in: modelContext) }
                }
            } message: {
                Text("将使用 AES-GCM 加密导出所有对话、服务商自定义地址及 API Key。请设置至少 8 位密码并妥善保管，遗忘后无法恢复。")
            }
            .alert(
                "确认删除服务商？",
                isPresented: Binding(
                    get: { controller.providerPendingDeletion != nil },
                    set: { if !$0 { controller.providerPendingDeletion = nil } }
                ),
                presenting: controller.providerPendingDeletion
            ) { provider in
                Button("取消", role: .cancel) {
                    controller.providerPendingDeletion = nil
                }
                Button("删除并清除密钥", role: .destructive) {
                    controller.providerPendingDeletion = nil
                    do {
                        let deletedID = try SystemIntegration.shared.deleteProvider(provider, in: modelContext)
                        controller.probeStates.removeValue(forKey: deletedID)
                        onProviderDeleted(deletedID)
                    } catch {
                        controller.actionAlert = .init(title: String(localized: "删除服务商失败"), message: error.localizedDescription)
                    }
                }
            } message: { provider in
                Text("将移除「\(provider.name)」及其保存在本机钥匙串中的 API Key 与敏感请求头。")
            }
            .alert(
                "输入备份解密密码",
                isPresented: Binding(
                    get: { controller.pendingEncryptedImportURL != nil },
                    set: { _ in } // Only explicit cancel or submit owns the staged file.
                )
            ) {
                SecureField("加密备份密码", text: $controller.importPassword)
                Button("取消", role: .cancel) {
                    controller.discardPendingEncryptedImport()
                }
                Button("解密并预览") {
                    if let fileURL = controller.pendingEncryptedImportURL {
                        let pwd = controller.importPassword
                        controller.pendingEncryptedImportURL = nil
                        controller.importPassword = ""
                        Task { await controller.applyEncryptedBackup(from: fileURL, password: pwd, in: modelContext) }
                    }
                }
            } message: {
                if let error = controller.importPasswordError { Text(verbatim: error) }
                else { Text("输入密码后可以查看备份中的资料并选择要恢复的项目。") }
            }
    }
}

extension View {
    func settingsWorkspaceModals(
        controller: SettingsWorkspaceController,
        modelContext: ModelContext,
        onProviderCreated: @escaping (ProviderConfig) -> Void,
        onQuickSetupCompleted: ((ProviderConfig) -> Void)? = nil,
        onProviderDeleted: @escaping (UUID) -> Void = { _ in }
    ) -> some View {
        modifier(
            SettingsWorkspaceModalsModifier(
                controller: controller,
                modelContext: modelContext,
                onProviderCreated: onProviderCreated,
                onQuickSetupCompleted: onQuickSetupCompleted ?? onProviderCreated,
                onProviderDeleted: onProviderDeleted
            )
        )
    }
}

struct SettingsBackupActionRows: View {
    @Bindable var workspace: SettingsWorkspaceController
    let modelContext: ModelContext
    let directConnectSubtitle: LocalizedStringKey
    let shareTint: Color
    var rowFont: Font? = nil

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(DS.StatusText.success)
            VStack(alignment: .leading, spacing: 2) {
                Text("纯客户端本地直连")
                    .font(.footnote.weight(.semibold))
                Text(directConnectSubtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }

        Button {
            Task { await workspace.exportBackup(in: modelContext) }
        } label: {
            Group {
                if workspace.isExporting {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在生成备份…") }
                } else {
                    Label("导出普通备份 (.fuguebackup)", systemImage: "square.and.arrow.up")
                }
            }
            .font(rowFont)
        }
        .disabled(workspace.isExporting || !PersistenceController.canCommitUserData(in: modelContext))

        Toggle("加密换机备份包含未发送草稿", isOn: $workspace.includeDraftsInBackup)

        Button {
            workspace.exportPassword = ""
            workspace.showExportPasswordAlert = true
        } label: {
            Label("导出密码加密备份 (含 API Key)", systemImage: "lock.doc")
                .font(rowFont)
        }
        .disabled(workspace.isExporting || !PersistenceController.canCommitUserData(in: modelContext))

        if let url = workspace.exportedBackupURL {
            ShareLink(item: url) {
                Label("点击分享或保存导出的备份文件", systemImage: "arrow.up.doc.fill")
                    .font(rowFont?.weight(.medium))
                    .foregroundStyle(shareTint)
            }
        }

        Button {
            workspace.showImporter = true
        } label: {
            Group {
                if workspace.isImporting {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在导入…") }
                } else {
                    Label("从备份文件导入", systemImage: "square.and.arrow.down")
                }
            }
            .font(rowFont)
        }
        .disabled(workspace.isImporting)
    }
}
