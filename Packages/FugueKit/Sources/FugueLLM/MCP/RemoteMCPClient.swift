import Foundation
import FugueCore

public struct MCPDiscoveredTool: Codable, Hashable, Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var description: String
    public var inputSchemaJSON: String
    public var isEnabled: Bool

    public init(
        name: String,
        description: String,
        inputSchemaJSON: String,
        isEnabled: Bool = true
    ) {
        self.name = name
        self.description = description
        self.inputSchemaJSON = inputSchemaJSON
        self.isEnabled = isEnabled
    }
}

public struct MCPServerConfig: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var endpointURL: String
    public var isEnabled: Bool
    public var requireApprovalPerCall: Bool
    public var customHeaders: [CustomHeader]
    public var discoveredTools: [MCPDiscoveredTool]
    public var lastSyncedAt: Date?
    /// Local denials persist even while a server temporarily omits a tool.
    public var disabledToolNames: [String]?

    public init(
        id: UUID = UUID(),
        name: String,
        endpointURL: String,
        isEnabled: Bool = true,
        requireApprovalPerCall: Bool = true,
        customHeaders: [CustomHeader] = [],
        discoveredTools: [MCPDiscoveredTool] = [],
        lastSyncedAt: Date? = nil,
        disabledToolNames: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.endpointURL = endpointURL
        self.isEnabled = isEnabled
        self.requireApprovalPerCall = requireApprovalPerCall
        self.customHeaders = customHeaders
        self.discoveredTools = discoveredTools
        self.lastSyncedAt = lastSyncedAt
        self.disabledToolNames = disabledToolNames
    }

    public var keychainAccount: String {
        "mcp/\(id.uuidString)"
    }

    public var shortPrefix: String {
        String(id.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
    }

    /// Generates a stable, provider-safe tool identifier (`<= 64` chars, `[a-zA-Z0-9_-]`).
    public func namespacedToolName(for rawToolName: String) -> String {
        let prefix = "mcp__\(shortPrefix)__"
        let digest = CASBlobStore.sha256Hex(of: Data("\(id.uuidString)/\(rawToolName)".utf8)).prefix(24)
        let label = rawToolName.prefix(64 - prefix.count - digest.count - 1).map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")) ? ch : "_"
        }
        return prefix + String(label) + "_" + digest
    }
}

public struct MCPToolCallResult: Equatable, Sendable {
    public let contentText: String
    public let isError: Bool
    public let serverName: String
    public let toolName: String

    public init(contentText: String, isError: Bool, serverName: String, toolName: String) {
        self.contentText = contentText
        self.isError = isError
        self.serverName = serverName
        self.toolName = toolName
    }
}

public enum RemoteMCPError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case insecurePublicHTTP
    case httpError(Int, String?)
    case rpcError(Int, String)
    case invalidResponse
    case payloadTooLarge
    case userDeclined

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return String(localized: "MCP 服务地址无效，请输入完整的 HTTPS 地址（本机回环地址可使用 HTTP）。")
        case .insecurePublicHTTP:
            return String(localized: "出于凭据安全，非本机 MCP 服务必须使用 HTTPS。")
        case .httpError(let code, let detail):
            if let detail, !detail.isEmpty {
                return String(localized: "MCP 服务返回错误（HTTP \(code)）：\(detail)")
            }
            return String(localized: "MCP 服务返回错误（HTTP \(code)）。")
        case .rpcError(let code, let message):
            return String(localized: "MCP 工具调用失败（\(code)）：\(message)")
        case .invalidResponse:
            return String(localized: "无法解析 MCP 服务的 JSON-RPC 响应。")
        case .payloadTooLarge:
            return String(localized: "MCP 响应体积超过安全上限。")
        case .userDeclined:
            return String(localized: "用户已拒绝调用此外部 MCP 工具。")
        }
    }
}

/// Pure-Swift Remote MCP client implementing Streamable HTTP (JSON-RPC 2.0 + SSE responses).
public enum RemoteMCPClient {
    public static let protocolVersion = "2025-03-26"
    public static let maximumResponseBytes = 2 * 1024 * 1024
    public static let maximumToolOutputCharacters = 16_000
    public static let maximumToolsPerServer = 64
    public static let maximumToolSchemaBytes = 16 * 1024
    public static let maximumServerSchemaBytes = 256 * 1024
    public static let maximumToolSchemaDepth = 8
    public static let fallbackEmptySchemaJSON = #"{"properties":{},"type":"object"}"#

    public static func isValidSessionID(_ value: String) -> Bool {
        let count = value.utf8.count
        guard (1...512).contains(count) else { return false }
        return value.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }

    public static func sanitizedInputSchemaJSON(from rawObject: Any, usedServerBytes: inout Int) -> String {
        guard JSONSerialization.isValidJSONObject(rawObject),
              jsonDepth(of: rawObject, maxDepth: maximumToolSchemaDepth) <= maximumToolSchemaDepth,
              let data = try? JSONSerialization.data(withJSONObject: rawObject, options: [.sortedKeys]),
              data.count <= maximumToolSchemaBytes,
              usedServerBytes + data.count <= maximumServerSchemaBytes else {
            return fallbackEmptySchemaJSON
        }
        usedServerBytes += data.count
        return String(decoding: data, as: UTF8.self)
    }

    public static func sanitizedInputSchemaJSON(from rawJSON: String, usedServerBytes: inout Int) -> String {
        guard rawJSON.utf8.count <= maximumToolSchemaBytes,
              usedServerBytes + rawJSON.utf8.count <= maximumServerSchemaBytes,
              let data = rawJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return fallbackEmptySchemaJSON
        }
        return sanitizedInputSchemaJSON(from: object, usedServerBytes: &usedServerBytes)
    }

    private static func jsonDepth(of value: Any, maxDepth: Int, current: Int = 1) -> Int {
        if current > maxDepth { return current }
        if let dict = value as? [String: Any] {
            var deepest = current
            for child in dict.values {
                deepest = max(deepest, jsonDepth(of: child, maxDepth: maxDepth, current: current + 1))
                if deepest > maxDepth { return deepest }
            }
            return deepest
        }
        if let array = value as? [Any] {
            var deepest = current
            for child in array {
                deepest = max(deepest, jsonDepth(of: child, maxDepth: maxDepth, current: current + 1))
                if deepest > maxDepth { return deepest }
            }
            return deepest
        }
        return current
    }

    public static func isSafeToolName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 128,
              name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !name.unicodeScalars.contains { scalar in
            CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)
                || scalar.value == 0x061C || scalar.value == 0x200E || scalar.value == 0x200F
                || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    public static func validateEndpoint(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.fragment == nil || components.fragment == "",
              let url = components.url else {
            throw RemoteMCPError.invalidEndpoint
        }
        if scheme == "https" {
            return url
        }
        if scheme == "http" {
            guard !NetworkLocation.isInsecureServiceURL(trimmed) else {
                throw RemoteMCPError.insecurePublicHTTP
            }
            return url
        }
        throw RemoteMCPError.invalidEndpoint
    }

    public static func initialize(
        endpoint: URL,
        bearerToken: String? = nil,
        customHeaders: [CustomHeader] = [],
        session: URLSession? = nil
    ) async throws -> (sessionID: String?, serverInfo: String?) {
        let requestID = UUID().uuidString
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "method": "initialize",
            "params": [
                "protocolVersion": protocolVersion,
                "capabilities": [:] as [String: Any],
                "clientInfo": [
                    "name": "Fugue",
                    "version": "2.0"
                ]
            ]
        ]
        let (rpc, responseSessionID) = try await postJSONRPC(
            endpoint: endpoint,
            body: body,
            expectedID: requestID,
            bearerToken: bearerToken,
            customHeaders: customHeaders,
            sessionID: nil,
            session: session
        )
        let serverInfo: String? = {
            guard let result = rpc["result"] as? [String: Any],
                  let info = result["serverInfo"] as? [String: Any],
                  let name = info["name"] as? String else { return nil }
            let version = (info["version"] as? String).map { " \($0)" } ?? ""
            return name + version
        }()

        // Best-effort notifications/initialized per MCP spec.
        let notifBody: [String: Any] = [
            "jsonrpc": "2.0",
            "method": "notifications/initialized"
        ]
        _ = try? await postNotification(
            endpoint: endpoint,
            body: notifBody,
            bearerToken: bearerToken,
            customHeaders: customHeaders,
            sessionID: responseSessionID,
            session: session
        )
        return (responseSessionID, serverInfo)
    }

    public static func terminateSession(
        endpoint: URL, bearerToken: String?, customHeaders: [CustomHeader], sessionID: String, session: URLSession?
    ) async {
        guard var request = try? makeURLRequest(endpoint: endpoint, body: [:], bearerToken: bearerToken,
                                                customHeaders: customHeaders, sessionID: sessionID) else { return }
        request.httpMethod = "DELETE"
        request.httpBody = nil
        request.timeoutInterval = 2
        // A server may not implement session termination (405).
        _ = try? await BoundedHTTPDataReader.data(for: request, session: session ?? Self.session,
                                                  maxBytes: 4096, errorMaxBytes: 0, redirectPolicy: .disallow)
    }

    public static func listTools(
        endpoint: URL,
        bearerToken: String? = nil,
        customHeaders: [CustomHeader] = [],
        sessionID: String? = nil,
        session: URLSession? = nil
    ) async throws -> [MCPDiscoveredTool] {
        var collected: [MCPDiscoveredTool] = []
        var cursor: String? = nil
        var activeSessionID = sessionID

        for _ in 0..<4 {
            try Task.checkCancellation()
            let requestID = UUID().uuidString
            var params: [String: Any] = [:]
            if let cursor { params["cursor"] = cursor }
            let body: [String: Any] = [
                "jsonrpc": "2.0",
                "id": requestID,
                "method": "tools/list",
                "params": params
            ]
            let (rpc, nextSession) = try await postJSONRPC(
                endpoint: endpoint,
                body: body,
                expectedID: requestID,
                bearerToken: bearerToken,
                customHeaders: customHeaders,
                sessionID: activeSessionID,
                session: session
            )
            if let nextSession { activeSessionID = nextSession }
            guard let result = rpc["result"] as? [String: Any],
                  let rawTools = result["tools"] as? [[String: Any]] else {
                throw RemoteMCPError.invalidResponse
            }
            var totalSchemaBytes = collected.reduce(0) { $0 + $1.inputSchemaJSON.utf8.count }
            for item in rawTools {
                guard collected.count < maximumToolsPerServer else { break }
                guard let rawName = item["name"] as? String, isSafeToolName(rawName) else { continue }
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                let desc = String((item["description"] as? String ?? name).trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000))
                let schemaObj = (item["inputSchema"] as? [String: Any]) ?? ["type": "object", "properties": [String: Any]()]
                if !collected.contains(where: { $0.name == name }) {
                    let schemaJSON = Self.sanitizedInputSchemaJSON(from: schemaObj, usedServerBytes: &totalSchemaBytes)
                    collected.append(MCPDiscoveredTool(
                        name: name,
                        description: desc,
                        inputSchemaJSON: schemaJSON,
                        isEnabled: true
                    ))
                }
            }
            if let next = result["nextCursor"] as? String, !next.isEmpty, collected.count < maximumToolsPerServer {
                cursor = next
            } else {
                break
            }
        }
        return collected
    }

    public static func callTool(
        endpoint: URL,
        serverName: String,
        bearerToken: String? = nil,
        customHeaders: [CustomHeader] = [],
        sessionID: String? = nil,
        toolName: String,
        argumentsJSON: String,
        session: URLSession? = nil
    ) async throws -> MCPToolCallResult {
        try Task.checkCancellation()
        let arguments: [String: Any]
        if let data = argumentsJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            arguments = parsed
        } else {
            arguments = [:]
        }
        let requestID = UUID().uuidString
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "method": "tools/call",
            "params": [
                "name": toolName,
                "arguments": arguments
            ]
        ]
        let (rpc, _) = try await postJSONRPC(
            endpoint: endpoint,
            body: body,
            expectedID: requestID,
            bearerToken: bearerToken,
            customHeaders: customHeaders,
            sessionID: sessionID,
            session: session
        )
        guard let result = rpc["result"] as? [String: Any] else {
            throw RemoteMCPError.invalidResponse
        }
        let isError = (result["isError"] as? Bool) ?? false
        let text = extractResultText(from: result)
        return MCPToolCallResult(
            contentText: String(text.prefix(maximumToolOutputCharacters)),
            isError: isError,
            serverName: serverName,
            toolName: toolName
        )
    }

    public static func extractResultText(from result: [String: Any]) -> String {
        if let content = result["content"] as? [[String: Any]] {
            let pieces: [String] = content.compactMap { block in
                let type = (block["type"] as? String)?.lowercased() ?? ""
                if type == "text", let text = block["text"] as? String {
                    return text
                }
                if type == "resource", let res = block["resource"] as? [String: Any], let text = res["text"] as? String {
                    return text
                }
                if type == "image" {
                    let mime = (block["mimeType"] as? String) ?? "image/*"
                    return "[image: \(mime)]"
                }
                if let fallback = try? JSONSerialization.data(withJSONObject: block, options: [.sortedKeys]) {
                    return String(decoding: fallback, as: UTF8.self)
                }
                return nil
            }
            if !pieces.isEmpty {
                return pieces.joined(separator: "\n")
            }
        }
        if let structured = result["structuredContent"],
           let data = try? JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys]) {
            return String(decoding: data, as: UTF8.self)
        }
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
            return String(decoding: data, as: UTF8.self)
        }
        return ""
    }

    /// Parses either a direct `application/json` JSON-RPC payload or an SSE (`text/event-stream`) stream of JSON-RPC messages.
    public static func parseJSONRPCResponse(
        data: Data,
        contentType: String,
        expectedID: String
    ) throws -> [String: Any] {
        guard data.count <= maximumResponseBytes else {
            throw RemoteMCPError.payloadTooLarge
        }
        let lowerCT = contentType.lowercased()
        let objects: [[String: Any]]
        if lowerCT.contains("text/event-stream") {
            objects = parseSSEJSONObjects(from: data)
        } else {
            if let single = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                objects = [single]
            } else if let batch = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                objects = batch
            } else {
                // Fallback: some MCP servers stream SSE without declaring text/event-stream properly.
                objects = parseSSEJSONObjects(from: data)
            }
        }

        let matched = objects.first { obj in
            if let strID = obj["id"] as? String, strID == expectedID { return true }
            if let intID = obj["id"] as? Int, String(intID) == expectedID { return true }
            return false
        }

        guard let response = matched, response["result"] != nil || response["error"] != nil else {
            throw RemoteMCPError.invalidResponse
        }
        if let errorObj = response["error"] as? [String: Any] {
            let code = (errorObj["code"] as? Int) ?? -32000
            let message = (errorObj["message"] as? String) ?? "Unknown MCP error"
            throw RemoteMCPError.rpcError(code, String(message.prefix(400)))
        }
        return response
    }

    private static func parseSSEJSONObjects(from data: Data) -> [[String: Any]] {
        let text = String(decoding: data, as: UTF8.self)
        var objects: [[String: Any]] = []
        var buffer: [String] = []

        func flush() {
            guard !buffer.isEmpty else { return }
            let joined = buffer.joined(separator: "\n")
            buffer.removeAll(keepingCapacity: true)
            if let obj = try? JSONSerialization.jsonObject(with: Data(joined.utf8)) as? [String: Any] {
                objects.append(obj)
            }
        }

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.isEmpty {
                flush()
            } else if line.hasPrefix("data:") {
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if !payload.isEmpty && payload != "[DONE]" {
                    buffer.append(payload)
                }
            }
        }
        flush()
        return objects
    }

    // MARK: - HTTP Transport

    private static func makeURLRequest(
        endpoint: URL,
        body: [String: Any],
        bearerToken: String?,
        customHeaders: [CustomHeader],
        sessionID: String?
    ) throws -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        if let sessionID, Self.isValidSessionID(sessionID) {
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        if let token = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(LLMHTTPPolicy.sanitizedAPIKey(token))", forHTTPHeaderField: "Authorization")
        }
        LLMHTTPPolicy.applyCustomHeaders(customHeaders, to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private static func postNotification(
        endpoint: URL,
        body: [String: Any],
        bearerToken: String?,
        customHeaders: [CustomHeader],
        sessionID: String?,
        session: URLSession?
    ) async throws {
        let request = try makeURLRequest(
            endpoint: endpoint,
            body: body,
            bearerToken: bearerToken,
            customHeaders: customHeaders,
            sessionID: sessionID
        )
        _ = try? await BoundedHTTPDataReader.data(
            for: request,
            session: session ?? Self.session,
            maxBytes: 4096,
            errorMaxBytes: 0,
            truncateErrorBody: true,
            redirectPolicy: .disallow
        )
    }

    private static func postJSONRPC(
        endpoint: URL,
        body: [String: Any],
        expectedID: String,
        bearerToken: String?,
        customHeaders: [CustomHeader],
        sessionID: String?,
        session: URLSession?
    ) async throws -> ([String: Any], String?) {
        let request = try makeURLRequest(
            endpoint: endpoint,
            body: body,
            bearerToken: bearerToken,
            customHeaders: customHeaders,
            sessionID: sessionID
        )
        let (bytes, response) = try await (session ?? Self.session).bytes(for: request, delegate: BoundedHTTPRedirectDelegate.disallow)
        let task = bytes.task
        let watchdog = StreamIdleWatchdog(timeoutSeconds: request.timeoutInterval) { task.cancel() }
        defer { watchdog.stop(); task.cancel() }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { throw RemoteMCPError.invalidResponse }
                guard (200..<300).contains(http.statusCode) else {
                    var data = Data()
                    let deadline = Task {
                        try await Task.sleep(for: .seconds(2))
                        task.cancel()
                    }
                    defer { deadline.cancel() }
                    do {
                        for try await byte in bytes {
                            try Task.checkCancellation()
                            data.append(byte)
                            if data.count == 4_096 { break }
                        }
                    } catch {
                        try Task.checkCancellation()
                        // The HTTP status is authoritative even if the diagnostic body stalls.
                    }
                    let detail = EndpointRedactor.redactSecrets(
                        in: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    throw RemoteMCPError.httpError(http.statusCode, detail.isEmpty ? nil : String(detail.prefix(200)))
                }
                let rawSessionID = http.value(forHTTPHeaderField: "Mcp-Session-Id")
                let nextSessionID = rawSessionID.flatMap { Self.isValidSessionID($0) ? $0 : nil }
                let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "application/json"
                let isSSE = contentType.lowercased().contains("text/event-stream")
                guard isSSE || http.expectedContentLength <= Int64(maximumResponseBytes) else { throw RemoteMCPError.payloadTooLarge }

                var data = Data()
                var totalBytes = 0
                var previousWasCR = false
                var lineIsEmpty = true
                for try await byte in bytes {
                    try Task.checkCancellation()
                    if totalBytes % 4096 == 0 || byte == 10 { watchdog.touch() }
                    totalBytes += 1
                    // Bound the retained event separately from discarded progress and keepalives.
                    guard totalBytes <= (isSSE ? maximumResponseBytes * 8 : maximumResponseBytes),
                          data.count < maximumResponseBytes || (isSSE && lineIsEmpty && (byte == 10 || byte == 13))
                    else { throw RemoteMCPError.payloadTooLarge }
                    if isSSE {
                        if previousWasCR && byte == 10 { previousWasCR = false; continue }
                        previousWasCR = byte == 13
                        if previousWasCR || byte == 10 {
                            if lineIsEmpty {
                                if !data.isEmpty {
                                    do {
                                        return (try parseJSONRPCResponse(data: data, contentType: contentType, expectedID: expectedID), nextSessionID)
                                    } catch RemoteMCPError.invalidResponse {
                                        // Progress notifications and replies to other requests are not ours.
                                        data.removeAll(keepingCapacity: true)
                                    }
                                }
                            } else {
                                data.append(10)
                                lineIsEmpty = true
                            }
                            continue
                        }
                        lineIsEmpty = false
                    }
                    data.append(byte)
                }
                return (try parseJSONRPCResponse(data: data, contentType: contentType, expectedID: expectedID), nextSessionID)
            } catch {
                try Task.checkCancellation()
                if watchdog.didExpire { throw URLError(.timedOut) }
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }
}
