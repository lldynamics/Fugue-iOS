import Foundation
import os
import FuguePersistence

/// URLSession invokes URLProtocol on its own queue, including in MainActor tests.
final class MockHTTPHandler: Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private let storage = OSAllocatedUnfairLock(initialState: Optional<Handler>.none)

    var value: Handler? {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}
