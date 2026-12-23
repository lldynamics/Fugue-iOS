import Foundation
import os

/// URLSession invokes URLProtocol on its own queue, including in MainActor tests.
final class MockHTTPHandler: Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private let storage = OSAllocatedUnfairLock(initialState: Optional<Handler>.none)

    var value: Handler? {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }

    func respond(to loader: URLProtocol) {
        guard let handler = value else {
            loader.client?.urlProtocol(loader, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(loader.request)
            loader.client?.urlProtocol(loader, didReceive: response, cacheStoragePolicy: .notAllowed)
            loader.client?.urlProtocol(loader, didLoad: data)
            loader.client?.urlProtocolDidFinishLoading(loader)
        } catch {
            loader.client?.urlProtocol(loader, didFailWithError: error)
        }
    }
}
