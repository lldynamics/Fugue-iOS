import FugueCore
import FugueLLM
import SwiftUI

struct MCPServersSettingsView: View {
    @State private var store = MCPServerStore.shared
    @State private var editingServer: MCPServerConfig?
    @State private var showingNewServer = false
    @State private var refreshingID: UUID?
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var confirmRebuild = false

    var body: some View {
        Form {
            Section {
                if store.servers.isEmpty {
                    ContentUnavailableView(
                        "尚未连接外部 MCP 服务",
                        systemImage: "puzzlepiece.extension",
                        description: Text("添加支持 Streamable HTTP（JSON-RPC / SSE）的 Remote MCP 服务，即可在开启「智能工具」的单聊中经你审批后调用外部工具。")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(store.servers) { server in
                        MCPServerRow(
                            server: server,
                            isRefreshing: refreshingID == server.id,
                            onToggleEnabled: { store.setServerEnabled($0, for: server.id) },
                            onEdit: { editingServer = server },
                            onRefresh: { Task { await refresh(server) } },
                            onToggleTool: { name, enabled in
                                store.setToolEnabled(enabled, toolName: name, on: server.id)
                            }
                        )
                    }
                    .onDelete { offsets in
                        for idx in offsets.reversed() where store.servers.indices.contains(idx) {
                            store.delete(id: store.servers[idx].id)
                        }
                    }
                }

                Button {
                    showingNewServer = true
                } label: {
                    Label("添加 Remote MCP 服务", systemImage: "plus.circle.fill")
                }
                .accessibilityIdentifier("mcp.addServer")
            } header: {
                Text("已配置的 MCP 工具服务")
            } footer: {
                Text("所有 MCP Bearer Token 仅存储于系统钥匙串。默认每次工具调用均会弹出参数预览，经你点击「允许」后才会向远端 MCP 服务发出请求。")
            }
            .disabled(store.persistenceError != nil)

            if let error = store.persistenceError {
                Section("配置不可用") {
                    Text(error)
                    Button("重新载入已保存的配置") { store.reloadSavedConfiguration() }
                    if store.canRebuildAfterKeyLoss {
                        Button("保留旧文件并重建 MCP 配置") { confirmRebuild = true }
                    }
                }
            }

            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(statusIsError ? DS.StatusText.warning : DS.StatusText.success)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle("MCP 外部工具服务")
        .alert("重建 MCP 配置？", isPresented: $confirmRebuild) {
            Button("取消", role: .cancel) { }
            Button("保留旧文件并重建") {
                do {
                    try store.rebuildAfterKeyLoss()
                    statusIsError = false
                    statusMessage = String(localized: "已保留旧文件并创建空配置，请从加密备份恢复 MCP 连接。")
                } catch {
                    statusIsError = true
                    statusMessage = error.localizedDescription
                }
            }
        } message: {
            Text("旧文件会保留在本机。重建后将创建空配置，可从加密备份恢复连接。")
        }
        .sheet(isPresented: $showingNewServer) {
            MCPServerEditorSheet(server: nil) { config, token in
                try store.upsert(config, bearerToken: token)
            }
        }
        .sheet(item: $editingServer) { server in
            let initialToken = store.bearerToken(for: server.id)
            let tokenGeneration = store.editorTokenGeneration(for: server.id)
            MCPServerEditorSheet(server: server, initialToken: initialToken) { config, token in
                try store.upsert(config, bearerToken: token, expectedOriginal: server, expectedTokenGeneration: tokenGeneration)
            }
        }
    }

    private func refresh(_ server: MCPServerConfig) async {
        refreshingID = server.id
        statusMessage = nil
        defer { refreshingID = nil }
        do {
            let tools = try await store.refreshTools(for: server.id)
            statusIsError = false
            statusMessage = String(localized: "「\(server.name)」同步成功，发现 \(tools.count) 个工具。")
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }
}

private struct MCPServerRow: View {
    let server: MCPServerConfig
    let isRefreshing: Bool
    let onToggleEnabled: @MainActor @Sendable (Bool) -> Void
    let onEdit: () -> Void
    let onRefresh: () -> Void
    let onToggleTool: (String, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.name)
                        .font(.headline)
                    Text(server.endpointURL)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Toggle(isOn: Binding(get: { server.isEnabled }, set: onToggleEnabled)) {
                    Text(verbatim: server.name)
                }
                .labelsHidden()
            }

            HStack(spacing: 12) {
                Button(action: onRefresh) {
                    if isRefreshing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("发现工具中…")
                        }
                    } else {
                        Label("发现工具", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRefreshing)

                Button("编辑", action: onEdit)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Spacer()

                Text("已启用 \(server.discoveredTools.filter(\.isEnabled).count)/\(server.discoveredTools.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !server.discoveredTools.isEmpty {
                DisclosureGroup("工具列表（\(server.discoveredTools.count)）") {
                    ForEach(server.discoveredTools) { tool in
                        Toggle(isOn: Binding(
                            get: { tool.isEnabled },
                            set: { onToggleTool(tool.name, $0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: tool.name)
                                    .font(.caption.monospaced().weight(.medium))
                                Text(verbatim: tool.description)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 4)
    }
}

enum MCPEndpointEdit {
    static func token(afterChanging old: String, to next: String, current: String) -> String {
        old.trimmingCharacters(in: .whitespacesAndNewlines) == next.trimmingCharacters(in: .whitespacesAndNewlines)
            ? current : ""
    }
}

private struct MCPServerEditorSheet: View {
    let existing: MCPServerConfig?
    let onSave: (MCPServerConfig, String) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var endpointURL: String
    private var endpointBinding: Binding<String> {
        Binding(get: { endpointURL }, set: { next in
            bearerToken = MCPEndpointEdit.token(afterChanging: endpointURL, to: next, current: bearerToken)
            endpointURL = next
        })
    }

    @State private var bearerToken: String
    @State private var requireApproval: Bool
    @State private var customHeaders: [CustomHeader]
    @State private var newHeaderKey = ""
    @State private var newHeaderValue = ""
    @State private var errorText: String?

    private struct Template: Identifiable {
        let id: String
        let title: String
        let endpoint: String
    }

    private static let templates: [Template] = [
        Template(id: "context7", title: "Context7", endpoint: "https://mcp.context7.com/mcp"),
        Template(id: "github", title: "GitHub", endpoint: "https://api.githubcopilot.com/mcp/"),
        Template(id: "notion", title: "Notion", endpoint: "https://mcp.notion.com/mcp"),
        Template(id: "lan", title: String(localized: "局域网自建"), endpoint: "http://192.168.1.100:8080/mcp")
    ]

    init(
        server: MCPServerConfig?,
        initialToken: String = "",
        onSave: @escaping (MCPServerConfig, String) throws -> Void
    ) {
        self.existing = server
        self.onSave = onSave
        _name = State(initialValue: server?.name ?? "")
        _endpointURL = State(initialValue: server?.endpointURL ?? "")
        _bearerToken = State(initialValue: initialToken)
        _requireApproval = State(initialValue: server?.requireApprovalPerCall ?? true)
        _customHeaders = State(initialValue: server?.customHeaders ?? [])
    }

    var body: some View {
        NavigationStack {
            Form {
                if existing == nil {
                    Section("常用服务模板") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(Self.templates) { tpl in
                                    Button(tpl.title) {
                                        name = tpl.title
                                        endpointBinding.wrappedValue = tpl.endpoint
                                        errorText = nil
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .accessibilityIdentifier("mcp.preset.\(tpl.id)")
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("基本连接信息") {
                    TextField("名称（如 Notion / GitHub）", text: $name)
                        .accessibilityIdentifier("mcp.editor.name")
                    TextField("Streamable HTTP 地址（https://...）", text: endpointBinding)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("mcp.editor.endpoint")
                    SecureField("Bearer Token / API Key（可选）", text: $bearerToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    ForEach(customHeaders) { header in
                        HStack {
                            Text(verbatim: header.key)
                                .font(.caption.monospaced().weight(.semibold))
                            Spacer()
                            Text(verbatim: header.value)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .onDelete { offsets in
                        customHeaders.remove(atOffsets: offsets)
                    }

                    HStack(spacing: 8) {
                        TextField("Header 键（如 X-Workspace）", text: $newHeaderKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("值", text: $newHeaderValue)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button {
                            addCustomHeader()
                        } label: {
                            Image(systemName: "plus.circle.fill")
                        }
                        .disabled(newHeaderKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } header: {
                    Text("自定义请求头（可选）")
                } footer: {
                    Text("仅用于非敏感上下文请求头；凭据请填写在上方 Bearer Token 栏（安全存储于钥匙串）。")
                }

                Section {
                    Toggle("每次调用前请求人工确认", isOn: $requireApproval)
                } footer: {
                    Text("确认时可核对工具名、接收地址和实际发送的参数。长参数需展开并逐页查看。若选择信任此工具，本对话后续调用同一地址的同一工具时不再询问。", tableName: "MCPApproval")
                }

                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(DS.StatusText.error)
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加 MCP 服务" : "编辑 MCP 服务")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .accessibilityIdentifier("mcp.editor.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do {
                            var config = existing ?? MCPServerConfig(name: name, endpointURL: endpointURL)
                            config.name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "MCP" : name
                            config.endpointURL = endpointURL
                            config.requireApprovalPerCall = requireApproval
                            config.customHeaders = customHeaders
                            try onSave(config, bearerToken)
                            dismiss()
                        } catch {
                            errorText = error.localizedDescription
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("mcp.editor.save")
                }
            }
        }
    }

    private func addCustomHeader() {
        let key = newHeaderKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let val = newHeaderValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        if CustomHeader.looksSensitive(key) {
            errorText = String(localized: "敏感凭据请填写在上方 Bearer Token 栏，勿放入普通请求头。")
            return
        }
        customHeaders.removeAll { $0.key.caseInsensitiveCompare(key) == .orderedSame }
        customHeaders.append(CustomHeader(key: key, value: val, isSecret: false))
        newHeaderKey = ""
        newHeaderValue = ""
        errorText = nil
    }
}
