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

    private enum Preset: String, CaseIterable, Identifiable {
        case r2 = "Cloudflare R2"
        case s3 = "AWS S3"
        case b2 = "Backblaze B2"
        case minio = "自托管 MinIO"

        var id: String { rawValue }

        var defaults: (endpoint: String, region: String) {
            switch self {
            case .r2: ("https://<account-id>.r2.cloudflarestorage.com", "auto")
            case .s3: ("https://s3.us-east-1.amazonaws.com", "us-east-1")
            case .b2: ("https://s3.us-west-004.backblazeb2.com", "us-west-004")
            case .minio: ("http://192.168.1.100:9000", "us-east-1")
            }
        }
    }

    var body: some View {
        Form {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Preset.allCases) { preset in
                            Button(preset.rawValue) {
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
                Button("保存配置") {
                    saveAll()
                }
                asyncActionButton("测试 S3 / R2 连接", systemImage: "network", busyTitle: "正在验证连接…", isBusy: isTesting) {
                    await runTest()
                }
                asyncActionButton("立即智能同步（拉取合并并上传）", systemImage: "arrow.triangle.2.circlepath.circle.fill", busyTitle: "正在加密同步…", isBusy: coordinator.isSyncing) {
                    await runSmartSync()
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
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle("S3 / R2 加密对象存储同步")
        .onAppear {
            config = S3SyncCredentialsStore.loadConfig()
            let creds = S3SyncCredentialsStore.loadCredentials()
            accessKey = creds.accessKey
            secretKey = creds.secretKey
            passphrase = creds.passphrase
        }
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
        .disabled(isTesting || coordinator.isSyncing)
    }

    private func applyPreset(_ preset: Preset) {
        (config.endpointURL, config.region) = preset.defaults
        config.usePathStyle = true
    }

    private func setStatus(_ message: String, isError: Bool) {
        statusIsError = isError
        statusText = message
    }

    private func saveAll() {
        do {
            _ = try config.validatedEndpointURL()
            S3SyncCredentialsStore.saveConfig(config)
            let ok = S3SyncCredentialsStore.saveCredentials(accessKey: accessKey, secretKey: secretKey, passphrase: passphrase)
            setStatus(ok ? String(localized: "已保存 S3 / R2 同步配置到钥匙串。") : String(localized: "无法写入系统钥匙串，请重试。"), isError: !ok)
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

    private func runSmartSync() async {
        statusText = nil
        do {
            saveAll()
            guard !statusIsError else { return }
            let summary = try await coordinator.smartSync(
                config: config,
                accessKey: accessKey,
                secretKey: secretKey,
                passphrase: passphrase,
                in: modelContext
            )
            setStatus(summary, isError: false)
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }
}
