import Foundation
import Synchronization

/// Sendable RAII wrapper around an opaque `NotificationCenter` observer token so `@MainActor`
/// classes can release observers cleanly inside `nonisolated deinit` under Swift 6.
final class NotificationObserverToken: Sendable {
    private final class TokenBox: @unchecked Sendable {
        var token: NSObjectProtocol?
        init(_ token: NSObjectProtocol) { self.token = token }
    }

    private let state: Mutex<TokenBox?>

    init() {
        self.state = Mutex(nil)
    }

    init(
        center: NotificationCenter = .default,
        name: Notification.Name,
        object: (any Sendable)? = nil,
        queue: OperationQueue? = nil,
        using handler: @escaping @Sendable (Notification) -> Void
    ) {
        let token = center.addObserver(forName: name, object: object, queue: queue, using: handler)
        self.state = Mutex(TokenBox(token))
    }

    func attach(
        center: NotificationCenter = .default,
        name: Notification.Name,
        object: (any Sendable)? = nil,
        queue: OperationQueue? = nil,
        using handler: @escaping @Sendable (Notification) -> Void
    ) {
        invalidate()
        let token = center.addObserver(forName: name, object: object, queue: queue, using: handler)
        state.withLock { box in
            box = TokenBox(token)
        }
    }

    func invalidate() {
        let removed = state.withLock { box -> NSObjectProtocol? in
            defer { box = nil }
            return box?.token
        }
        if let removed {
            NotificationCenter.default.removeObserver(removed)
        }
    }

    deinit {
        invalidate()
    }
}
