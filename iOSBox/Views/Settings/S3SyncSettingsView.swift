import FuguePersistence
import SwiftData
import SwiftUI

struct S3SyncSettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var coordinator = CloudSyncRuntime.shared.s3

    @State private var config = S3SyncCredentialsStore.loadConfig()
    @State private var accessKey = ""
    @State private var secretKey = ""
    @State private var passphrase = ""
    @State private var showSecrets = false
    @State private var statusText: String?
    @State private var statusIsError = false
    @State private var isTesting = false
    @State private var enteredSnapshotCode = ""
    @State private var confirmLegacyRecovery = false
    @State private var credentialsUnavailable = false
    @State private var savedSnapshot: S3SyncCredentialsStore.Snapshot?
    @State private var savedRevision: String?

    private enum Preset: String, CaseIterable, Identifiable {
        case r2 = "Cloudflare R2"
        case s3 = "AWS S3"
        case b2 = "Backblaze B2"
        case minio = "MinIO"

        var title: String {
            self == .minio ? String(localized: "自托管 MinIO") : rawValue
        }

        var id: String { rawValue }

        var defaults: (endpoint: String, region: String) {
            switch self {
            case .r2: ("https://<account-id>.r2.cloudflarestorage.com", "auto")
            case .s3: ("https://s3.us-east-1.amazonaws.com", "us-east-1")
            case .b2: ("https://s3.us-west-004.backblazeb2.com", "us-west-004")
            case .minio: ("https://minio.example.com:9000", "us-east-1")
            }
        }
    }

    var body: some View {
        Form {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Preset.allCases) { preset in
                            Button(preset.title) {
                                applyPreset(preset)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }

                TextField("Endpoint（如 https://<id>.r2.cloudflarestorage.com）", text: $config.endpointURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("s3Sync.endpoint")
                TextField("Region（R2 填 auto，S3 填 us-east-1）", text: $config.region)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("s3Sync.region")
                TextField("Bucket 名称", text: $config.bucket)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("s3Sync.bucket")
                TextField("同步前缀（默认 Fugue/v2）", text: $config.prefix)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("使用 Path-Style 路径（R2 / MinIO 推荐）", isOn: $config.usePathStyle)
            } header: {
                Text("对象存储连接配置")
            } footer: {
                Text("与 WebDAV 使用同一套 Fugue/v2 客户端端到端加密格式（PBKDF2 + AES-256-GCM + CAS 去重），对象存储端仅见密文。")
            }

            Section {
                Toggle("前后台自动加密同步", isOn: $coordinator.autoSyncEnabled)
                    .disabled(!coordinator.isConfigured && !coordinator.autoSyncEnabled)
                    .accessibilityIdentifier("s3Sync.autoSyncToggle")

                if coordinator.autoSyncEnabled {
                    Picker("同步最小间隔", selection: $coordinator.autoSyncIntervalMinutes) {
                        Text("5 分钟").tag(5)
                        Text("15 分钟").tag(15)
                        Text("30 分钟").tag(30)
                        Text("60 分钟").tag(60)
                    }
                }
            } header: {
                Text("自动同步")
            } footer: {
                Text("开启后将在返回前台或切入后台时自动检测云端 ETag 变化并增量合并；若远端与本机均无变更则跳过上传。")
            }

            Section("密钥与端到端加密密码") {
                Group {
                    secretField("Access Key ID", text: $accessKey)
                    secretField("Secret Access Key", text: $secretKey)
                    secretField("端到端同步加密密码（至少 8 位）", text: $passphrase)
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                Toggle("显示密钥明文", isOn: $showSecrets)
            }

            Section("操作") {
                let checkpoint = try? coordinator.trustedSnapshotCode(for: config)
                Button("保存配置") {
                    saveAll()
                }
                .disabled(credentialsUnavailable)
                Button("重新载入已保存的配置") { loadSavedConfiguration() }
                asyncActionButton("测试 S3 / R2 连接", systemImage: "network", busyTitle: "正在验证连接…", isBusy: isTesting) {
                    await runTest()
                }
                asyncActionButton("立即智能同步（拉取合并并上传）", systemImage: "arrow.triangle.2.circlepath.circle.fill", busyTitle: "正在加密同步…", isBusy: coordinator.isSyncing) {
                    await runSmartSync()
                }
                IncrementalSyncButton {
                    Task { await runSmartSync(pushVerification: .incremental) }
                }
                .disabled(checkpoint == nil || credentialsUnavailable || accessKey.isEmpty || secretKey.isEmpty
                          || !EncryptedBackupService.isValidExportPassword(passphrase) || isTesting || coordinator.isSyncing
                          || !PersistenceController.canCommitUserData(in: modelContext))
                if let code = checkpoint {
                    LabeledContent("本机可信快照代码", value: code.uuidString)
                        .textSelection(.enabled)
                } else {
                    TextField("另一台可信设备的快照代码", text: $enteredSnapshotCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("迁移旧版 S3 快照") { confirmLegacyRecovery = true }
                }
            }

            if let statusText {
                Section("状态") {
                    Label(statusText, systemImage: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(statusIsError ? Color.orange : Color.green)
                }
            } else if let last = coordinator.lastSyncAt {
                Section("最近同步") {
                    LabeledContent("上次成功同步") {
                        Text(last.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let summary = coordinator.lastSummary {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .alert("确认迁移旧版快照？", isPresented: $confirmLegacyRecovery) {
            Button("取消", role: .cancel) { }
            Button("信任并迁移") { Task { await runSmartSync(allowLegacyRecovery: true) } }
        } message: {
            Text("旧版快照无法验证是否被回滚。请先确认存储内容可信，迁移后本机将记录可信快照。")
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle("S3 / R2 加密对象存储同步")
        .onAppear { loadSavedConfiguration() }
    }

    @ViewBuilder
    private func secretField(_ title: LocalizedStringKey, text: Binding<String>) -> some View {
        if showSecrets { TextField(title, text: text) } else { SecureField(title, text: text) }
    }

    private func asyncActionButton(_ title: LocalizedStringKey, systemImage: String, busyTitle: LocalizedStringKey, isBusy: Bool, action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            if isBusy {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(busyTitle) }
            } else {
                Label(title, systemImage: systemImage)
            }
        }
        .disabled(credentialsUnavailable || isTesting || coordinator.isSyncing)
    }

    private func applyPreset(_ preset: Preset) {
        (config.endpointURL, config.region) = preset.defaults
        config.usePathStyle = true
    }

    private func setStatus(_ message: String, isError: Bool) {
        statusIsError = isError
        statusText = message
    }

    private func loadSavedConfiguration() {
        do {
            let pair = try S3SyncCredentialsStore.snapshot()
            config = pair.config
            accessKey = pair.accessKey
            secretKey = pair.secretKey
            passphrase = pair.passphrase
            savedSnapshot = pair
            savedRevision = S3SyncCredentialsStore.authorizationRevision()
            credentialsUnavailable = false
            if statusIsError { statusText = nil }
        } catch {
            credentialsUnavailable = true
            setStatus(error.localizedDescription, isError: true)
        }
    }

    private func saveAll() {
        guard !credentialsUnavailable else { return }
        do {
            _ = try config.validatedEndpointURL()
            guard let savedSnapshot else { throw S3SyncCredentialsStore.StoreError.unavailable }
            let ok = S3SyncCredentialsStore.savePairedConfiguration(config, accessKey: accessKey, secretKey: secretKey,
                                                                     passphrase: passphrase, expectedOriginal: savedSnapshot,
                                                                     expectedRevision: savedRevision)
            if ok {
                do {
                    self.savedSnapshot = try S3SyncCredentialsStore.snapshot()
                    savedRevision = S3SyncCredentialsStore.authorizationRevision()
                    setStatus(String(localized: "已保存 S3 / R2 同步配置到钥匙串。"), isError: false)
                } catch {
                    self.savedSnapshot = nil
                    credentialsUnavailable = true
                    setStatus(String(localized: "配置已写入，但暂时无法重新读取钥匙串；请解锁设备后重新载入。"), isError: true)
                }
            } else {
                setStatus(String(localized: "配置可能已在其他窗口改变，或钥匙串不可用；请重新载入后重试。"), isError: true)
            }
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }

    private func runTest() async {
        isTesting = true
        statusText = nil
        defer { isTesting = false }
        do {
            let exists = try await coordinator.testConnection(config: config, accessKey: accessKey, secretKey: secretKey)
            setStatus(exists
                ? String(localized: "连接成功，已检测到远端加密快照清单。")
                : String(localized: "连接成功，桶中尚无快照，可直接开始首次同步。"), isError: false)
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }

    private func runSmartSync(allowLegacyRecovery: Bool = false, pushVerification: CloudSyncPushVerification = .strict) async {
        statusText = nil
        do {
            saveAll()
            guard !statusIsError else { return }
            let rawCode = enteredSnapshotCode.trimmingCharacters(in: .whitespacesAndNewlines)
            let trustedSnapshot = UUID(uuidString: rawCode)
            guard rawCode.isEmpty || trustedSnapshot != nil else { throw CloudSyncError.snapshotTrustRequired }
            let summary = try await coordinator.smartSync(
                config: config,
                accessKey: accessKey,
                secretKey: secretKey,
                passphrase: passphrase,
                in: modelContext,
                trustedSnapshot: trustedSnapshot,
                allowLegacyRecovery: allowLegacyRecovery,
                pushVerification: pushVerification
            )
            enteredSnapshotCode = ""
            setStatus(summary, isError: false)
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }
}
