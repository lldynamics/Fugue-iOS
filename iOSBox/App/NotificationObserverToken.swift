import Foundation
import Synchronization

/// Sendable RAII wrapper around an opaque `NotificationCenter` observer token so `@MainActor`
/// classes can release observers cleanly inside `nonisolated deinit` under Swift 6.
final class NotificationObserverToken: Sendable {
    private final class TokenBox: @unchecked Sendable {
        let center: NotificationCenter
        let token: NSObjectProtocol
        init(center: NotificationCenter, token: NSObjectProtocol) {
            self.center = center
            self.token = token
        }
        func remove() { center.removeObserver(token) }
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
        self.state = Mutex(TokenBox(center: center, token: token))
    }

    func attach(
        center: NotificationCenter = .default,
        name: Notification.Name,
        object: (any Sendable)? = nil,
        queue: OperationQueue? = nil,
        using handler: @escaping @Sendable (Notification) -> Void
    ) {
        let token = center.addObserver(forName: name, object: object, queue: queue, using: handler)
        let previous = state.withLock { box in
            let previous = box
            box = TokenBox(center: center, token: token)
            return previous
        }
        previous?.remove()
    }

    func invalidate() {
        let removed = state.withLock { box -> TokenBox? in
            defer { box = nil }
            return box
        }
        removed?.remove()
    }

    deinit {
        invalidate()
    }
}
