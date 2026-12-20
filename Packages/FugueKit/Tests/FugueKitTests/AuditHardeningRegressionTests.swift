import Foundation
import Testing
@testable import FugueCore
@testable import FugueLLM
@testable import FuguePersistence

@Suite("Audit Hardening Regression Tests")
struct AuditHardeningRegressionTests {
    @Test("LAN plain HTTP is allowed for model endpoints with warning, rejected for WebDAV/MCP, and public HTTP is rejected everywhere")
    func networkLocationModelVsStrictPolicy() {
        let lanIP = "http://192.168.1.42:11434/v1"
        let lanLocal = "http://mac-studio.local:1234/v1"
        let loopback = "http://127.0.0.1:11434/v1"
        let publicHTTP = "http://api.example.com/v1"
        let publicHTTPS = "https://api.example.com/v1"

        #expect(NetworkLocation.isPlainHTTPToLocalNetwork(lanIP))
        #expect(NetworkLocation.isPlainHTTPToLocalNetwork(lanLocal))
        #expect(!NetworkLocation.isPlainHTTPToLocalNetwork(loopback))
        #expect(!NetworkLocation.isPlainHTTPToLocalNetwork(publicHTTP))
        #expect(!NetworkLocation.isPlainHTTPToLocalNetwork(publicHTTPS))

        // Model/LLM endpoints permit LAN HTTP (with explicit UI warning).
        #expect(!NetworkLocation.isInsecureModelServiceURL(lanIP))
        #expect(!NetworkLocation.isInsecureModelServiceURL(lanLocal))
        #expect(!NetworkLocation.isInsecureModelServiceURL(loopback))
        #expect(!NetworkLocation.isInsecureModelServiceURL(publicHTTPS))
        #expect(NetworkLocation.isInsecureModelServiceURL(publicHTTP))

        // Strict service URLs (WebDAV, MCP, SearXNG) reject LAN HTTP.
        #expect(NetworkLocation.isInsecureServiceURL(lanIP))
        #expect(NetworkLocation.isInsecureServiceURL(lanLocal))
        #expect(!NetworkLocation.isInsecureServiceURL(loopback))
        #expect(!NetworkLocation.isInsecureServiceURL(publicHTTPS))
        #expect(NetworkLocation.isInsecureServiceURL(publicHTTP))
    }

    @Test("BoundedHTTPRedirectPolicy.sameOrigin handles ws/wss default ports and rejects empty hosts")
    func redirectSameOriginPortsAndEmptyHost() {
        let policy = BoundedHTTPRedirectPolicy.sameOrigin
        #expect(policy.allowsRedirect(from: URL(string: "wss://example.com/a"), to: URL(string: "wss://example.com:443/b")))
        #expect(policy.allowsRedirect(from: URL(string: "ws://example.com:80/a"), to: URL(string: "ws://example.com/b")))
        #expect(!policy.allowsRedirect(from: URL(string: "ws://example.com/a"), to: URL(string: "wss://example.com/b")))
        #expect(!policy.allowsRedirect(from: URL(string: "https:///a"), to: URL(string: "https:///b")))
        #expect(!policy.allowsRedirect(from: URL(string: "https://example.com/a"), to: URL(string: "custom://example.com/b")))
    }

    @Test("SSEDecoder flushes trailing data event at EOF without a terminating blank line")
    func sseDecoderEOFFlush() async throws {
        let payload = "data: {\"chunk\":1}\n\ndata: {\"chunk\":2}"
        let stream = AsyncStream<UInt8> { continuation in
            for byte in payload.utf8 {
                continuation.yield(byte)
            }
            continuation.finish()
        }
        var collected: [String] = []
        for try await event in SSEDecoder.events(stream) {
            collected.append(event)
        }
        #expect(collected == ["{\"chunk\":1}", "{\"chunk\":2}"])
    }

    @Test("LLMResilienceExecutor does not retry HTTP 408 or 504")
    func resilienceDoesNotRetry408Or504() {
        #expect(LLMResilienceExecutor.transientRetryDelay(statusCode: 408, retryAfter: nil, message: "") == nil)
        #expect(LLMResilienceExecutor.transientRetryDelay(statusCode: 504, retryAfter: nil, message: "") == nil)
        #expect(LLMResilienceExecutor.transientRetryDelay(statusCode: 429, retryAfter: nil, message: "slow down") != nil)
        #expect(LLMResilienceExecutor.transientRetryDelay(statusCode: 503, retryAfter: nil, message: "unavailable") != nil)
    }

    @Test("CASBlobStore loads 0-byte blobs as empty Data and sweeps stale hidden temp files")
    func casZeroByteAndTempSweep() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cas-regression-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = CASBlobStore(rootDirectory: root)
        let emptyDigest = try store.storeData(Data())
        let loaded = store.loadData(forDigest: emptyDigest)
        #expect(loaded == Data())

        let shardDir = try store.fileURL(forDigest: emptyDigest).deletingLastPathComponent()
        let stalePrepared = root.appendingPathComponent(".prepared-\(UUID().uuidString)")
        let stalePublish = shardDir.appendingPathComponent(".publish-\(UUID().uuidString)")
        try Data("tmp".utf8).write(to: stalePrepared)
        try Data("tmp".utf8).write(to: stalePublish)
        let oldDate = Date().addingTimeInterval(-7_200)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: stalePrepared.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: stalePublish.path)

        store.sweepOrphans(referencedDigests: [emptyDigest], gracePeriod: 3_600)
        #expect(FileManager.default.fileExists(atPath: try store.fileURL(forDigest: emptyDigest).path))
        #expect(!FileManager.default.fileExists(atPath: stalePrepared.path))
        #expect(!FileManager.default.fileExists(atPath: stalePublish.path))
    }

    @Test("SearchTokenizer bounds CJK query part length and total clause count")
    func searchTokenizerBoundsCJKAndClauses() {
        let longCJK = String(repeating: "测", count: 120)
        let parsedLong = SearchTokenizer.parseQuery(longCJK)
        #expect(!parsedLong.isEmpty)
        for term in parsedLong.highlightTerms {
            #expect(term.count <= 64)
        }

        let manyClauses = (0..<60).map { "term\($0)" }.joined(separator: " ")
        let parsedMany = SearchTokenizer.parseQuery(manyClauses)
        #expect(parsedMany.highlightTerms.count <= 32)
    }

    @Test("RemoteMCPClient bounds schema depth/size and rejects invalid session IDs")
    func mcpSchemaAndSessionIDBounds() {
        // Valid session IDs (printable ASCII 0x21...0x7E, 1...512 bytes)
        #expect(RemoteMCPClient.isValidSessionID("abc-123_XYZ"))
        #expect(!RemoteMCPClient.isValidSessionID(""))
        #expect(!RemoteMCPClient.isValidSessionID("has space"))
        #expect(!RemoteMCPClient.isValidSessionID("has\nnewline"))
        #expect(!RemoteMCPClient.isValidSessionID(String(repeating: "a", count: 513)))

        // Deeply nested schema (> 8 levels) is collapsed to a safe fallback.
        var nested: [String: Any] = ["type": "string"]
        for _ in 0..<12 {
            nested = ["type": "object", "properties": ["child": nested]]
        }
        var used = 0
        let sanitized = RemoteMCPClient.sanitizedInputSchemaJSON(from: nested, usedServerBytes: &used)
        #expect(sanitized == #"{"properties":{},"type":"object"}"#)

        // Oversized schema (> 16 KiB) is collapsed.
        let hugeDesc = String(repeating: "x", count: 20_000)
        let hugeSchema: [String: Any] = [
            "type": "object",
            "properties": ["field": ["type": "string", "description": hugeDesc]]
        ]
        var hugeUsed = 0
        let sanitizedHuge = RemoteMCPClient.sanitizedInputSchemaJSON(from: hugeSchema, usedServerBytes: &hugeUsed)
        #expect(sanitizedHuge == #"{"properties":{},"type":"object"}"#)
    }
}
