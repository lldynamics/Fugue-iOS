import Foundation
import UIKit

/// Reference-counted iOS background task lease shared by foreground chat generations
/// and post-turn background jobs (title, rolling summary, friend memory).
@MainActor
final class BackgroundExecutionLease {
    typealias BeginTaskHandler = (_ name: String, _ expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    typealias EndTaskHandler = (_ taskID: UIBackgroundTaskIdentifier) -> Void

    private struct LeaseEntry {
        let onExpire: @MainActor () -> Void
    }

    private let taskName: String
    private let beginSystemTask: BeginTaskHandler
    private let endSystemTask: EndTaskHandler
    private var leases: [UUID: LeaseEntry] = [:]
    private(set) var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    init(
        taskName: String = "iOSBox.LLMStreaming",
        beginSystemTask: @escaping BeginTaskHandler = { name, onExpire in
            UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: onExpire)
        },
        endSystemTask: @escaping EndTaskHandler = { taskID in
            UIApplication.shared.endBackgroundTask(taskID)
        }
    ) {
        self.taskName = taskName
        self.beginSystemTask = beginSystemTask
        self.endSystemTask = endSystemTask
    }

    var activeLeaseCount: Int {
        leases.count
    }

    var isHoldingBackgroundTask: Bool {
        backgroundTaskID != .invalid
    }

    @discardableResult
    func acquire(id: UUID = UUID(), onExpire: @escaping @MainActor () -> Void) -> UUID {
        leases[id] = LeaseEntry(onExpire: onExpire)
        if backgroundTaskID == .invalid {
            backgroundTaskID = beginSystemTask(taskName) { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleExpiration()
                }
            }
        }
        return id
    }

    func release(_ id: UUID) {
        guard leases.removeValue(forKey: id) != nil else { return }
        if leases.isEmpty {
            endBackgroundTaskIfNeeded()
        }
    }

    func handleExpiration() {
        let handlers = Array(leases.values.map(\.onExpire))
        leases.removeAll()
        for handler in handlers {
            handler()
        }
        endBackgroundTaskIfNeeded()
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTaskID != .invalid else { return }
        let current = backgroundTaskID
        backgroundTaskID = .invalid
        endSystemTask(current)
    }
}
