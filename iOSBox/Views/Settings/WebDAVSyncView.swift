import SwiftUI
import SwiftData
import FuguePersistence

struct WebDAVDraftConfig: Equatable, Codable {
    static let defaultRemotePath = "Fugue/fugue-sync.enc.json"

    var serverURL: String = "" {
        didSet {
            if oldValue != serverURL && !ProviderSetupDraft.sameOrigin(oldValue, serverURL) {
                password = ""
                syncPassphrase = ""
            }
        }
    }
    var username: String = "" {
        didSet {
            if oldValue.trimmingCharacters(in: .whitespacesAndNewlines) != normalizedUsername {
                password = ""
                syncPassphrase = ""
            }
        }
    }
    var password: String = ""
    var remotePath: String = Self.defaultRemotePath
    var syncPassphrase: String = ""

    var normalizedServerURL: String {
        serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var normalizedUsername: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var normalizedRemotePath: String {
        let clean = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? Self.defaultRemotePath : clean
    }

    var normalized: WebDAVDraftConfig {
        WebDAVDraftConfig(
            serverURL: normalizedServerURL,
            username: normalizedUsername,
            password: password,
            remotePath: normalizedRemotePath,
            syncPassphrase: syncPassphrase
        )
    }

    var serverTargetValidationError: String? {
        guard !normalizedServerURL.isEmpty else { return nil }
        do {
            _ = try WebDAVSyncService.resolvedTarget(serverURL: normalizedServerURL, remotePath: normalizedRemotePath)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var canAuthenticate: Bool {
        !normalizedServerURL.isEmpty
            && !normalizedUsername.isEmpty
            && !password.isEmpty
            && serverTargetValidationError == nil
    }

    var canSyncEncrypted: Bool {
        canAuthenticate && EncryptedBackupService.isValidExportPassword(syncPassphrase)
    }

    var hasAnyConfiguredValue: Bool {
        !normalizedServerURL.isEmpty
            || !normalizedUsername.isEmpty
            || !password.isEmpty
            || !syncPassphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || normalizedRemotePath != Self.defaultRemotePath
    }

    var validationError: String? {
        if let targetError = serverTargetValidationError {
            return targetError
        }
        if !syncPassphrase.isEmpty && !EncryptedBackupService.isValidExportPassword(syncPassphrase) {
            return String(localized: "同步加密密码至少需要 8 位字符。")
        }
        return nil
    }

    func hasUnsavedChanges(comparedTo saved: WebDAVDraftConfig) -> Bool {
        normalized != saved.normalized
    }

    func canSave(comparedTo saved: WebDAVDraftConfig) -> Bool {
        hasUnsavedChanges(comparedTo: saved) && validationError == nil
    }

    @MainActor
    func testConnection(using probe: (String, String, String) async throws -> Void) async throws {
        let clean = normalized
        try await probe(clean.serverURL, clean.username, clean.password)
    }

    func shouldAutoSaveOnDisappear(comparedTo saved: WebDAVDraftConfig, didProbe: Bool = false) -> Bool {
        guard !didProbe, canSave(comparedTo: saved), hasAnyConfiguredValue else { return false }
        let cleanSaved = saved.normalized
        if !cleanSaved.normalizedServerURL.isEmpty && normalizedServerURL.isEmpty { return false }
        if !cleanSaved.normalizedUsername.isEmpty && normalizedUsername.isEmpty { return false }
        if !cleanSaved.password.isEmpty && password.isEmpty { return false }
        if !cleanSaved.syncPassphrase.isEmpty && syncPassphrase.isEmpty { return false }
        return true
    }

    @MainActor
    static func load(
        from preferences: AppPreferences,
        passwordAccount: String = WebDAVSyncService.webDAVPasswordAccount,
        passphraseAccount: String = WebDAVSyncService.webDAVPassphraseAccount
    ) -> WebDAVDraftConfig {
        var draft = WebDAVDraftConfig(
            serverURL: preferences.webDAVServerURL,
            username: preferences.webDAVUsername,
            password: "",
            remotePath: preferences.webDAVRemotePath,
            syncPassphrase: ""
        ).normalized
        if preferences.webDAVUsesBoundCredentials {
            let record = ProviderCredentialStore.loadWebDAVBoundConfiguration(passwordAccount: passwordAccount)
            if let saved = try? JSONDecoder().decode(Self.self, from: Data(record.utf8)),
               saved.serverURL == draft.serverURL, saved.username == draft.username,
               saved.remotePath == draft.remotePath {
                draft = saved
            }
        } else {
            draft.password = ProviderCredentialStore.loadWebDAVSecret(account: passwordAccount)
            draft.syncPassphrase = ProviderCredentialStore.loadWebDAVSecret(account: passphraseAccount)
        }
        return draft
    }

    @MainActor
    @discardableResult
    func persist(
        to preferences: AppPreferences,
        passwordAccount: String = WebDAVSyncService.webDAVPasswordAccount,
        passphraseAccount: String = WebDAVSyncService.webDAVPassphraseAccount
    ) -> Bool {
        let clean = normalized
        let previous = Self.load(from: preferences, passwordAccount: passwordAccount, passphraseAccount: passphraseAccount)
        guard clean.validationError == nil else { return false }
        guard let data = try? JSONEncoder().encode(clean),
              let value = String(data: data, encoding: .utf8),
              ProviderCredentialStore.saveWebDAVBoundConfiguration(value, passwordAccount: passwordAccount) else { return false }
        if clean != previous { preferences.didChangeWebDAVConfiguration() }
        preferences.webDAVUsesBoundCredentials = true
        ProviderCredentialStore.deleteWebDAVLegacySecrets(passwordAccount: passwordAccount, passphraseAccount: passphraseAccount)
        if preferences.webDAVServerURL != clean.serverURL || preferences.webDAVUsername != clean.username ||
            preferences.webDAVRemotePath != clean.remotePath {
            preferences.webDAVLastRemoteETag = ""
            preferences.webDAVLastRemoteModifiedAt = nil
            preferences.webDAVLastSyncAt = nil
        }
        preferences.webDAVServerURL = clean.serverURL
        preferences.webDAVUsername = clean.username
        preferences.webDAVRemotePath = clean.remotePath
        return true
    }
}

struct WebDAVSyncView: View {
    @State private var enteredSnapshotCode = ""
    @State private var confirmLegacyRecovery = false
    @State private var showAdvancedSync = false
    @State private var revealPassword = false
    @State private var revealPassphrase = false
    @State private var copiedSnapshotCode = false
    @Environment(\.modelContext) private var modelContext
    @Environment(AppEnvironment.self) private var injectedEnvironment: AppEnvironment?
    private var services: AppEnvironment { injectedEnvironment ?? .shared }
    private var preferences: AppPreferences { services.preferences }
    private var coordinator: WebDAVSyncChannel { services.sync.webDAV }

    @State private var draft = WebDAVDraftConfig()
    @State private var savedDraft = WebDAVDraftConfig()
    @State private var didProbe = false
    @State private var hasLoadedInitialDraft = false

    @State private var isBusy = false
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var showClearConfirm = false
    @State private var confirmCloudOverwrite = false
    @State private var loadedScope: String?
    @State private var snapshotCode: UUID?
    @State private var tombstoneCount = 0

    private var currentScope: String? {
        try? FugueV2WebDAVSyncEngine.snapshotScope(serverURL: draft.normalizedServerURL,
                                                   remotePath: draft.normalizedRemotePath,
                                                   username: draft.normalizedUsername)
    }

    private var canAuthenticate: Bool {
        draft.canAuthenticate
    }

    private var canSyncEncrypted: Bool {
        draft.canSyncEncrypted
    }

    private var activeBusy: Bool {
        isBusy || coordinator.isSyncing
    }

    var body: some View {
        @Bindable var preferences = services.preferences
        Form {
            Section {
                inputFieldRow("WebDAV 地址", placeholder: "例如：https://dav.jianguoyun.com/dav/", keyboard: .URL, text: $draft.serverURL)
                inputFieldRow("账号 / 用户名", placeholder: "请输入账号", text: $draft.username)
                secretFieldRow("WebDAV 密码 / 应用专用密码", placeholder: "请输入密码", text: $draft.password,
                               isRevealed: $revealPassword, hideLabel: String(localized: "隐藏密码"), showLabel: String(localized: "显示密码"))
                inputFieldRow("远端同步目录前缀", placeholder: "例如：Fugue/fugue-sync.enc.json（v2 同步写入同级 v2/ 目录）",
                              accessibilityLabel: "远端文件路径", text: $draft.remotePath)
            } header: {
                Text("服务器连接")
            } footer: {
                Text("支持坚果云、Nextcloud、群晖 NAS 等标准 WebDAV。修改服务器域名或账号后出于安全保护需重新输入密码；连接其他设备时请使用 HTTPS。")
            }

            Section {
                secretFieldRow("同步加密密码（至少 8 位）", placeholder: "请输入加密密码", text: $draft.syncPassphrase,
                               isRevealed: $revealPassphrase, hideLabel: String(localized: "隐藏加密密码"), showLabel: String(localized: "显示加密密码"))

                if let validationError = draft.validationError {
                    Label(validationError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(DS.StatusText.warning)
                } else if draft.hasUnsavedChanges(comparedTo: savedDraft) {
                    Label("有未保存的配置修改", systemImage: "pencil.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(DS.StatusText.warning)
                } else if savedDraft.hasAnyConfiguredValue {
                    Label("配置已保存至本机与钥匙串", systemImage: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(DS.StatusText.success)
                }

                Button {
                    if saveConfig() {
                        setStatus(String(localized: "已安全保存 WebDAV 配置与凭据。"))
                    }
                } label: {
                    Label("保存配置", systemImage: "checkmark.shield")
                }
                .disabled(activeBusy || !draft.canSave(comparedTo: savedDraft))

                Button {
                    Task { await runTestConnection() }
                } label: {
                    Label("测试连接", systemImage: "antenna.radiowaves.left.and.right")
                }
                .disabled(!canAuthenticate || activeBusy)
            } header: {
                Text("端到端备份加密密码")
            } footer: {
                Text("所有密码均加密保存于 iOS 系统 Keychain，上传云端前使用 AES-GCM + PBKDF2 本地加密，服务器仅看到密文。")
            }

            Section {
                Toggle("开启自动静默同步", isOn: Binding(
                    get: { preferences.webDAVAutoSyncEnabled },
                    set: { enabled in
                        if enabled {
                            guard saveConfig() else { return }
                        }
                        preferences.webDAVAutoSyncEnabled = enabled
                    }
                ))
                .disabled(activeBusy || (!canSyncEncrypted && !preferences.webDAVAutoSyncEnabled))

                if activeBusy {
                    Text("正在同步，请稍后再更改。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if !canSyncEncrypted {
                    Text("请先填写服务器地址、账号、密码和至少 8 位的同步加密密码。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                if preferences.webDAVAutoSyncEnabled {
                    Picker("同步最小间隔", selection: $preferences.webDAVAutoSyncIntervalMinutes) {
                        Text("5 分钟").tag(5)
                        Text("15 分钟").tag(15)
                        Text("30 分钟").tag(30)
                        Text("60 分钟").tag(60)
                    }
                }
            } header: {
                Text("自动同步")
            } footer: {
                Text("采用 v2 分片加密同步目录（Fugue/v2/），支持按内容寻址增量去重并携带删除墓碑以防已删对话复活。开启自动同步后，进入或离开「夜奔」超过间隔时会自动双向合并。")
            }

            Section {
                Button {
                    Task { await runSmartBidirectionalSync() }
                } label: {
                    Label("立即同步", systemImage: "arrow.triangle.2.circlepath.icloud")
                }
                .disabled(!canSyncEncrypted || activeBusy || !PersistenceController.canCommitUserData(in: modelContext))

                DisclosureGroup("高级同步操作", isExpanded: $showAdvancedSync) {
                    let checkpoint = loadedScope == currentScope ? snapshotCode : nil
                    IncrementalSyncButton {
                        Task { await runSmartBidirectionalSync(pushVerification: .incremental) }
                    }
                    .disabled(checkpoint == nil || !canSyncEncrypted || activeBusy || !PersistenceController.canCommitUserData(in: modelContext))

                    Button {
                        Task { await runCheckRemoteStatus() }
                    } label: {
                        Label("检查云端备份状态", systemImage: "arrow.triangle.2.circlepath.icloud")
                    }
                    .disabled(!canAuthenticate || activeBusy)

                    Button {
                        confirmCloudOverwrite = true
                    } label: {
                        Label("用本机副本覆盖云端", systemImage: "icloud.and.arrow.up")
                    }
                    .disabled(!canSyncEncrypted || activeBusy || !PersistenceController.canCommitUserData(in: modelContext))

                    Button {
                        Task { await runEncryptedDownloadAndMerge() }
                    } label: {
                        Label("从云端拉取并合并", systemImage: "icloud.and.arrow.down")
                    }
                    .disabled(!canSyncEncrypted || activeBusy || !PersistenceController.canCommitUserData(in: modelContext))

                    TextField("可信设备的快照校验码（新设备首次配对）", text: $enteredSnapshotCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let code = checkpoint {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("本机快照校验码")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(code.uuidString)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Button {
                                UIPasteboard.general.string = code.uuidString
                                copiedSnapshotCode = true
                            } label: {
                                Label(copiedSnapshotCode ? String(localized: "已复制") : String(localized: "复制"),
                                      systemImage: copiedSnapshotCode ? "checkmark" : "doc.on.doc")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Button("恢复旧版单文件备份…") { confirmLegacyRecovery = true }
                        .disabled(!canSyncEncrypted || activeBusy || !PersistenceController.canCommitUserData(in: modelContext))
                }
            } header: {
                Text("同步操作")
            }

            if activeBusy
                || statusMessage != nil
                || (coordinator.lastSyncError?.isEmpty == false)
                || coordinator.remoteMetadata != nil
                || !preferences.webDAVLastAutoSyncSummary.isEmpty
                || preferences.webDAVLastSyncAt != nil {
                Section("状态") {
                    if activeBusy {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在与 WebDAV 通信…")
                                .font(.subheadline)
                        }
                    }

                    if let statusMessage {
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(statusIsError ? .red : .primary)
                    } else if let autoError = coordinator.lastSyncError, !autoError.isEmpty {
                        Text(autoError)
                            .font(.footnote)
                            .foregroundStyle(DS.StatusText.error)
                    } else if !preferences.webDAVLastAutoSyncSummary.isEmpty {
                        Text(preferences.webDAVLastAutoSyncSummary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    if let meta = coordinator.remoteMetadata {
                        remoteStatusRows(meta)
                    }

                    if let lastSync = preferences.webDAVLastSyncAt {
                        LabeledContent("上次同步") {
                            Text(lastSync, format: .dateTime.year().month().day().hour().minute())
                        }
                    }
                }
            }

            if draft.hasAnyConfiguredValue || savedDraft.hasAnyConfiguredValue {
                Section {
                    Button("清除本地 WebDAV 凭据", role: .destructive) {
                        showClearConfirm = true
                    }
                    .disabled(activeBusy)
                }
            }
        }
        .navigationTitle("WebDAV 加密云同步")
        .task(id: activeBusy ? nil : currentScope) {
            loadedScope = nil
            guard !activeBusy, let scope = currentScope else { return }
            let code = await Task.detached(priority: .utility) {
                try? SyncCheckpointStore(defaults: .standard).read(scope)
            }.value
            guard !Task.isCancelled else { return }
            snapshotCode = code
            loadedScope = scope
        }
        .task(id: activeBusy) {
            guard !activeBusy else { return }
            let count = await Task.detached(priority: .utility) { SyncTombstoneStore.shared.count() }.value
            if !Task.isCancelled { tombstoneCount = count }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let loaded = WebDAVDraftConfig.load(from: preferences)
            draft = loaded
            savedDraft = loaded
            didProbe = false
            hasLoadedInitialDraft = true
        }
        .onDisappear {
            if hasLoadedInitialDraft && draft.shouldAutoSaveOnDisappear(comparedTo: savedDraft, didProbe: didProbe) {
                saveConfig()
            }
        }
        .confirmationDialog("覆盖云端备份？", isPresented: $confirmCloudOverwrite, titleVisibility: .visible) {
            Button("覆盖云端文件", role: .destructive) { Task { await runEncryptedUpload() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这将用本机当前数据替换云端文件；其他设备尚未合并的内容可能丢失。")
        }
        .confirmationDialog("恢复旧版备份？", isPresented: $confirmLegacyRecovery, titleVisibility: .visible) {
            Button("恢复旧版备份", role: .destructive) { Task { await runEncryptedDownloadAndMerge(allowLegacyRecovery: true) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("旧版备份没有可核对的快照校验码。请确认这份备份来自可信来源，且确实是你想恢复的版本。")
        }
        .alert("确认清除 WebDAV 配置？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认清除", role: .destructive) {
                clearAllCredentials()
            }
        } message: {
            Text("将删除本地保存的 WebDAV 地址、账号及钥匙串中的密码和同步加密密钥，不会影响云端已有文件。")
        }
    }

    @ViewBuilder
    private func remoteStatusRows(_ meta: WebDAVRemoteMetadata) -> some View {
        if !meta.exists {
            LabeledContent("云端备份") {
                Text("云端暂无备份")
                    .foregroundStyle(.secondary)
            }
        } else {
            let remoteNewer = WebDAVSyncPolicy.isRemoteNewer(
                remote: meta,
                knownETag: preferences.webDAVLastRemoteETag,
                knownModifiedAt: preferences.webDAVLastRemoteModifiedAt
            )
            LabeledContent("云端比对") {
                Text(remoteNewer ? String(localized: "云端有更新") : String(localized: "与云端一致"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(remoteNewer ? .orange : .green)
            }
            if tombstoneCount > 0 {
                LabeledContent("已记录删除墓碑") {
                    Text("\(tombstoneCount)")
                        .monospacedDigit()
                }
            }
            if let remoteDate = meta.lastModified {
                LabeledContent("云端修改时间") {
                    Text(remoteDate, format: .dateTime.year().month().day().hour().minute())
                }
            }
            if let size = meta.contentLength, size > 0 {
                LabeledContent("云端文件大小") {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
            }
        }
    }

    private var keychainWriteErrorMessage: String {
        String(localized: "无法写入系统钥匙串，请解锁设备后重试。")
    }

    private func setStatus(_ message: String, isError: Bool = false) {
        statusIsError = isError
        statusMessage = message
    }

    private func runBusyTask(requiresSavedConfig: Bool = true, _ work: () async -> Void) async {
        if requiresSavedConfig { guard saveConfig() else { return } }
        isBusy = true
        statusMessage = nil
        defer { isBusy = false }
        await work()
    }

    private func inputFieldRow(
        _ title: LocalizedStringKey,
        placeholder: LocalizedStringKey,
        accessibilityLabel: LocalizedStringKey? = nil,
        keyboard: UIKeyboardType = .default,
        text: Binding<String>
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .accessibilityLabel(Text(accessibilityLabel ?? title))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboard)
        }
    }

    private func secretFieldRow(
        _ title: LocalizedStringKey,
        placeholder: LocalizedStringKey,
        text: Binding<String>,
        isRevealed: Binding<Bool>,
        hideLabel: String,
        showLabel: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Group {
                    if isRevealed.wrappedValue {
                        TextField(placeholder, text: text)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField(placeholder, text: text)
                    }
                }
                .accessibilityLabel(Text(title))
                Button {
                    isRevealed.wrappedValue.toggle()
                } label: {
                    Image(systemName: isRevealed.wrappedValue ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isRevealed.wrappedValue ? hideLabel : showLabel)
            }
        }
    }

    @discardableResult
    private func saveConfig() -> Bool {
        let clean = draft.normalized
        guard clean.persist(to: preferences) else {
            setStatus(clean.validationError ?? keychainWriteErrorMessage, isError: true)
            return false
        }
        draft = clean
        didProbe = false
        savedDraft = clean
        return true
    }

    private func clearAllCredentials() {
        let cleared = WebDAVDraftConfig()
        guard cleared.persist(to: preferences) else {
            setStatus(keychainWriteErrorMessage, isError: true)
            return
        }
        draft = cleared
        didProbe = false
        savedDraft = cleared
        preferences.webDAVServerURL = ""
        preferences.webDAVUsername = ""
        preferences.webDAVRemotePath = WebDAVDraftConfig.defaultRemotePath
        ProviderCredentialStore.deleteWebDAVLegacySecrets(
            passwordAccount: WebDAVSyncService.webDAVPasswordAccount,
            passphraseAccount: WebDAVSyncService.webDAVPassphraseAccount
        )
        coordinator.clearCachedState(preferences: preferences)
        setStatus(String(localized: "已清除本地 WebDAV 凭据与同步状态。"))
    }

    private func runTestConnection() async {
        await runBusyTask(requiresSavedConfig: false) {
            let candidate = draft.normalized
            didProbe = true
            do {
                try await candidate.testConnection { url, username, password in
                    try await WebDAVSyncService.testConnection(serverURL: url, username: username, password: password)
                }
                guard draft.normalized == candidate else { return }
                if candidate.validationError == nil {
                    setStatus(String(localized: "WebDAV 连接验证成功。"))
                } else {
                    setStatus(String(localized: "WebDAV 服务器连接验证成功，请补全有效同步加密密码后保存。"))
                }
            } catch {
                guard draft.normalized == candidate else { return }
                setStatus(error.localizedDescription, isError: true)
            }
        }
    }

    private func runCheckRemoteStatus() async {
        await runBusyTask {
            if let meta = await coordinator.checkRemoteStatus(preferences: preferences) {
                setStatus(meta.exists ? String(localized: "已获取云端加密备份信息。") : String(localized: "云端尚未找到该同步文件。"))
            } else {
                setStatus(coordinator.lastSyncError ?? String(localized: "检查云端状态失败。"), isError: true)
            }
        }
    }

    private func runSmartBidirectionalSync(pushVerification: CloudSyncPushVerification = .strict) async {
        guard saveConfig() else { return }
        statusMessage = nil
        let trimmedCode = enteredSnapshotCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCode.isEmpty {
            await runEncryptedDownloadAndMerge()
            if !statusIsError { enteredSnapshotCode = "" }
            return
        }
        await coordinator.syncIfNeeded(trigger: .manualSmart, context: modelContext, preferences: preferences,
                                       pushVerification: pushVerification)
        if let err = coordinator.lastSyncError, !err.isEmpty {
            setStatus(err, isError: true)
            if err == CloudSyncError.snapshotTrustRequired.localizedDescription {
                DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.2)) { showAdvancedSync = true }
            }
        } else {
            setStatus(coordinator.lastStatusMessage ?? String(localized: "智能双向同步已完成。"))
        }
    }

    private func runEncryptedUpload() async {
        await runBusyTask {
            do {
                try await coordinator.forceOverwriteRemote(
                    serverURL: preferences.webDAVServerURL,
                    remotePath: preferences.webDAVRemotePath,
                    username: preferences.webDAVUsername,
                    password: draft.password,
                    passphrase: draft.syncPassphrase,
                    context: modelContext,
                    preferences: preferences
                )
                setStatus(String(localized: "已加密上传完整备份到 \(preferences.webDAVRemotePath)。"))
            } catch is CancellationError {
                return
            } catch {
                setStatus(error.localizedDescription, isError: true)
            }
        }
    }

    private func runEncryptedDownloadAndMerge(allowLegacyRecovery: Bool = false) async {
        await runBusyTask {
            do {
                let raw = enteredSnapshotCode.trimmingCharacters(in: .whitespacesAndNewlines)
                let trustedSnapshot = UUID(uuidString: raw)
                if !allowLegacyRecovery, !raw.isEmpty, trustedSnapshot == nil {
                    throw CloudSyncError.snapshotTrustRequired
                }
                let summary = try await coordinator.forceDownloadAndMerge(
                    serverURL: preferences.webDAVServerURL,
                    remotePath: preferences.webDAVRemotePath,
                    username: preferences.webDAVUsername,
                    password: draft.password,
                    passphrase: draft.syncPassphrase,
                    context: modelContext,
                    preferences: preferences,
                    trustedSnapshot: allowLegacyRecovery ? nil : trustedSnapshot,
                    allowLegacyRecovery: allowLegacyRecovery
                )
                enteredSnapshotCode = ""
                setStatus("\(summary.title)：\(summary.description)", isError: summary.hasWarnings)
            } catch is CancellationError {
                return
            } catch {
                setStatus(error.localizedDescription, isError: true)
            }
        }
    }
}
