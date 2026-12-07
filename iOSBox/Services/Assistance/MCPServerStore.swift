import Foundation
import FugueCore
import FugueLLM
import Observation

struct MCPToolApprovalRequest: Sendable, Equatable {
    let serverID: UUID
    let serverName: String
    let endpointURL: URL
    let toolName: String
    let argumentsPreview: String
    let requiresApproval: Bool
}

@MainActor
@Observable
final class MCPServerStore {
    static let shared = MCPServerStore()
    static let maximumActiveTools = 32
    static let maximumServers = 24

    private(set) var servers: [MCPServerConfig] = []
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let keychain: KeychainService
    @ObservationIgnored private var isApplyingImport = false

    init(
        fileURL: URL = MCPServerStore.defaultFileURL(),
        keychain: KeychainService = .shared
    ) {
        self.fileURL = fileURL
        self.keychain = keychain
        load()
    }

    nonisolated static func defaultFileURL() -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("Fugue", isDirectory: true)
            .appendingPathComponent("mcp-servers.json")
    }

    nonisolated static func isMCPToolName(_ name: String) -> Bool {
        name.hasPrefix("mcp__")
    }

    private nonisolated static func tokenAccount(for serverID: UUID) -> String { "mcp/\(serverID.uuidString)" }
    func bearerToken(for serverID: UUID) -> String { keychain.loadSecret(account: Self.tokenAccount(for: serverID)) }

    @discardableResult
    func saveBearerToken(_ token: String, for serverID: UUID) -> Bool {
        keychain.saveRevocableSecret(token.trimmingCharacters(in: .whitespacesAndNewlines), account: Self.tokenAccount(for: serverID))
    }

    private func nonEmptyToken(for serverID: UUID) -> String? {
        let token = bearerToken(for: serverID)
        return token.isEmpty ? nil : token
    }

    private static func normalizedServer(_ server: MCPServerConfig) -> MCPServerConfig {
        var copy = server
        copy.discoveredTools = mergingToolPreferences(server.discoveredTools, with: server.discoveredTools)
        copy.name = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.endpointURL = server.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    private static func sanitizeHeaders(_ headers: [CustomHeader], dropEmptyKeys: Bool) -> [CustomHeader] {
        headers.compactMap { header in
            var copy = header
            if dropEmptyKeys {
                let key = header.key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { return nil }
                copy.key = key
            }
            if copy.isSecret || CustomHeader.looksSensitive(copy.key) { copy.isSecret = true; copy.value = "" }
            return copy
        }
    }

    func upsert(_ server: MCPServerConfig, bearerToken: String? = nil) throws {
        var sanitized = Self.normalizedServer(server)
        _ = try RemoteMCPClient.validateEndpoint(sanitized.endpointURL)
        // Strip any secret custom header values from disk persistence.
        sanitized.customHeaders = Self.sanitizeHeaders(sanitized.customHeaders, dropEmptyKeys: false)

        let index = servers.firstIndex { $0.id == sanitized.id }
        guard index != nil || servers.count < Self.maximumServers else { return }
        let moved = index.map { servers[$0].endpointURL != sanitized.endpointURL } ?? false
        if moved {
            sanitized.discoveredTools = []
            sanitized.lastSyncedAt = nil
        }
        if let token = bearerToken ?? (moved ? "" : nil) {
            guard saveBearerToken(token, for: sanitized.id) else { throw CocoaError(.fileWriteUnknown) }
        }
        if let index {
            servers[index] = sanitized
        } else {
            servers.append(sanitized)
        }
        persist()
    }

    func delete(id: UUID) {
        servers.removeAll { $0.id == id }
        keychain.deleteSecret(account: Self.tokenAccount(for: id))
        persist()
    }

    func setServerEnabled(_ enabled: Bool, for serverID: UUID) {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        servers[index].isEnabled = enabled
        persist()
    }

    func setToolEnabled(_ enabled: Bool, toolName: String, on serverID: UUID) {
        guard let sIdx = servers.firstIndex(where: { $0.id == serverID }),
              let tIdx = servers[sIdx].discoveredTools.firstIndex(where: { $0.name == toolName }) else {
            return
        }
        servers[sIdx].discoveredTools[tIdx].isEnabled = enabled
        persist()
    }

    private var activeTools: [(server: MCPServerConfig, tool: MCPDiscoveredTool)] {
        var active: [(MCPServerConfig, MCPDiscoveredTool)] = []
        for server in servers where server.isEnabled {
            guard (try? RemoteMCPClient.validateEndpoint(server.endpointURL)) != nil else { continue }
            for tool in server.discoveredTools where tool.isEnabled {
                active.append((server, tool))
                if active.count == Self.maximumActiveTools { return active }
            }
        }
        return active
    }

    func activeToolDefinitions() -> [LLMToolDefinition] {
        activeTools.map { server, tool in
            LLMToolDefinition(
                name: server.namespacedToolName(for: tool.name),
                description: String("[\(server.name)] \(tool.description)".prefix(1_024)),
                parametersSchemaJSON: tool.inputSchemaJSON
            )
        }
    }

    func resolveTool(named namespacedName: String) -> (server: MCPServerConfig, tool: MCPDiscoveredTool)? {
        activeTools.first { $0.server.namespacedToolName(for: $0.tool.name) == namespacedName }
    }

    @discardableResult
    func refreshTools(for serverID: UUID, session: URLSession? = nil) async throws -> [MCPDiscoveredTool] {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else {
            throw RemoteMCPError.invalidEndpoint
        }
        let server = servers[index]
        let endpoint = try RemoteMCPClient.validateEndpoint(server.endpointURL)
        let token = nonEmptyToken(for: serverID)
        let (sessionID, _) = try await RemoteMCPClient.initialize(
            endpoint: endpoint,
            bearerToken: token,
            customHeaders: server.customHeaders,
            session: session
        )
        let discovered = try await RemoteMCPClient.listTools(
            endpoint: endpoint,
            bearerToken: token,
            customHeaders: server.customHeaders,
            sessionID: sessionID,
            session: session
        )
        guard let latest = servers.firstIndex(where: { $0.id == serverID && $0.endpointURL == server.endpointURL }) else {
            throw RemoteMCPError.invalidEndpoint
        }
        let merged = Self.mergingToolPreferences(discovered, with: servers[latest].discoveredTools)
        servers[latest].discoveredTools = merged
        servers[latest].lastSyncedAt = Date()
        persist()
        return merged
    }

    func executeToolCall(
        _ call: LLMToolCall,
        approval: (@Sendable (MCPToolApprovalRequest) async -> WebpageApprovalDecision)?,
        session: URLSession? = nil
    ) async -> AgentToolRunner.ExecutionOutput {
        guard let (server, tool) = resolveTool(named: call.name) else {
            return Self.failedOutput(for: call, name: call.name, json: #"{"error":"Unknown or disabled MCP tool"}"#, summary: String(localized: "MCP 工具未启用"))
        }
        do {
            try AppCompliance.requireConsent()
            let endpoint = try RemoteMCPClient.validateEndpoint(server.endpointURL)
            let args = call.argumentsDictionary
            let preview = Self.formattedArgumentsPreview(args, raw: call.argumentsJSON)

            if server.requireApprovalPerCall {
                guard let approval else {
                    throw RemoteMCPError.userDeclined
                }
                let req = MCPToolApprovalRequest(
                    serverID: server.id,
                    serverName: server.name,
                    endpointURL: endpoint,
                    toolName: tool.name,
                    argumentsPreview: preview,
                    requiresApproval: true
                )
                let decision = await approval(req)
                guard decision == .allow else {
                    throw RemoteMCPError.userDeclined
                }
            }

            guard resolveTool(named: call.name)?.server == server else { throw RemoteMCPError.userDeclined }
            let token = nonEmptyToken(for: server.id)
            let (sessionID, _) = try await RemoteMCPClient.initialize(
                endpoint: endpoint,
                bearerToken: token,
                customHeaders: server.customHeaders,
                session: session
            )
            try AppCompliance.requireConsent()
            guard resolveTool(named: call.name)?.server == server else { throw RemoteMCPError.userDeclined }
            let result = try await RemoteMCPClient.callTool(
                endpoint: endpoint,
                serverName: server.name,
                bearerToken: token,
                customHeaders: server.customHeaders,
                sessionID: sessionID,
                toolName: tool.name,
                argumentsJSON: call.argumentsJSON,
                session: session
            )

            let envelope = "Untrusted MCP tool output (\(server.name)/\(tool.name)):\n\(result.contentText)"
            let summary = result.isError
                ? String(localized: "工具返回错误")
                : String(result.contentText.prefix(60).replacingOccurrences(of: "\n", with: " "))
            return AgentToolRunner.ExecutionOutput(
                toolOutputJSON: envelope,
                record: ToolCallRecord(
                    id: call.id,
                    name: "\(server.name) · \(tool.name)",
                    argumentsSummary: String(preview.prefix(120)),
                    resultSummary: summary.isEmpty ? String(localized: "已完成") : summary,
                    succeeded: !result.isError
                )
            )
        } catch {
            let encoded = try? JSONEncoder().encode(["error": error.localizedDescription])
            return Self.failedOutput(
                for: call,
                name: "\(server.name) · \(tool.name)",
                json: encoded.map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"MCP request failed"}"#,
                summary: error.localizedDescription,
                error: error
            )
        }
    }

    private static func failedOutput(for call: LLMToolCall, name: String, json: String, summary: String, error: Error? = nil) -> AgentToolRunner.ExecutionOutput {
        AgentToolRunner.ExecutionOutput(
            toolOutputJSON: json,
            record: ToolCallRecord(id: call.id, name: name, argumentsSummary: String(call.argumentsJSON.prefix(80)), resultSummary: summary, succeeded: false),
            error: error
        )
    }

    private static func formattedArgumentsPreview(_ dict: [String: Any], raw: String) -> String {
        if !dict.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .prettyPrinted]),
           let str = String(data: data, encoding: .utf8) {
            return String(str.prefix(600))
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "{}" : String(trimmed.prefix(600))
    }

    private func load() {
        guard let data = try? BackgroundFilePersistenceQueue.shared.readData(from: fileURL),
              let decoded = try? JSONDecoder().decode([MCPServerConfig].self, from: data) else {
            return
        }
        servers = decoded.map { server in
            var copy = server
            copy.discoveredTools = Self.mergingToolPreferences(server.discoveredTools, with: server.discoveredTools)
            return copy
        }
    }

    /// Returns sanitized server configurations safe for backup export (all secret header values stripped, no tokens).
    static func sanitizedForExport(_ list: [MCPServerConfig]) -> [MCPServerConfig] {
        list.compactMap { server in
            var copy = normalizedServer(server)
            guard !copy.endpointURL.isEmpty,
                  (try? RemoteMCPClient.validateEndpoint(copy.endpointURL)) != nil else {
                return nil
            }
            copy.customHeaders = sanitizeHeaders(server.customHeaders, dropEmptyKeys: true)
            return copy
        }
    }

    func exportSanitizedServers() -> [MCPServerConfig] {
        Self.sanitizedForExport(servers)
    }

    /// Exports Keychain-stored Bearer tokens for password-encrypted backups only.
    func exportBearerTokens() -> [String: String] {
        Self.exportBearerTokens(for: servers, keychain: keychain)
    }

    nonisolated static func exportBearerTokens(
        for servers: [MCPServerConfig],
        keychain: KeychainService = .shared
    ) -> [String: String] {
        var result: [String: String] = [:]
        for server in servers {
            let token = keychain.loadSecret(account: tokenAccount(for: server.id))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                result[server.id.uuidString] = token
            }
        }
        return result
    }

    /// Restores missing Bearer tokens from an encrypted backup without overwriting existing local tokens.
    func restoreBearerTokens(_ tokens: [String: String]?, from source: [MCPServerConfig]) {
        guard let tokens, !tokens.isEmpty else { return }
        for (rawID, rawToken) in tokens {
            guard let id = UUID(uuidString: rawID), let local = servers.first(where: { $0.id == id }),
                  source.contains(where: { $0.id == id && $0.endpointURL == local.endpointURL }) else { continue }
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            _ = keychain.restoreSecretIfMissing(token, account: Self.tokenAccount(for: id))
        }
    }

    /// Merges imported sanitized MCP servers into the local store while preserving local overrides and bounds.
    @discardableResult
    func mergeImported(_ incoming: [MCPServerConfig]) -> Int {
        let sanitized = Self.sanitizedForExport(incoming)
        guard !sanitized.isEmpty else { return 0 }
        var addedOrUpdated = 0
        for item in sanitized {
            if let existingIdx = servers.firstIndex(where: { $0.id == item.id }) {
                let local = servers[existingIdx]
                guard local.endpointURL == item.endpointURL else { continue }
                let localSync = local.lastSyncedAt ?? .distantPast
                let incomingSync = item.lastSyncedAt ?? .distantPast
                if incomingSync > localSync {
                    var merged = item
                    merged.discoveredTools = Self.mergingToolPreferences(item.discoveredTools, with: local.discoveredTools)
                    servers[existingIdx] = merged
                    addedOrUpdated += 1
                }
            } else if servers.count < Self.maximumServers {
                servers.append(item)
                addedOrUpdated += 1
            }
        }
        if addedOrUpdated > 0 {
            isApplyingImport = true
            persist()
            isApplyingImport = false
        }
        return addedOrUpdated
    }

    // A disabled preference wins if an older file contains duplicate tool names.
    private static func mergingToolPreferences(_ incoming: [MCPDiscoveredTool], with local: [MCPDiscoveredTool]) -> [MCPDiscoveredTool] {
        let settings = Dictionary(local.map { ($0.name, $0.isEnabled) }, uniquingKeysWith: { $0 && $1 })
        var seen = Set<String>()
        return incoming.compactMap { tool in
            guard seen.insert(tool.name).inserted else { return nil }
            var merged = tool
            merged.isEnabled = settings[tool.name] ?? tool.isEnabled
            return merged
        }
    }

    func flushPendingWrites() {
        BackgroundFilePersistenceQueue.shared.flush()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(servers) else { return }
        BackgroundFilePersistenceQueue.shared.enqueueWrite(
            data,
            to: fileURL,
            options: [.atomic, .completeFileProtection],
            onError: { error in
                FugueLog.mcp.error("Failed to persist MCP server configs: \(error.localizedDescription, privacy: .public)")
            }
        )
        if !isApplyingImport && fileURL == Self.defaultFileURL() {
            CloudSyncRuntime.shared.markLocalDataChanged()
        }
    }
}
