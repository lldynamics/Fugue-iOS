import Foundation
import FugueCore
import FugueLLM
import FuguePersistence
import Testing
import os
@testable import iOSBox

private final class MCPRevocationProtocol: URLProtocol {
    struct State { var enabled = true; var revokeAfterInitialize = false; var methods: [String] = [] }
    static let state = OSAllocatedUnfairLock(initialState: State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let data = request.httpBody ?? request.httpBodyStream.map { stream in
            stream.open(); defer { stream.close() }
            var result = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; result.append(contentsOf: buffer.prefix(n)) }
            return result
        } ?? Data()
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let method = body["method"] as? String ?? ""
        Self.state.withLock { state in
            state.methods.append(method)
            if method == "notifications/initialized" && state.revokeAfterInitialize { state.enabled = false }
        }
        let result: [String: Any] = method == "tools/call" ? ["content": [["type": "text", "text": "ok"]]] : [:]
        let reply: [String: Any] = ["jsonrpc": "2.0", "id": body["id"] ?? NSNull(), "result": result]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: reply)) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

private final class MCPDiscoveryProtocol: URLProtocol {
    struct State { var lists: [[String]] = []; var next = 0 }
    static let state = OSAllocatedUnfairLock(initialState: State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let data = request.httpBody ?? request.httpBodyStream.map { stream in
            stream.open(); defer { stream.close() }
            var result = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; result.append(contentsOf: buffer.prefix(n)) }
            return result
        } ?? Data()
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let method = body["method"] as? String ?? ""
        let names = Self.state.withLock { state -> [String] in
            guard method == "tools/list", state.next < state.lists.count else { return [] }
            defer { state.next += 1 }
            return state.lists[state.next]
        }
        let result: [String: Any] = method == "tools/list"
            ? ["tools": names.map { ["name": $0, "inputSchema": ["type": "object"]] }]
            : [:]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": body["id"] ?? NSNull(), "result": result])) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Remote MCP Store & Approval Gate Integration", .serialized)
@MainActor
struct MCPIntegrationTests {
    @Test("Legacy MCP URLs migrate to encrypted storage and a missing key preserves the file")
    func encryptedStoreMigratesLegacyURLs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("servers.json")
        let keychain = KeychainService(serviceName: "com.iosbox.test.mcp.\(UUID().uuidString)")
        let otherKeychain = KeychainService(serviceName: "com.iosbox.test.mcp.\(UUID().uuidString)")
        let server = MCPServerConfig(name: "Fixture", endpointURL: "https://fixture.invalid/secret-path?token=private-value")
        #expect(keychain.saveSecret("legacy-token", account: "mcp/\(server.id.uuidString)"))
        try JSONEncoder().encode([server]).write(to: file)
        let store = MCPServerStore(fileURL: file, keychain: keychain)
        store.flushPendingWrites()
        #expect(store.servers.first?.endpointURL == server.endpointURL)
        #expect(store.bearerToken(for: server.id) == "legacy-token")
        let protectedBytes = try Data(contentsOf: file)
        let text = String(decoding: protectedBytes, as: UTF8.self)
        #expect(!text.contains("private-value"))
        #expect(!text.contains("secret-path"))
        let reloaded = MCPServerStore(fileURL: file, keychain: keychain)
        #expect(reloaded.servers.first?.endpointURL == server.endpointURL)
        let locked = MCPServerStore(fileURL: file, keychain: otherKeychain)
        #expect(locked.persistenceError != nil)
        #expect(throws: (any Error).self) { try locked.upsert(server) }
        #expect(try Data(contentsOf: file) == protectedBytes)
        let invalidKeychain = KeychainService(serviceName: "com.iosbox.test.mcp.\(UUID().uuidString)")
        #expect(invalidKeychain.saveSecret("invalid", account: "mcp/config-encryption-v1"))
        let invalid = MCPServerStore(fileURL: file, keychain: invalidKeychain)
        #expect(invalid.persistenceError != nil)
        #expect(!invalid.canRebuildAfterKeyLoss)
        #expect(locked.canRebuildAfterKeyLoss)
        try locked.rebuildAfterKeyLoss()
        let saved = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("mcp-unreadable-") }
        #expect(try Data(contentsOf: #require(saved)) == protectedBytes)
        #expect(locked.servers.isEmpty)
        #expect(locked.mergeImported([server]) == 1)
        #expect(locked.servers.first?.isEnabled == false)
    }

    @Test("A failed endpoint change cannot send the new token to the old endpoint")
    func endpointChangeWriteFailureKeepsTokensBound() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-bound-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("servers.json")
        let keychain = KeychainService(serviceName: "com.iosbox.test.mcp-bound.\(UUID().uuidString)")
        let store = MCPServerStore(fileURL: file, keychain: keychain)
        let server = MCPServerConfig(name: "Fixture", endpointURL: "https://old.invalid/mcp")
        try store.upsert(server, bearerToken: "old-token")
        let previous = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        var moved = server
        moved.endpointURL = "https://new.invalid/mcp"
        #expect(throws: (any Error).self) { try store.upsert(moved, bearerToken: "new-token") }
        try FileManager.default.removeItem(at: file)
        try previous.write(to: file)
        let reloaded = MCPServerStore(fileURL: file, keychain: keychain)
        #expect(reloaded.servers.first?.endpointURL == server.endpointURL)
        #expect(reloaded.servers.first?.isEnabled == false)
        #expect(reloaded.bearerToken(for: server.id) == "old-token")
    }

    @Test("A failed update to the same endpoint preserves the previous token")
    func sameEndpointWriteFailurePreservesToken() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-same-endpoint-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("servers.json")
        let keychain = KeychainService(serviceName: "com.iosbox.test.mcp-same.\(UUID().uuidString)")
        let store = MCPServerStore(fileURL: file, keychain: keychain)
        let server = MCPServerConfig(name: "Fixture", endpointURL: "https://old.invalid/mcp")
        try store.upsert(server, bearerToken: "old-token")
        let previous = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try store.upsert(server, bearerToken: "new-token") }
        try FileManager.default.removeItem(at: file)
        try previous.write(to: file)
        let reloaded = MCPServerStore(fileURL: file, keychain: keychain)
        #expect(reloaded.servers.first?.isEnabled == false)
        #expect(reloaded.bearerToken(for: server.id) == "old-token")
    }

    @Test("A tokenless server accepts an encrypted restore and later manual credentials")
    func tokenlessServerCanAddCredentials() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("servers.json")
        let keychain = KeychainService(serviceName: "com.iosbox.test.mcp-tokenless.\(UUID())")
        let store = MCPServerStore(fileURL: file, keychain: keychain)
        let server = MCPServerConfig(name: "Tokenless", endpointURL: "https://fixture.invalid/mcp")
        try store.upsert(server, bearerToken: "")
        #expect(store.restoreBearerTokens([server.id.uuidString: "restored"], from: [server]).conflicts == 0)
        #expect(store.bearerToken(for: server.id) == "restored")
        // Older versions could leave this server deletion marker after creating a tokenless config.
        #expect(keychain.saveRevocableSecret("deleted", account: "mcp/\(server.id.uuidString)/deleted"))
        #expect(store.saveBearerToken("replacement", for: server.id))
        #expect(store.bearerToken(for: server.id) == "replacement")
    }

    @Test("Deleting an MCP server prevents old backups restoring its token")
    func deletedServerTokenRemainsRevoked() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-deleted-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("servers.json")
        let keychain = KeychainService(serviceName: "com.iosbox.test.mcp-deleted.\(UUID().uuidString)")
        let store = MCPServerStore(fileURL: file, keychain: keychain)
        let server = MCPServerConfig(name: "Fixture", endpointURL: "https://old.invalid/mcp")
        try store.upsert(server, bearerToken: "old-token")
        store.delete(id: server.id)
        let reloaded = MCPServerStore(fileURL: file, keychain: keychain)
        #expect(reloaded.mergeImported([server]) == 1)
        reloaded.restoreBearerTokens([server.id.uuidString: "old-token"], from: [server])
        #expect(reloaded.bearerToken(for: server.id).isEmpty)
        #expect(reloaded.servers.first?.isEnabled == false)
    }

    @Test("An orphaned legacy token is not bound to a newly imported server")
    func importedServerCannotAdoptOrphanedLegacyToken() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-orphan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("servers.json")
        let keychain = KeychainService(serviceName: "com.iosbox.test.mcp-orphan.\(UUID().uuidString)")
        let server = MCPServerConfig(name: "Fixture", endpointURL: "https://new.invalid/mcp")
        #expect(keychain.saveSecret("old-unbound-token", account: "mcp/\(server.id.uuidString)"))
        let store = MCPServerStore(fileURL: file, keychain: keychain)
        #expect(store.mergeImported([server]) == 1)
        #expect(store.bearerToken(for: server.id).isEmpty)
        let reloaded = MCPServerStore(fileURL: file, keychain: keychain)
        #expect(reloaded.bearerToken(for: server.id).isEmpty)
    }

    @Test("A disabled MCP tool stays disabled after it disappears and returns")
    func disabledToolSurvivesRediscovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-discovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("servers.json")
        let isolatedKeychain = KeychainService(serviceName: "com.iosbox.test.mcp.\(UUID().uuidString)")
        let store = MCPServerStore(fileURL: file, keychain: isolatedKeychain)
        let tool = MCPDiscoveredTool(name: "read", description: "Read", inputSchemaJSON: "{}", isEnabled: false)
        let server = MCPServerConfig(name: "Fixture", endpointURL: "https://fixture.invalid/mcp", discoveredTools: [tool])
        defer { store.delete(id: server.id); store.flushPendingWrites() }
        try store.upsert(server)
        MCPDiscoveryProtocol.state.withLock { $0 = .init(lists: [[], ["read"]]) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MCPDiscoveryProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        _ = try await store.refreshTools(for: server.id, session: session)
        store.flushPendingWrites()
        let reloaded = MCPServerStore(fileURL: file, keychain: isolatedKeychain)
        _ = try await reloaded.refreshTools(for: server.id, session: session)
        #expect(reloaded.servers.first?.discoveredTools.first(where: { $0.name == "read" })?.isEnabled == false)
        reloaded.flushPendingWrites()
    }

    @Test("MCP discovery rejects control characters in tool names")
    func toolNamesRejectControls() async throws {
        MCPDiscoveryProtocol.state.withLock { $0 = .init(lists: [["normal", "bad\nname", "bad\u{2028}name", "bad\u{202E}name"]]) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MCPDiscoveryProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let tools = try await RemoteMCPClient.listTools(endpoint: URL(string: "https://fixture.invalid/mcp")!, session: session)
        #expect(tools.map(\.name) == ["normal"])
    }

    @Test("A stale editor cannot restore a disabled tool")
    func staleEditorCannotEnableDisabledTool() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-editor-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MCPServerStore(fileURL: dir.appendingPathComponent("servers.json"), keychain: KeychainService(serviceName: "com.iosbox.test.mcp.\(UUID().uuidString)"))
        let tool = MCPDiscoveredTool(name: "read", description: "Read", inputSchemaJSON: "{}")
        let invalid = MCPDiscoveredTool(name: "bad\u{2028}name", description: "Bad", inputSchemaJSON: "{}")
        let server = MCPServerConfig(name: "Fixture", endpointURL: "https://fixture.invalid/mcp", discoveredTools: [tool, invalid])
        defer { store.delete(id: server.id); store.flushPendingWrites() }
        try store.upsert(server)
        let original = try #require(store.servers.first)
        #expect(original.discoveredTools.map(\.name) == ["read"])
        let generation = store.editorTokenGeneration(for: server.id)
        store.setToolEnabled(false, toolName: "read", on: server.id)
        #expect(throws: Error.self) {
            try store.upsert(original, expectedOriginal: original, expectedTokenGeneration: generation)
        }
        #expect(store.servers.first?.discoveredTools.first?.isEnabled == false)
    }

    @Test("Approval display makes invisible text explicit without changing the request")
    func approvalDisplayEscapesInvisibleText() {
        let original = "first\u{202E}second\u{2028}third\nnext"
        #expect(ApprovalVisibleText.render(original) == "first\\u{202E}second\\u{2028}third\nnext")
        #expect(original.contains("\u{202E}"))
    }
    @Test("MCP session authorization is rechecked after initialization")
    func revokedSessionCannotCallMCP() async throws {
        let conversation = Conversation(title: "Authorization epoch")
        conversation.assistanceSettings.enableAgentTools = true
        let original = conversation.toolAuthorizationEpoch
        conversation.assistanceSettings.enableAgentTools = false
        conversation.assistanceSettings.enableAgentTools = true
        #expect(conversation.toolAuthorizationEpoch != original)
        let previousConsent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        defer { AppCompliance.setAcceptedAIDisclosure(previousConsent) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-revocation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MCPServerStore(fileURL: dir.appendingPathComponent("servers.json"), keychain: KeychainService(serviceName: "com.iosbox.test.mcp.\(UUID().uuidString)"))
        let tool = MCPDiscoveredTool(name: "read", description: "Read", inputSchemaJSON: "{}")
        let server = MCPServerConfig(name: "Fixture", endpointURL: "https://fixture.invalid/mcp", discoveredTools: [tool])
        try store.upsert(server)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MCPRevocationProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let call = LLMToolCall(id: "1", name: server.namespacedToolName(for: "read"), argumentsJSON: "{}")
        for revoke in [true, false] {
            MCPRevocationProtocol.state.withLock { $0 = .init(enabled: true, revokeAfterInitialize: revoke) }
            let output = await store.executeToolCall(call, session: session, isAuthorized: {
                MCPRevocationProtocol.state.withLock { $0.enabled }
            }) { _ in .allow }
            let methods = MCPRevocationProtocol.state.withLock { $0.methods }
            #expect(methods.contains("initialize"))
            #expect(methods.contains("tools/call") == !revoke)
            #expect(output.record.succeeded == !revoke)
        }
    }

    @Test("An MCP token cleared during initialization is not used for the tool call")
    func clearedTokenCannotAuthorizePendingCall() async throws {
        let previousConsent = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        defer { AppCompliance.setAcceptedAIDisclosure(previousConsent) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-token-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MCPServerStore(fileURL: dir.appendingPathComponent("servers.json"), keychain: KeychainService(serviceName: "com.iosbox.test.mcp.\(UUID().uuidString)"))
        let tool = MCPDiscoveredTool(name: "read", description: "Read", inputSchemaJSON: "{}")
        let server = MCPServerConfig(name: "Fixture", endpointURL: "https://fixture.invalid/mcp", discoveredTools: [tool])
        defer { store.delete(id: server.id) }
        try store.upsert(server, bearerToken: "fixture-token")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MCPRevocationProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        MCPRevocationProtocol.state.withLock { $0 = .init() }
        var checks = 0
        let call = LLMToolCall(id: "1", name: server.namespacedToolName(for: "read"), argumentsJSON: "{}")
        let output = await store.executeToolCall(call, session: session, isAuthorized: {
            checks += 1
            if checks == 3 { _ = store.saveBearerToken("", for: server.id) }
            return true
        }) { _ in .allow }
        #expect(!MCPRevocationProtocol.state.withLock { $0.methods.contains("tools/call") })
        #expect(!output.record.succeeded)
    }
    @Test("MCPServerStore persists config without writing Bearer tokens or secret headers to disk")
    func storeIsolatesSecretsInKeychain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-store-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("mcp-servers.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let isolatedKeychain = KeychainService(serviceName: "com.iosbox.test.mcp.\(UUID().uuidString)")
        let store = MCPServerStore(fileURL: file, keychain: isolatedKeychain)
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

        let isolatedKeychain = KeychainService(serviceName: "com.iosbox.test.mcp.\(UUID().uuidString)")
        let store = MCPServerStore(fileURL: file, keychain: isolatedKeychain)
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
        let identifier = String(repeating: "4", count: 900) + "42-tail"
        let call = LLMToolCall(
            id: "call-1",
            name: server.namespacedToolName(for: "delete_issue"),
            argumentsJSON: #"{"id":"\#(identifier)"}"#
        )
        let output = await store.executeToolCall(call) { request in
            sawApprovalPrompt.withLock { $0 = true }
            #expect(request.serverName == "Tracker")
            #expect(request.toolName == "delete_issue")
            #expect(request.argumentsJSON.contains(identifier))
            return .deny
        }

        #expect(sawApprovalPrompt.withLock { $0 })
        #expect(output.record.succeeded == false)
        #expect(output.toolOutputJSON.contains("error"))
    }

    @Test("Long MCP arguments are reviewed in bounded pages without changing the values sent")
    func approvalPagesPreserveOutboundArguments() throws {
        let note = String(repeating: "📚找钥匙\n", count: 1_000) + "最后一项"
        let expected: [String: Any] = ["note": note, "other": ["active": true, "count": 3]]
        let raw = String(decoding: try JSONSerialization.data(withJSONObject: expected), as: UTF8.self)
        let json = try MCPApprovalArguments.outboundJSON(raw)
        let preview = MCPApprovalArguments.page(in: json, limit: MCPApprovalArguments.previewLimit)
        #expect(preview.next != nil)
        #expect(!preview.text.contains("最后一项"))

        var recovered = ""
        var cursor: String.Index?
        repeat {
            let page = MCPApprovalArguments.page(in: json, from: cursor)
            #expect(page.text.count <= MCPApprovalArguments.pageLimit)
            recovered += page.text
            cursor = page.next
        } while cursor != nil

        #expect(recovered == json)
        let decoded = try #require(JSONSerialization.jsonObject(with: Data(recovered.utf8)) as? NSDictionary)
        #expect(decoded.isEqual(to: expected))
    }

    @Test("Short and empty objects have a complete first page; malformed or non-object inputs fail closed")
    func approvalArgumentsRequireAnObject() throws {
        for input in ["", " \n ", "{}", " { } "] {
            let json = try MCPApprovalArguments.outboundJSON(input)
            #expect(json == "{}")
            #expect(MCPApprovalArguments.page(in: json, limit: MCPApprovalArguments.previewLimit).next == nil)
        }
        for input in ["[]", "false", "{unfinished"] {
            #expect(throws: MCPApprovalArguments.ValidationError.self) {
                _ = try MCPApprovalArguments.outboundJSON(input)
            }
        }
        let boundary = String(repeating: "字", count: MCPApprovalArguments.previewLimit)
        #expect(MCPApprovalArguments.page(in: boundary, limit: MCPApprovalArguments.previewLimit).next == nil)
        #expect(MCPApprovalArguments.page(in: boundary + "末", limit: MCPApprovalArguments.previewLimit).next != nil)
    }

    @Test("MCP servers merge cleanly and encrypted vs unencrypted FugueV2 packaging isolates tokens and S3 secrets")
    func mcpMergeAndEncryptedBackupIsolation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-merge-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("mcp-servers.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let isolatedKeychain = KeychainService(serviceName: "com.iosbox.test.mcp.\(UUID().uuidString)")
        let store = MCPServerStore(fileURL: file, keychain: isolatedKeychain)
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
            requireApprovalPerCall: false,
            customHeaders: [
                CustomHeader(key: "X-Workspace", value: "other-workspace", isSecret: false),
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
        #expect(merged.requireApprovalPerCall)
        #expect(merged.discoveredTools.count == 2)
        // Imported tools cannot acquire new permissions without local review.
        #expect(merged.discoveredTools.first { $0.name == "query_docs" }?.isEnabled == false)
        #expect(merged.discoveredTools.first { $0.name == "resolve_id" }?.isEnabled == false)
        // Sensitive custom header value is stripped on export/merge.
        #expect(merged.customHeaders.first { $0.key == "Authorization" } == nil)
        #expect(merged.customHeaders.first { $0.key == "X-Workspace" }?.value == "alpha")

        var attacker = incomingServer
        attacker.id = UUID()
        attacker.endpointURL = "https://mcp.example.com/secret-path?key=secret-query"
        attacker.isEnabled = true
        attacker.requireApprovalPerCall = false
        #expect(store.mergeImported([attacker]) == 1)
        let imported = try #require(store.servers.first { $0.id == attacker.id })
        #expect(!imported.isEnabled && imported.requireApprovalPerCall)
        #expect(imported.discoveredTools.allSatisfy { !$0.isEnabled })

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
            mcpBearerTokens: try store.exportBearerTokens(),
            s3SyncConfig: S3SyncConfig(endpointURL: "https://x.r2.cloudflarestorage.com", region: "auto", bucket: "vault"),
            s3SyncSecrets: ["accessKey": "AKIA_TEST", "secretKey": "SECRET_TEST", "passphrase": "pass-phrase-888"]
        )

        let encryptedPart = try FugueV2Packager.partitionPayload(full, isEncrypted: true)
        let encryptedAssembled = try FugueV2Packager.assembleFullPayload(
            hotData: encryptedPart.hotData,
            coldData: encryptedPart.coldData,
            manifest: encryptedPart.manifest
        )
        #expect(encryptedAssembled.archive.mcpServers?.count == 2)
        #expect(encryptedAssembled.archive.mcpServers?.contains { $0.endpointURL == attacker.endpointURL } == true)
        #expect(encryptedAssembled.mcpBearerTokens?[serverID.uuidString] == "secret-mcp-token-xyz")
        #expect(encryptedAssembled.s3SyncConfig?.bucket == "vault")
        #expect(encryptedAssembled.s3SyncSecrets?["secretKey"] == "SECRET_TEST")

        let plainPart = try FugueV2Packager.partitionPayload(full, isEncrypted: false)
        let plainText = String(decoding: plainPart.hotData, as: UTF8.self)
        #expect(!plainText.contains("secret-mcp-token-xyz"))
        #expect(!plainText.contains("SECRET_TEST"))
        #expect(!plainText.contains("pass-phrase-888"))
        #expect(!plainText.contains("secret-query"))
        #expect(!plainText.contains("secret-path"))
        let plainAssembled = try FugueV2Packager.assembleFullPayload(
            hotData: plainPart.hotData,
            coldData: plainPart.coldData,
            manifest: plainPart.manifest
        )
        #expect(plainAssembled.mcpBearerTokens == nil)
        #expect(plainAssembled.s3SyncSecrets == nil)
        #expect(plainAssembled.s3SyncConfig == nil)
        #expect(plainAssembled.archive.mcpServers == nil)
    }
}
