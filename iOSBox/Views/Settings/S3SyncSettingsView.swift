import FuguePersistence
import SwiftData
import SwiftUI

struct S3SyncSettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var coordinator = S3FugueSyncCoordinator.shared

    @State private var config = S3FugueSyncCoordinator.loadConfig()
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
                    if showSecrets {
                        TextField("Access Key ID", text: $accessKey)
                        TextField("Secret Access Key", text: $secretKey)
                        TextField("端到端同步加密密码（至少 8 位）", text: $passphrase)
                    } else {
                        SecureField("Access Key ID", text: $accessKey)
                        SecureField("Secret Access Key", text: $secretKey)
                        SecureField("端到端同步加密密码（至少 8 位）", text: $passphrase)
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                Toggle("显示密钥明文", isOn: $showSecrets)
            }

            Section("操作") {
                Button("保存配置") {
                    saveAll()
                }

                Button {
                    Task { await runTest() }
                } label: {
                    if isTesting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在验证连接…")
                        }
                    } else {
                        Label("测试 S3 / R2 连接", systemImage: "network")
                    }
                }
                .disabled(isTesting || coordinator.isSyncing)

                Button {
                    Task { await runSmartSync() }
                } label: {
                    if coordinator.isSyncing {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在加密同步…")
                        }
                    } else {
                        Label("立即智能同步（拉取合并并上传）", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                    }
                }
                .disabled(isTesting || coordinator.isSyncing)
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
            config = S3FugueSyncCoordinator.loadConfig()
            let creds = S3FugueSyncCoordinator.loadCredentials()
            accessKey = creds.accessKey
            secretKey = creds.secretKey
            passphrase = creds.passphrase
        }
    }

    private func applyPreset(_ preset: Preset) {
        switch preset {
        case .r2:
            config.endpointURL = "https://<account-id>.r2.cloudflarestorage.com"
            config.region = "auto"
            config.usePathStyle = true
        case .s3:
            config.endpointURL = "https://s3.us-east-1.amazonaws.com"
            config.region = "us-east-1"
            config.usePathStyle = true
        case .b2:
            config.endpointURL = "https://s3.us-west-004.backblazeb2.com"
            config.region = "us-west-004"
            config.usePathStyle = true
        case .minio:
            config.endpointURL = "http://192.168.1.100:9000"
            config.region = "us-east-1"
            config.usePathStyle = true
        }
    }

    private func saveAll() {
        do {
            _ = try config.validatedEndpointURL()
            S3FugueSyncCoordinator.saveConfig(config)
            let ok = S3FugueSyncCoordinator.saveCredentials(accessKey: accessKey, secretKey: secretKey, passphrase: passphrase)
            statusIsError = !ok
            statusText = ok ? String(localized: "已保存 S3 / R2 同步配置到钥匙串。") : String(localized: "无法写入系统钥匙串，请重试。")
        } catch {
            statusIsError = true
            statusText = error.localizedDescription
        }
    }

    private func runTest() async {
        isTesting = true
        statusText = nil
        defer { isTesting = false }
        do {
            let exists = try await coordinator.testConnection(config: config, accessKey: accessKey, secretKey: secretKey)
            statusIsError = false
            statusText = exists
                ? String(localized: "连接成功，已检测到远端加密快照清单。")
                : String(localized: "连接成功，桶中尚无快照，可直接开始首次同步。")
        } catch {
            statusIsError = true
            statusText = error.localizedDescription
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
            statusIsError = false
            statusText = summary
        } catch {
            statusIsError = true
            statusText = error.localizedDescription
        }
    }
}
