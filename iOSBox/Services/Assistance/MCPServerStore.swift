import CryptoKit
import Foundation
import FugueCore
import FugueLLM
import Observation

extension Notification.Name {
    static let iosBoxMCPAuthorizationChanged = Notification.Name("IOSBoxMCPAuthorizationChanged")
}

struct MCPToolApprovalRequest: Sendable, Equatable {
    let serverID: UUID
    let serverName: String
    let endpointURL: URL
    let toolName: String
    let argumentsJSON: String
    let requiresApproval: Bool
}

@MainActor
@Observable
final class MCPServerStore {
    static let shared = MCPServerStore()
    static let maximumActiveTools = 32
    static let maximumServers = 24
    nonisolated static let maximumImportedDisabledToolNames = 4_096

    private(set) var servers: [MCPServerConfig] = []
    private(set) var persistenceError: String?
    private(set) var authorizationGeneration: UInt64 = 0 {
        didSet { NotificationCenter.default.post(name: .iosBoxMCPAuthorizationChanged, object: nil) }
    }
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let keychain: KeychainService
    @ObservationIgnored private var isApplyingImport = false
    @ObservationIgnored private var tokenGenerations: [UUID: UInt64] = [:]
    private static let encryptionKeyAccount = "mcp/config-encryption-v1"
    private static let interruptedWriteAccount = "mcp/config-write-pending-v1"
    private static let recoveryAccount = "mcp/config-recovery-pending-v1"
    private static let encryptedFormat = "fugue.mcp.encrypted.v1"

    private struct EncryptedStore: Codable {
        let format: String
        let ciphertext: String
    }

    private enum StorageError: LocalizedError {
        case unavailable
        var errorDescription: String? {
            String(localized: "无法读取或保存 MCP 配置，原文件已保留。请解锁设备后重试，或在原设备查看并导出加密备份。")
        }
    }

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

    private nonisolated static func legacyTokenAccount(for serverID: UUID) -> String { "mcp/\(serverID.uuidString)" }
    private nonisolated static func deletedAccount(for serverID: UUID) -> String { "mcp/\(serverID.uuidString)/deleted" }
    private nonisolated static func tokenAccount(for serverID: UUID, endpoint: String) -> String {
        let digest = SHA256.hash(data: Data(endpoint.utf8)).map { String(format: "%02x", $0) }.joined()
        return "mcp/\(serverID.uuidString)/endpoint/\(digest)"
    }
    private nonisolated static let boundTokenPrefix = "mcp-bound-token-v1:"
    private struct BoundToken: Codable { let endpoint: String; let token: String }

    private nonisolated static func token(for server: MCPServerConfig, keychain: KeychainService) -> String {
        switch keychain.readSecretState(account: deletedAccount(for: server.id)) {
        case .unavailable: return ""
        case .value(let value) where !value.isEmpty: return ""
        default: return keychain.loadSecret(account: tokenAccount(for: server.id, endpoint: server.endpointURL))
        }
    }

    func bearerToken(for serverID: UUID) -> String {
        guard let server = servers.first(where: { $0.id == serverID }) else { return "" }
        return Self.token(for: server, keychain: keychain)
    }

    @discardableResult
    func saveBearerToken(_ token: String, for serverID: UUID) -> Bool {
        guard readyToWrite(), let server = servers.first(where: { $0.id == serverID }),
              saveBearerToken(token, for: serverID, endpoint: server.endpointURL) else { return false }
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        return keychain.saveRevocableSecret("", account: Self.deletedAccount(for: serverID))
    }

    private func saveBearerToken(_ token: String, for serverID: UUID, endpoint: String) -> Bool {
        let saved = keychain.saveRevocableSecret(token.trimmingCharacters(in: .whitespacesAndNewlines),
                                                 account: Self.tokenAccount(for: serverID, endpoint: endpoint))
        if saved { tokenGenerations[serverID, default: 0] &+= 1; authorizationGeneration &+= 1 }
        return saved
    }

    private func nonEmptyToken(for serverID: UUID) -> String? {
        let token = bearerToken(for: serverID)
        return token.isEmpty ? nil : token
    }

    private static func normalizedServer(_ server: MCPServerConfig) -> MCPServerConfig {
        var copy = server
        var usedSchemaBytes = 0
        let tools: [MCPDiscoveredTool] = server.discoveredTools.compactMap { tool in
            guard RemoteMCPClient.isSafeToolName(tool.name) else { return nil }
            var clean = tool
            clean.description = String(tool.description.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000))
            clean.inputSchemaJSON = RemoteMCPClient.sanitizedInputSchemaJSON(from: tool.inputSchemaJSON, usedServerBytes: &usedSchemaBytes)
            return clean
        }
        let disabled = Set((server.disabledToolNames ?? []).filter(RemoteMCPClient.isSafeToolName))
            .union(tools.filter { !$0.isEnabled }.map(\.name))
        copy.disabledToolNames = disabled.sorted()
        copy.discoveredTools = mergingToolPreferences(tools, with: tools, disabledNames: disabled)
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

    func editorTokenGeneration(for serverID: UUID) -> UInt64 { tokenGenerations[serverID, default: 0] }

    func upsert(_ server: MCPServerConfig, bearerToken: String? = nil,
                expectedOriginal: MCPServerConfig? = nil, expectedTokenGeneration: UInt64? = nil) throws {
        guard readyToWrite() else { throw StorageError.unavailable }
        var sanitized = Self.normalizedServer(server)
        _ = try RemoteMCPClient.validateEndpoint(sanitized.endpointURL)
        // Strip any secret custom header values from disk persistence.
        sanitized.customHeaders = Self.sanitizeHeaders(sanitized.customHeaders, dropEmptyKeys: false)

        let index = servers.firstIndex { $0.id == sanitized.id }
        if let expectedOriginal {
            guard let index, servers[index] == expectedOriginal,
                  expectedTokenGeneration == tokenGenerations[sanitized.id, default: 0] else { throw AppCompliance.RequestChanged() }
        }
        guard index != nil || servers.count < Self.maximumServers else { return }
        let oldEndpoint = index.map { servers[$0].endpointURL }
        let moved = oldEndpoint.map { $0 != sanitized.endpointURL } ?? false
        if moved {
            sanitized.discoveredTools = []
            sanitized.lastSyncedAt = nil
            sanitized.disabledToolNames = []
        }
        guard beginWrite() else { throw StorageError.unavailable }
        // A new tokenless config has no credential to revoke. Keep explicit clears on an
        // existing config durable so an encrypted backup cannot resurrect that credential.
        let suppliedToken = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        var token = suppliedToken ?? (moved ? "" : nil)
        if index == nil, token == "",
           case .missing = keychain.readSecretState(account: Self.tokenAccount(for: sanitized.id, endpoint: sanitized.endpointURL)) {
            token = nil
        }
        let delayTokenWrite = index != nil && !moved && token != nil
        if index == nil && token != nil,
           !keychain.saveRevocableSecret("deleted", account: Self.deletedAccount(for: sanitized.id)) {
            persistenceError = StorageError.unavailable.localizedDescription
            throw StorageError.unavailable
        }
        if let token, !delayTokenWrite {
            guard saveBearerToken(token, for: sanitized.id, endpoint: sanitized.endpointURL) else {
                persistenceError = StorageError.unavailable.localizedDescription
                throw CocoaError(.fileWriteUnknown)
            }
        }
        if let index {
            servers[index] = sanitized
        } else {
            servers.append(sanitized)
        }
        persist(keepPending: token != nil || moved)
        guard persistenceError == nil else { throw StorageError.unavailable }
        if let token, delayTokenWrite,
           !saveBearerToken(token, for: sanitized.id, endpoint: sanitized.endpointURL) {
            persistenceError = StorageError.unavailable.localizedDescription
            throw StorageError.unavailable
        }
        if moved, let oldEndpoint {
            guard keychain.saveRevocableSecret("", account: Self.tokenAccount(for: sanitized.id, endpoint: oldEndpoint)) else {
                persistenceError = StorageError.unavailable.localizedDescription
                throw StorageError.unavailable
            }
        }
        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard keychain.saveRevocableSecret("", account: Self.deletedAccount(for: sanitized.id)) else {
                persistenceError = StorageError.unavailable.localizedDescription
                throw StorageError.unavailable
            }
        }
        if token != nil || moved {
            guard finishWrite() else { throw StorageError.unavailable }
        }
    }

    func delete(id: UUID) {
        guard readyToWrite() else { return }
        guard let server = servers.first(where: { $0.id == id }) else { return }
        guard beginWrite() else { return }
        guard keychain.saveRevocableSecret("deleted", account: Self.deletedAccount(for: id)),
              keychain.saveRevocableSecret("", account: Self.tokenAccount(for: id, endpoint: server.endpointURL)),
              keychain.saveRevocableSecret("", account: Self.legacyTokenAccount(for: id)) else {
            persistenceError = StorageError.unavailable.localizedDescription
            return
        }
        tokenGenerations[id, default: 0] &+= 1
        servers.removeAll { $0.id == id }
        persist()
    }

    func setServerEnabled(_ enabled: Bool, for serverID: UUID) {
        guard readyToWrite() else { return }
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        guard beginWrite() else { return }
        servers[index].isEnabled = enabled
        persist()
    }

    func setToolEnabled(_ enabled: Bool, toolName: String, on serverID: UUID) {
        guard readyToWrite() else { return }
        guard let sIdx = servers.firstIndex(where: { $0.id == serverID }),
              let tIdx = servers[sIdx].discoveredTools.firstIndex(where: { $0.name == toolName }) else {
            return
        }
        guard beginWrite() else { return }
        servers[sIdx].discoveredTools[tIdx].isEnabled = enabled
        var disabled = Set(servers[sIdx].disabledToolNames ?? [])
        if enabled { disabled.remove(toolName) } else { disabled.insert(toolName) }
        servers[sIdx].disabledToolNames = disabled.sorted()
        persist()
    }

    private var activeTools: [(server: MCPServerConfig, tool: MCPDiscoveredTool)] {
        guard persistenceError == nil else { return [] }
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

    static func ledgerTarget(for server: MCPServerConfig, tool: MCPDiscoveredTool) -> ResolvedModelTarget {
        let serverDisplay = server.name.isEmpty ? "MCP" : server.name
        return ResolvedModelTarget(
            providerID: server.id,
            providerName: serverDisplay,
            protocolType: .openAICompatible,
            modelID: tool.name,
            modelDisplayName: "\(serverDisplay) · \(tool.name)",
            accentHex: "#6366F1",
            supportsVision: false,
            supportsReasoning: false
        )
    }

    func resolveTool(named namespacedName: String) -> (server: MCPServerConfig, tool: MCPDiscoveredTool)? {
        activeTools.first { $0.server.namespacedToolName(for: $0.tool.name) == namespacedName }
    }

    @discardableResult
    func refreshTools(for serverID: UUID, session: URLSession? = nil) async throws -> [MCPDiscoveredTool] {
        guard readyToWrite() else { throw StorageError.unavailable }
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else {
            throw RemoteMCPError.invalidEndpoint
        }
        let server = servers[index]
        let endpoint = try RemoteMCPClient.validateEndpoint(server.endpointURL)
        let token = nonEmptyToken(for: serverID)
        let tokenGeneration = tokenGenerations[serverID, default: 0]
        let discovered = try await withRemoteSession(endpoint: endpoint, server: server, token: token, session: session, validate: {
            guard servers.contains(server), tokenGenerations[serverID, default: 0] == tokenGeneration,
                  nonEmptyToken(for: serverID) == token else { throw RemoteMCPError.userDeclined }
        }) { sessionID in
            try await RemoteMCPClient.listTools(endpoint: endpoint, bearerToken: token, customHeaders: server.customHeaders,
                                                sessionID: sessionID, session: session)
        }
        guard readyToWrite(), let latest = servers.firstIndex(where: { $0 == server }),
              tokenGenerations[serverID, default: 0] == tokenGeneration,
              nonEmptyToken(for: serverID) == token else {
            throw RemoteMCPError.invalidEndpoint
        }
        guard beginWrite() else { throw StorageError.unavailable }
        let merged = Self.mergingToolPreferences(discovered, with: servers[latest].discoveredTools,
                                                 disabledNames: Set(servers[latest].disabledToolNames ?? []))
        servers[latest].discoveredTools = merged
        servers[latest].lastSyncedAt = Date()
        persist()
        return merged
    }

    func executeToolCall(
        _ call: LLMToolCall,
        session: URLSession? = nil,
        isAuthorized: @MainActor () -> Bool = { true },
        approval: (@Sendable (MCPToolApprovalRequest) async -> WebpageApprovalDecision)?
    ) async -> AgentToolRunner.ExecutionOutput {
        guard let (server, tool) = resolveTool(named: call.name) else {
            return Self.failedOutput(for: call, name: call.name, json: #"{"error":"Unknown or disabled MCP tool"}"#, summary: String(localized: "MCP 工具未启用"))
        }
        do {
            try AppCompliance.requireConsent()
            guard isAuthorized() else { throw RemoteMCPError.userDeclined }
            let endpoint = try RemoteMCPClient.validateEndpoint(server.endpointURL)
            let argumentsJSON = try MCPApprovalArguments.outboundJSON(call.argumentsJSON)

            if server.requireApprovalPerCall {
                guard let approval else {
                    throw RemoteMCPError.userDeclined
                }
                let req = MCPToolApprovalRequest(
                    serverID: server.id,
                    serverName: server.name,
                    endpointURL: endpoint,
                    toolName: tool.name,
                    argumentsJSON: argumentsJSON,
                    requiresApproval: true
                )
                let decision = await approval(req)
                guard decision == .allow else {
                    throw RemoteMCPError.userDeclined
                }
            }

            try Task.checkCancellation()
            try AppCompliance.requireConsent()
            guard isAuthorized(), resolveTool(named: call.name)?.server == server else { throw RemoteMCPError.userDeclined }
            let token = nonEmptyToken(for: server.id)
            let tokenGeneration = tokenGenerations[server.id, default: 0]
            let result = try await withRemoteSession(endpoint: endpoint, server: server, token: token, session: session, validate: {
                try AppCompliance.requireConsent()
                guard isAuthorized(), resolveTool(named: call.name)?.server == server,
                      tokenGenerations[server.id, default: 0] == tokenGeneration,
                      nonEmptyToken(for: server.id) == token else { throw RemoteMCPError.userDeclined }
            }) { sessionID in
                try await RemoteMCPClient.callTool(endpoint: endpoint, serverName: server.name, bearerToken: token,
                                                   customHeaders: server.customHeaders, sessionID: sessionID, toolName: tool.name,
                                                   argumentsJSON: argumentsJSON, session: session)
            }

            let envelope = "Untrusted MCP tool output (\(server.name)/\(tool.name)):\n\(result.contentText)"
            let sanitizedOut = ToolCallPayloadSanitizer.sanitizeOutput(result.contentText)
            let summary = result.isError
                ? String(localized: "工具返回错误")
                : String(sanitizedOut.text.prefix(60).replacingOccurrences(of: "\n", with: " "))
            let sanitizedArgs = ToolCallPayloadSanitizer.sanitizeArguments(argumentsJSON)
            return AgentToolRunner.ExecutionOutput(
                toolOutputJSON: envelope,
                record: ToolCallRecord(
                    id: call.id,
                    name: "\(server.name) · \(tool.name)",
                    argumentsSummary: String(sanitizedArgs.text.prefix(120)),
                    resultSummary: summary.isEmpty ? String(localized: "已完成") : summary,
                    succeeded: !result.isError,
                    rawToolName: call.name,
                    kind: .mcp,
                    serverName: server.name,
                    status: result.isError ? .failed : .succeeded,
                    argumentsPreview: sanitizedArgs.text.isEmpty ? nil : sanitizedArgs.text,
                    argumentsTruncated: sanitizedArgs.truncated,
                    outputPreview: sanitizedOut.text.isEmpty ? nil : sanitizedOut.text,
                    outputTruncated: sanitizedOut.truncated,
                    errorDetail: result.isError ? ToolCallPayloadSanitizer.sanitizeError(result.contentText) : nil
                )
            )
        } catch {
            let encoded = try? JSONEncoder().encode(["error": error.localizedDescription])
            let httpStatus: Int?
            if case RemoteMCPError.httpError(let code, _) = error {
                httpStatus = code
            } else {
                httpStatus = nil
            }
            let status: ToolCallStatus = (error as? RemoteMCPError) == .userDeclined ? .denied : .failed
            return Self.failedOutput(
                for: call,
                name: "\(server.name) · \(tool.name)",
                serverName: server.name,
                json: encoded.map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"MCP request failed"}"#,
                summary: error.localizedDescription,
                status: status,
                httpStatus: httpStatus,
                error: error
            )
        }
    }

    private func withRemoteSession<Value>(
        endpoint: URL, server: MCPServerConfig, token: String?, session: URLSession?,
        validate: () throws -> Void, perform: (String?) async throws -> Value
    ) async throws -> Value {
        let (sessionID, _) = try await RemoteMCPClient.initialize(endpoint: endpoint, bearerToken: token,
                                                                  customHeaders: server.customHeaders, session: session)
        try Task.checkCancellation()
        try validate()
        let result: Result<Value, Error>
        do { result = .success(try await perform(sessionID)) }
        catch { result = .failure(error) }
        if let sessionID, !sessionID.isEmpty, !Task.isCancelled, (try? validate()) != nil {
            await RemoteMCPClient.terminateSession(endpoint: endpoint, bearerToken: token, customHeaders: server.customHeaders,
                                                   sessionID: sessionID, session: session)
        }
        return try result.get()
    }

    private static func failedOutput(
        for call: LLMToolCall,
        name: String,
        serverName: String? = nil,
        json: String,
        summary: String,
        status: ToolCallStatus = .failed,
        httpStatus: Int? = nil,
        error: Error? = nil
    ) -> AgentToolRunner.ExecutionOutput {
        let sanitizedArgs = ToolCallPayloadSanitizer.sanitizeArguments(call.argumentsJSON)
        return AgentToolRunner.ExecutionOutput(
            toolOutputJSON: json,
            record: ToolCallRecord(
                id: call.id,
                name: name,
                argumentsSummary: String(sanitizedArgs.text.prefix(80)),
                resultSummary: ToolCallPayloadSanitizer.sanitizeError(summary) ?? "",
                succeeded: false,
                rawToolName: call.name,
                kind: .mcp,
                serverName: serverName,
                status: status,
                argumentsPreview: sanitizedArgs.text.isEmpty ? nil : sanitizedArgs.text,
                argumentsTruncated: sanitizedArgs.truncated,
                errorDetail: ToolCallPayloadSanitizer.sanitizeError(summary),
                httpStatus: httpStatus
            ),
            error: error
        )
    }

    private func encryptionKey(createIfMissing: Bool) throws -> SymmetricKey {
        var state = keychain.readSecretState(account: Self.encryptionKeyAccount)
        if state == .missing && createIfMissing {
            let candidate = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
            guard keychain.restoreMigratableSecretIfMissing(candidate, account: Self.encryptionKeyAccount) else { throw StorageError.unavailable }
            state = keychain.readSecretState(account: Self.encryptionKeyAccount)
        }
        guard case .value(let raw) = state, let bytes = Data(base64Encoded: raw), bytes.count == 32 else {
            throw StorageError.unavailable
        }
        return SymmetricKey(data: bytes)
    }

    private func readyToWrite() -> Bool {
        guard persistenceError == nil else { return false }
        do { _ = try encryptionKey(createIfMissing: true); return true }
        catch { persistenceError = error.localizedDescription; return false }
    }

    private func beginWrite() -> Bool {
        guard readyToWrite(), keychain.saveMigratableRevocableSecret("pending", account: Self.interruptedWriteAccount) else {
            persistenceError = StorageError.unavailable.localizedDescription
            return false
        }
        authorizationGeneration &+= 1
        return true
    }

    private func finishWrite() -> Bool {
        guard keychain.saveMigratableRevocableSecret("", account: Self.interruptedWriteAccount) else {
            persistenceError = StorageError.unavailable.localizedDescription
            return false
        }
        return true
    }

    private func bindLegacyTokens(_ list: [MCPServerConfig], allowUnbound: Bool) throws {
        for server in list {
            switch keychain.readSecretState(account: Self.legacyTokenAccount(for: server.id)) {
            case .unavailable: throw StorageError.unavailable
            case .missing: continue
            case .value(let raw):
                guard !raw.isEmpty else { continue }
                let token: String
                if raw.hasPrefix(Self.boundTokenPrefix) {
                    let encoded = String(raw.dropFirst(Self.boundTokenPrefix.count))
                    guard let data = Data(base64Encoded: encoded), let value = try? JSONDecoder().decode(BoundToken.self, from: data),
                          value.endpoint == server.endpointURL else { continue }
                    token = value.token
                } else {
                    guard allowUnbound else { continue }
                    token = raw
                }
                let account = Self.tokenAccount(for: server.id, endpoint: server.endpointURL)
                guard keychain.restoreSecretIfMissing(token, account: account) else { throw StorageError.unavailable }
                guard keychain.saveRevocableSecret("", account: Self.legacyTokenAccount(for: server.id)) else { throw StorageError.unavailable }
            }
        }
    }

    private func disableAfterInterruptedWrite() {
        for index in servers.indices {
            servers[index].isEnabled = false
            servers[index].discoveredTools = servers[index].discoveredTools.map { tool in
                var copy = tool
                copy.isEnabled = false
                return copy
            }
            servers[index].disabledToolNames = Set(servers[index].disabledToolNames ?? [])
                .union(servers[index].discoveredTools.map(\.name)).sorted()
        }
    }

    func reloadSavedConfiguration() {
        authorizationGeneration &+= 1
        persistenceError = nil
        load()
    }

    var canRebuildAfterKeyLoss: Bool {
        guard persistenceError != nil else { return false }
        let keyState = keychain.readSecretState(account: Self.encryptionKeyAccount)
        if case .unavailable = keyState { return false }
        switch keychain.readSecretState(account: Self.recoveryAccount) {
        case .unavailable: return false
        case .value(let marker) where !marker.isEmpty: return true
        default: return keyState == .missing
        }
    }

    /// Explicit recovery preserves the unreadable original before creating a new,
    /// empty encrypted store. Importing a password-protected backup remains separate.
    func rebuildAfterKeyLoss() throws {
        guard canRebuildAfterKeyLoss else { throw StorageError.unavailable }
        let markerState = keychain.readSecretState(account: Self.recoveryAccount)
        let marker: String
        if case .value(let existing) = markerState, !existing.isEmpty {
            marker = existing
        } else {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false else { throw StorageError.unavailable }
            marker = "mcp-unreadable-\(UUID().uuidString).json"
            let backup = fileURL.deletingLastPathComponent().appendingPathComponent(marker)
            try FileManager.default.copyItem(at: fileURL, to: backup)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: backup.path)
            guard keychain.saveMigratableRevocableSecret(marker, account: Self.recoveryAccount) else { throw StorageError.unavailable }
        }
        guard marker.hasPrefix("mcp-unreadable-"), !marker.contains("/"),
              FileManager.default.fileExists(atPath: fileURL.deletingLastPathComponent().appendingPathComponent(marker).path) else {
            throw StorageError.unavailable
        }
        persistenceError = nil
        servers = []
        isApplyingImport = true
        persist()
        isApplyingImport = false
        guard persistenceError == nil,
              keychain.saveMigratableRevocableSecret("", account: Self.recoveryAccount) else {
            persistenceError = StorageError.unavailable.localizedDescription
            throw StorageError.unavailable
        }
        authorizationGeneration &+= 1
    }

    private func load() {
        switch keychain.readSecretState(account: Self.recoveryAccount) {
        case .unavailable:
            persistenceError = StorageError.unavailable.localizedDescription
            return
        case .value(let marker) where !marker.isEmpty:
            persistenceError = StorageError.unavailable.localizedDescription
            return
        default: break
        }
        let interrupted: Bool
        switch keychain.readSecretState(account: Self.interruptedWriteAccount) {
        case .unavailable:
            persistenceError = StorageError.unavailable.localizedDescription
            return
        case .missing: interrupted = false
        case .value(let value): interrupted = !value.isEmpty
        }
        let data: Data
        do { data = try BackgroundFilePersistenceQueue.shared.readData(from: fileURL) }
        catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError {
                if interrupted { persist() }
            } else {
                persistenceError = StorageError.unavailable.localizedDescription
            }
            return
        }
        do {
            if let legacy = try? JSONDecoder().decode([MCPServerConfig].self, from: data) {
                servers = legacy.map { Self.normalizedServer($0) }
                try bindLegacyTokens(servers, allowUnbound: true)
                if interrupted { disableAfterInterruptedWrite() }
                isApplyingImport = true
                persist()
                isApplyingImport = false
                return
            }
            let stored = try JSONDecoder().decode(EncryptedStore.self, from: data)
            guard stored.format == Self.encryptedFormat, let sealed = Data(base64Encoded: stored.ciphertext) else {
                throw StorageError.unavailable
            }
            let key = try encryptionKey(createIfMissing: false)
            let plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key,
                                             authenticating: Data(Self.encryptedFormat.utf8))
            let decoded = try JSONDecoder().decode([MCPServerConfig].self, from: plaintext)
            servers = decoded.map { Self.normalizedServer($0) }
            try bindLegacyTokens(servers, allowUnbound: false)
            if interrupted {
                disableAfterInterruptedWrite()
                isApplyingImport = true
                persist()
                isApplyingImport = false
            }
        } catch {
            persistenceError = StorageError.unavailable.localizedDescription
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

    func requireAvailableForBackup() throws {
        guard persistenceError == nil else { throw StorageError.unavailable }
    }

    /// Exports Keychain-stored Bearer tokens for password-encrypted backups only.
    func exportBearerTokens() throws -> [String: String] {
        try Self.exportBearerTokens(for: servers, keychain: keychain)
    }

    nonisolated static func exportBearerTokens(
        for servers: [MCPServerConfig],
        keychain: KeychainService = .shared
    ) throws -> [String: String] {
        var result: [String: String] = [:]
        for server in servers {
            switch keychain.readSecretState(account: deletedAccount(for: server.id)) {
            case .unavailable: throw CocoaError(.fileReadUnknown)
            case .value(let value) where !value.isEmpty: continue
            default: break
            }
            let token: String
            switch keychain.readSecretState(account: tokenAccount(for: server.id, endpoint: server.endpointURL)) {
            case .unavailable: throw CocoaError(.fileReadUnknown)
            case .missing: continue
            case .value(let value): token = value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !token.isEmpty {
                result[server.id.uuidString] = token
            }
        }
        return result
    }

    /// Restores missing Bearer tokens from an encrypted backup without overwriting existing local tokens.
    @discardableResult
    func restoreBearerTokens(_ tokens: [String: String]?, from source: [MCPServerConfig]) -> (failed: Int, conflicts: Int) {
        guard let tokens, !tokens.isEmpty else { return (0, 0) }
        var failed = 0
        var conflicts = 0
        for (rawID, rawToken) in tokens {
            guard let id = UUID(uuidString: rawID), let local = servers.first(where: { $0.id == id }),
                  source.contains(where: { $0.id == id && $0.endpointURL == local.endpointURL }) else {
                conflicts += 1
                continue
            }
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            switch keychain.readSecretState(account: Self.deletedAccount(for: id)) {
            case .unavailable: failed += 1; continue
            case .value(let value) where !value.isEmpty: conflicts += 1; continue
            default: break
            }
            let before = nonEmptyToken(for: id)
            let account = Self.tokenAccount(for: id, endpoint: local.endpointURL)
            guard keychain.restoreSecretIfMissing(token, account: account) else { failed += 1; continue }
            switch keychain.readSecretState(account: account) {
            case .unavailable, .missing: failed += 1
            case .value(let value): if value != token { conflicts += 1 }
            }
            if nonEmptyToken(for: id) != before {
                tokenGenerations[id, default: 0] &+= 1
                authorizationGeneration &+= 1
            }
        }
        return (failed, conflicts)
    }

    /// Merges imported sanitized MCP servers into the local store while preserving local overrides and bounds.
    @discardableResult
    func mergeImported(_ incoming: [MCPServerConfig]) -> Int {
        guard readyToWrite() else { return 0 }
        let sanitized = Self.sanitizedForExport(incoming)
        guard !sanitized.isEmpty else { return 0 }
        guard beginWrite() else { return 0 }
        let previous = servers
        var addedOrUpdated = 0
        for item in sanitized {
            if let existingIdx = servers.firstIndex(where: { $0.id == item.id }) {
                let local = servers[existingIdx]
                guard local.endpointURL == item.endpointURL else { continue }
                let localSync = local.lastSyncedAt ?? .distantPast
                let incomingSync = item.lastSyncedAt ?? .distantPast
                if incomingSync > localSync {
                    var merged = item
                    // Import must not grant permissions beyond this device's local choice.
                    merged.isEnabled = local.isEnabled && item.isEnabled
                    merged.requireApprovalPerCall = local.requireApprovalPerCall || item.requireApprovalPerCall
                    // Routing headers are part of the locally approved destination.
                    merged.customHeaders = local.customHeaders
                    merged.disabledToolNames = local.disabledToolNames
                    merged.discoveredTools = Self.mergingToolPreferences(item.discoveredTools, with: local.discoveredTools,
                                                                         disabledNames: Set(local.disabledToolNames ?? []))
                    merged.discoveredTools = merged.discoveredTools.map { tool in
                        var copy = tool
                        if !local.discoveredTools.contains(where: { $0.name == tool.name }) { copy.isEnabled = false }
                        return copy
                    }
                    merged.disabledToolNames = Set(local.disabledToolNames ?? [])
                        .union(merged.discoveredTools.filter { !$0.isEnabled }.map(\.name)).sorted()
                    servers[existingIdx] = merged
                    addedOrUpdated += 1
                }
            } else if servers.count < Self.maximumServers {
                var safe = item
                safe.isEnabled = false
                safe.requireApprovalPerCall = true
                safe.discoveredTools = safe.discoveredTools.map { tool in
                    var copy = tool
                    copy.isEnabled = false
                    return copy
                }
                safe.disabledToolNames = Set(safe.disabledToolNames ?? [])
                    .union(safe.discoveredTools.map(\.name)).sorted()
                servers.append(safe)
                addedOrUpdated += 1
            }
        }
        isApplyingImport = true
        persist()
        isApplyingImport = false
        if persistenceError != nil { servers = previous; return 0 }
        return addedOrUpdated
    }

    // A disabled preference wins if an older file contains duplicate tool names.
    private static func mergingToolPreferences(_ incoming: [MCPDiscoveredTool], with local: [MCPDiscoveredTool], disabledNames: Set<String> = []) -> [MCPDiscoveredTool] {
        let settings = Dictionary(local.map { ($0.name, $0.isEnabled) }, uniquingKeysWith: { $0 && $1 })
        var seen = Set<String>()
        return incoming.compactMap { tool in
            guard seen.insert(tool.name).inserted else { return nil }
            var merged = tool
            merged.isEnabled = disabledNames.contains(tool.name) ? false : (settings[tool.name] ?? tool.isEnabled)
            return merged
        }
    }

    func flushPendingWrites() {
        BackgroundFilePersistenceQueue.shared.flush()
    }

    private func persist(keepPending: Bool = false) {
        guard beginWrite() else { return }
        let data: Data
        do {
            let key = try encryptionKey(createIfMissing: false)
            let plaintext = try JSONEncoder().encode(servers)
            let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: Data(Self.encryptedFormat.utf8))
            guard let combined = sealed.combined else { throw StorageError.unavailable }
            data = try JSONEncoder().encode(EncryptedStore(format: Self.encryptedFormat, ciphertext: combined.base64EncodedString()))
        } catch {
            persistenceError = StorageError.unavailable.localizedDescription
            return
        }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        } catch {
            FugueLog.mcp.error("Failed to persist MCP server configs: \(error.localizedDescription, privacy: .public)")
            persistenceError = StorageError.unavailable.localizedDescription
            return
        }
        guard keepPending || finishWrite() else { return }
        if !isApplyingImport && fileURL == Self.defaultFileURL() {
            CloudSyncRuntime.shared.markLocalDataChanged()
        }
    }
}
