import Foundation
import FugueCore
import FugueLLM
import Testing

@Suite("Remote MCP Protocol Client Tests")
struct RemoteMCPClientTests {
    private final class OpenStream: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            do {
                let body: Data
                if let data = request.httpBody {
                    body = data
                } else if let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var data = Data()
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        guard count > 0 else { break }
                        data.append(contentsOf: buffer.prefix(count))
                    }
                    body = data
                } else { throw URLError(.badURL) }
                let requestJSON = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                guard let id = requestJSON?["id"] as? String, let url = request.url else { throw URLError(.badURL) }
                let result: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": ["tools": [["name": "echo"]]]]
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data("data: {\"id\":\"unrelated\",\"result\":{}}\r\n\r\ndata: ".utf8))
                client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: result))
                client?.urlProtocol(self, didLoad: Data("\r\n\r\n".utf8))
                // Leave the event channel open after the response.
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }

        override func stopLoading() {}
    }

    @Test("Tool discovery returns a matching SSE response while the server keeps the stream open")
    func openSSEStream() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OpenStream.self]
        config.timeoutIntervalForResource = 2
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let endpoint = try #require(URL(string: "https://mcp-stream.invalid"))
        let tools = try await RemoteMCPClient.listTools(endpoint: endpoint, session: session)
        #expect(tools.map(\.name) == ["echo"])
    }

    @Test("Endpoint validation permits HTTPS and loopback HTTP, but rejects LAN HTTP")
    func endpointValidation() throws {
        let https = try RemoteMCPClient.validateEndpoint("https://mcp.example.com/v1/mcp")
        #expect(https.absoluteString == "https://mcp.example.com/v1/mcp")

        let loopback = try RemoteMCPClient.validateEndpoint("http://127.0.0.1:3000/mcp")
        #expect(loopback.host == "127.0.0.1")
        #expect(throws: RemoteMCPError.insecurePublicHTTP) {
            _ = try RemoteMCPClient.validateEndpoint("http://192.168.1.10:3000/mcp")
        }

        #expect(throws: RemoteMCPError.insecurePublicHTTP) {
            _ = try RemoteMCPClient.validateEndpoint("http://mcp.example.com/mcp")
        }
        #expect(throws: RemoteMCPError.invalidEndpoint) {
            _ = try RemoteMCPClient.validateEndpoint("https://user:secret@mcp.example.com/mcp")
        }
    }

    @Test("JSON-RPC parser decodes direct JSON and SSE event streams and surfaces RPC errors")
    func parseJSONAndSSEResponses() throws {
        let directJSON = """
        {"jsonrpc":"2.0","id":"req-1","result":{"content":[{"type":"text","text":"Issue #42 created"}]}}
        """
        let direct = try RemoteMCPClient.parseJSONRPCResponse(
            data: Data(directJSON.utf8),
            contentType: "application/json",
            expectedID: "req-1"
        )
        #expect(throws: RemoteMCPError.invalidResponse) {
            _ = try RemoteMCPClient.parseJSONRPCResponse(data: Data(directJSON.utf8), contentType: "application/json", expectedID: "other")
        }
        let directResult = try #require(direct["result"] as? [String: Any])
        #expect(RemoteMCPClient.extractResultText(from: directResult) == "Issue #42 created")

        let ssePayload = """
        event: message
        data: {"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}

        event: message
        data: {"jsonrpc":"2.0","id":"req-2","result":{"content":[{"type":"text","text":"Streamed MCP result"}]}}

        """
        let sse = try RemoteMCPClient.parseJSONRPCResponse(
            data: Data(ssePayload.utf8),
            contentType: "text/event-stream",
            expectedID: "req-2"
        )
        let sseResult = try #require(sse["result"] as? [String: Any])
        #expect(RemoteMCPClient.extractResultText(from: sseResult) == "Streamed MCP result")

        let errorPayload = """
        {"jsonrpc":"2.0","id":"req-3","error":{"code":-32602,"message":"Invalid params"}}
        """
        #expect(throws: RemoteMCPError.rpcError(-32602, "Invalid params")) {
            _ = try RemoteMCPClient.parseJSONRPCResponse(
                data: Data(errorPayload.utf8),
                contentType: "application/json",
                expectedID: "req-3"
            )
        }
    }

    @Test("Namespaced tool IDs stay within 64 ASCII characters without collisions")
    func namespacedToolNaming() {
        let server = MCPServerConfig(name: "GitHub", endpointURL: "https://mcp.github.example/mcp")
        let longName = "create_or_update_repository_pull_request_review_comment_with_extra_long_suffix"
        let toolID = server.namespacedToolName(for: longName)
        #expect(toolID != server.namespacedToolName(for: longName + "_v2"))
        #expect(server.namespacedToolName(for: "a.b") != server.namespacedToolName(for: "a_b"))
        var other = server
        other.id = UUID(uuidString: server.id.uuidString.prefix(8) + "-0000-4000-8000-000000000001")!
        #expect(toolID != other.namespacedToolName(for: longName))
        #expect(toolID.count <= 64)
        #expect(toolID.hasPrefix("mcp__\(server.shortPrefix)__"))
        #expect(toolID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
    }
}
