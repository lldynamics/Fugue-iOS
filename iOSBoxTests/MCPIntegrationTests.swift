import Foundation
import FugueCore
import FugueLLM
import FuguePersistence
import Testing
import os
@testable import iOSBox

@Suite("Remote MCP Store & Approval Gate Integration", .serialized)
@MainActor
struct MCPIntegrationTests {
    @Test("MCPServerStore persists config without writing Bearer tokens or secret headers to disk")
    func storeIsolatesSecretsInKeychain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-store-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("mcp-servers.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MCPServerStore(fileURL: file)
        let tool = MCPDiscoveredTool(
            name: "search_notes",
            description: "Search notes in workspace",
            inputSchemaJSON: #"{"type":"object","properties":{"q":{"type":"string"}},"required":["q"]}"#
        )
        let server = MCPServerConfig(
            name: "Notes",
            endpointURL: "https://mcp.notes.example/v1",
            isEnabled: true,
            requireApprovalPerCall: true,
            customHeaders: [CustomHeader(key: "X-API-Key", value: "leaked-secret", isSecret: true)],
            discoveredTools: [tool]
        )
        defer {
            store.delete(id: server.id)
            store.flushPendingWrites()
        }

        try store.upsert(server, bearerToken: "mcp-secret-bearer-token")
        store.flushPendingWrites()

        let rawJSON = try String(contentsOf: file, encoding: .utf8)
        #expect(!rawJSON.contains("mcp-secret-bearer-token"))
        #expect(!rawJSON.contains("leaked-secret"))
        #expect(store.bearerToken(for: server.id) == "mcp-secret-bearer-token")

        let defs = AgentToolRunner.definitions(
            hasTavilyKey: false,
            hasKnowledgeBase: false,
            mcpTools: store.activeToolDefinitions()
        )
        let namespaced = server.namespacedToolName(for: "search_notes")
        #expect(defs.contains { $0.name == namespaced })
        var moved = server
        moved.endpointURL = "https://new.notes.example/v1"
        try store.upsert(moved)
        #expect(store.resolveTool(named: namespaced) == nil)
        #expect(store.bearerToken(for: moved.id).isEmpty)
    }

    @Test("MCP tool execution blocks immediately when user declines approval")
    func approvalGateDenialBlocksExecution() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-deny-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("mcp-servers.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let accepted = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        defer { AppCompliance.setAcceptedAIDisclosure(accepted) }

        let store = MCPServerStore(fileURL: file)
        let tool = MCPDiscoveredTool(
            name: "delete_issue",
            description: "Delete an issue",
            inputSchemaJSON: #"{"type":"object","properties":{"id":{"type":"string"}}}"#
        )
        let server = MCPServerConfig(
            name: "Tracker",
            endpointURL: "https://mcp.tracker.example/v1",
            isEnabled: true,
            requireApprovalPerCall: true,
            discoveredTools: [tool]
        )
        defer { store.delete(id: server.id) }
        try store.upsert(server)

        let sawApprovalPrompt = OSAllocatedUnfairLock(initialState: false)
        let call = LLMToolCall(
            id: "call-1",
            name: server.namespacedToolName(for: "delete_issue"),
            argumentsJSON: #"{"id":"42"}"#
        )
        let output = await store.executeToolCall(call) { request in
            sawApprovalPrompt.withLock { $0 = true }
            #expect(request.serverName == "Tracker")
            #expect(request.toolName == "delete_issue")
            #expect(request.argumentsPreview.contains("42"))
            return .deny
        }

        #expect(sawApprovalPrompt.withLock { $0 })
        #expect(output.record.succeeded == false)
        #expect(output.toolOutputJSON.contains("error"))
    }

    @Test("MCP servers merge cleanly and encrypted vs unencrypted FugueV2 packaging isolates tokens and S3 secrets")
    func mcpMergeAndEncryptedBackupIsolation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-merge-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("mcp-servers.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MCPServerStore(fileURL: file)
        let serverID = UUID()
        let olderDate = Date(timeIntervalSince1970: 1_700_000_000)
        let newerDate = Date(timeIntervalSince1970: 1_800_000_000)

        let localTool = MCPDiscoveredTool(name: "query_docs", description: "Old desc", inputSchemaJSON: "{}", isEnabled: false)
        let localServer = MCPServerConfig(
            id: serverID,
            name: "Context7",
            endpointURL: "https://mcp.context7.com/mcp",
            isEnabled: true,
            requireApprovalPerCall: true,
            customHeaders: [CustomHeader(key: "X-Workspace", value: "alpha", isSecret: false)],
            discoveredTools: [
                MCPDiscoveredTool(name: "query_docs", description: "Duplicate", inputSchemaJSON: "{}", isEnabled: true),
                localTool
            ],
            lastSyncedAt: olderDate
        )
        defer { store.delete(id: serverID) }
        try store.upsert(localServer, bearerToken: "secret-mcp-token-xyz")

        // Merge a newer snapshot carrying a leaked secret header and an extra tool.
        let incomingServer = MCPServerConfig(
            id: serverID,
            name: "Context7",
            endpointURL: "https://mcp.context7.com/mcp",
            isEnabled: true,
            requireApprovalPerCall: true,
            customHeaders: [
                CustomHeader(key: "X-Workspace", value: "alpha", isSecret: false),
                CustomHeader(key: "Authorization", value: "Bearer leaked", isSecret: false)
            ],
            discoveredTools: [
                MCPDiscoveredTool(name: "query_docs", description: "Updated desc", inputSchemaJSON: "{}", isEnabled: true),
                MCPDiscoveredTool(name: "resolve_id", description: "Resolve ID", inputSchemaJSON: "{}", isEnabled: true)
            ],
            lastSyncedAt: newerDate
        )
        let mergedCount = store.mergeImported([incomingServer])
        #expect(mergedCount == 1)
        let merged = try #require(store.servers.first { $0.id == serverID })
        #expect(merged.discoveredTools.count == 2)
        // Local disabled preference for `query_docs` is preserved while new tool is enabled.
        #expect(merged.discoveredTools.first { $0.name == "query_docs" }?.isEnabled == false)
        #expect(merged.discoveredTools.first { $0.name == "resolve_id" }?.isEnabled == true)
        // Sensitive custom header value is stripped on export/merge.
        #expect(merged.customHeaders.first { $0.key == "Authorization" }?.value == "")
        #expect(merged.customHeaders.first { $0.key == "X-Workspace" }?.value == "alpha")

        // Verify Encrypted vs Unencrypted FugueV2 partitioning isolates MCP & S3 secrets.
        let archive = BackupArchive(
            formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: Date(),
            appVersion: "1.0",
            providers: [],
            presets: [],
            conversations: [],
            mcpServers: store.exportSanitizedServers()
        )
        let full = EncryptedBackupService.FullPayload(
            archive: archive,
            providerSecrets: [],
            tavilyAPIKey: "",
            mcpBearerTokens: store.exportBearerTokens(),
            s3SyncConfig: S3SyncConfig(endpointURL: "https://x.r2.cloudflarestorage.com", region: "auto", bucket: "vault"),
            s3SyncSecrets: ["accessKey": "AKIA_TEST", "secretKey": "SECRET_TEST", "passphrase": "pass-phrase-888"]
        )

        let encryptedPart = try FugueV2Packager.partitionPayload(full, isEncrypted: true)
        let encryptedAssembled = try FugueV2Packager.assembleFullPayload(
            hotData: encryptedPart.hotData,
            coldData: encryptedPart.coldData,
            manifest: encryptedPart.manifest
        )
        #expect(encryptedAssembled.archive.mcpServers?.count == 1)
        #expect(encryptedAssembled.mcpBearerTokens?[serverID.uuidString] == "secret-mcp-token-xyz")
        #expect(encryptedAssembled.s3SyncConfig?.bucket == "vault")
        #expect(encryptedAssembled.s3SyncSecrets?["secretKey"] == "SECRET_TEST")

        let plainPart = try FugueV2Packager.partitionPayload(full, isEncrypted: false)
        let plainText = String(decoding: plainPart.hotData, as: UTF8.self)
        #expect(!plainText.contains("secret-mcp-token-xyz"))
        #expect(!plainText.contains("SECRET_TEST"))
        #expect(!plainText.contains("pass-phrase-888"))
        let plainAssembled = try FugueV2Packager.assembleFullPayload(
            hotData: plainPart.hotData,
            coldData: plainPart.coldData,
            manifest: plainPart.manifest
        )
        #expect(plainAssembled.mcpBearerTokens == nil)
        #expect(plainAssembled.s3SyncSecrets == nil)
        #expect(plainAssembled.s3SyncConfig == nil)
        #expect(plainAssembled.archive.mcpServers?.count == 1)
    }
}
