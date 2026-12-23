import Foundation
import FugueCore
import Synchronization
import Testing

@Suite("BoundedHTTPDataReader Chunked Download Tests", .serialized)
struct BoundedHTTPDataReaderTests {
    private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
        struct ResponseSpec: Sendable {
            var statusCode: Int
            var headers: [String: String]
            var chunks: [Data]
        }

        private static let handlerLock = Mutex<(@Sendable (URLRequest) -> ResponseSpec)?>(nil)

        static func withHandler<T>(
            _ handler: @escaping @Sendable (URLRequest) -> ResponseSpec,
            body: () async throws -> T
        ) async rethrows -> T {
            handlerLock.withLock { $0 = handler }
            defer { handlerLock.withLock { $0 = nil } }
            return try await body()
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handlerLock.withLock({ $0 }),
                  let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let spec = handler(request)
            let response = HTTPURLResponse(
                url: url,
                statusCode: spec.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: spec.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in spec.chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    @Test("Assembles multi-chunk 2xx payloads up to maxBytes and rejects maxBytes + 1")
    func multiChunkBounds() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://example.test/blob")!

        try await MockURLProtocol.withHandler({ _ in
            .init(
                statusCode: 200,
                headers: ["Content-Type": "application/octet-stream"],
                chunks: [Data(repeating: 0xAA, count: 64), Data(repeating: 0xBB, count: 64)]
            )
        }) {
            let (data, response) = try await BoundedHTTPDataReader.data(
                for: URLRequest(url: url),
                session: session,
                maxBytes: 128
            )
            #expect(response.statusCode == 200)
            #expect(data.count == 128)
            #expect(data.prefix(64) == Data(repeating: 0xAA, count: 64))
            #expect(data.suffix(64) == Data(repeating: 0xBB, count: 64))

            await #expect(throws: BoundedHTTPDataError.payloadTooLarge) {
                _ = try await BoundedHTTPDataReader.data(
                    for: URLRequest(url: url),
                    session: session,
                    maxBytes: 127
                )
            }
        }
    }

    @Test("Truncates oversized non-2xx error bodies cleanly when truncateErrorBody is enabled")
    func truncatesErrorBodies() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://example.test/error")!

        try await MockURLProtocol.withHandler({ _ in
            .init(
                statusCode: 500,
                headers: ["Content-Type": "text/plain"],
                chunks: [Data(repeating: 0x45, count: 100), Data(repeating: 0x52, count: 100)]
            )
        }) {
            let (body, response) = try await BoundedHTTPDataReader.data(
                for: URLRequest(url: url),
                session: session,
                maxBytes: 1024,
                errorMaxBytes: 32,
                truncateErrorBody: true
            )
            #expect(response.statusCode == 500)
            #expect(body.count == 32)

            let (emptyBody, emptyResp) = try await BoundedHTTPDataReader.data(
                for: URLRequest(url: url),
                session: session,
                maxBytes: 1024,
                errorMaxBytes: 0,
                truncateErrorBody: true
            )
            #expect(emptyResp.statusCode == 500)
            #expect(emptyBody.isEmpty)
        }
    }

    @Test("Enforces redirect policy rules")
    func redirectPolicies() {
        let origin = URL(string: "https://api.example.com/v1/test")
        let sameOrigin = URL(string: "https://api.example.com:443/v2/test")
        let otherHost = URL(string: "https://evil.example.com/v1/test")
        let downgrade = URL(string: "http://api.example.com/v1/test")

        #expect(!BoundedHTTPRedirectPolicy.disallow.allowsRedirect(from: origin, to: sameOrigin))
        #expect(BoundedHTTPRedirectPolicy.sameOrigin.allowsRedirect(from: origin, to: sameOrigin))
        #expect(!BoundedHTTPRedirectPolicy.sameOrigin.allowsRedirect(from: origin, to: otherHost))
        #expect(!BoundedHTTPRedirectPolicy.sameOrigin.allowsRedirect(from: origin, to: downgrade))
    }

    @Test("validateResponse aborts early and onBytesTransferred accounts received bytes")
    func responseValidatorAndTransferMetering() async throws {
        enum ProbeError: Error, Equatable { case forbidden }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://example.test/metered")!
        let receivedTotal = Mutex<Int64>(0)

        try await MockURLProtocol.withHandler({ request in
            if request.url?.path == "/forbidden" {
                return .init(statusCode: 403, headers: [:], chunks: [Data(repeating: 0x01, count: 64)])
            }
            return .init(statusCode: 200, headers: [:], chunks: [Data(repeating: 0x02, count: 25), Data(repeating: 0x03, count: 15)])
        }) {
            let (data, _) = try await BoundedHTTPDataReader.data(
                for: URLRequest(url: url),
                session: session,
                maxBytes: 128,
                onBytesTransferred: { _, received in
                    receivedTotal.withLock { $0 += received }
                }
            )
            #expect(data.count == 40)
            #expect(receivedTotal.withLock { $0 } == 40)

            await #expect(throws: ProbeError.forbidden) {
                _ = try await BoundedHTTPDataReader.data(
                    for: URLRequest(url: URL(string: "https://example.test/forbidden")!),
                    session: session,
                    maxBytes: 128,
                    validateResponse: { http in
                        if http.statusCode == 403 { throw ProbeError.forbidden }
                    }
                )
            }
        }
    }
}
