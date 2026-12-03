import Foundation
import Observation
import UIKit

enum CloudSyncTrigger: Equatable, Sendable {
    case foreground
    case background
    case manualSmart
}

enum CloudSyncDecision: Equatable, Sendable {
    case skipCooldown
    case pullThenMerge
    case pushOnly
    case pullMergeThenPush
    case upToDate
}

/// Shared monotonic dirty-generation tracker persisted to `UserDefaults` with
/// re-entrancy suppression while applying remote merges.
@MainActor
@Observable
final class CloudSyncChangeTracker {
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let localGenerationKey: String
    @ObservationIgnored private let syncedGenerationKey: String
    @ObservationIgnored var isApplyingRemoteMerge = false

    private(set) var localGeneration: UInt64 {
        didSet { defaults.set(NSNumber(value: localGeneration), forKey: localGenerationKey) }
    }

    private(set) var syncedGeneration: UInt64 {
        didSet { defaults.set(NSNumber(value: syncedGeneration), forKey: syncedGenerationKey) }
    }

    init(
        defaults: UserDefaults = .standard,
        localGenerationKey: String,
        syncedGenerationKey: String
    ) {
        self.defaults = defaults
        self.localGenerationKey = localGenerationKey
        self.syncedGenerationKey = syncedGenerationKey
        self.localGeneration = (defaults.object(forKey: localGenerationKey) as? NSNumber)?.uint64Value ?? 0
        self.syncedGeneration = (defaults.object(forKey: syncedGenerationKey) as? NSNumber)?.uint64Value ?? 0
    }

    var hasPendingChanges: Bool {
        localGeneration != syncedGeneration
    }

    func markLocalChanged() {
        guard !isApplyingRemoteMerge else { return }
        localGeneration &+= 1
    }

    func markSynced(upTo generation: UInt64) {
        syncedGeneration = generation
    }

    func markAllSynced() {
        syncedGeneration = localGeneration
    }

    func reset() {
        localGeneration = 0
        syncedGeneration = 0
    }

    func withRemoteMergeSuppressed<T>(_ body: () throws -> T) rethrows -> T {
        isApplyingRemoteMerge = true
        defer { isApplyingRemoteMerge = false }
        return try body()
    }
}

/// Shared background-execution guard linking `UIApplication.beginBackgroundTask` expiration
/// with Swift `Task` cancellation for both WebDAV and S3 background syncs.
final class CloudSyncBackgroundGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelAction: (@Sendable () -> Void)?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var expired = false

    func beginSystemTask(named name: String) {
        let taskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.expire()
        }
        setBackgroundTaskID(taskID)
    }

    func attachTask<Success, Failure: Error>(_ task: Task<Success, Failure>) {
        let shouldCancel = lock.withLock { () -> Bool in
            self.cancelAction = { task.cancel() }
            return expired
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func setBackgroundTaskID(_ id: UIBackgroundTaskIdentifier) {
        lock.withLock {
            backgroundTaskID = id
        }
    }

    func expire() {
        let (cancelToRun, idToEnd) = lock.withLock { () -> ((@Sendable () -> Void)?, UIBackgroundTaskIdentifier) in
            expired = true
            let currentID = backgroundTaskID
            backgroundTaskID = .invalid
            return (cancelAction, currentID)
        }
        cancelToRun?()
        Self.endBackgroundTaskOnMain(idToEnd)
    }

    func finish() {
        let idToEnd = lock.withLock { () -> UIBackgroundTaskIdentifier in
            cancelAction = nil
            let currentID = backgroundTaskID
            backgroundTaskID = .invalid
            return currentID
        }
        Self.endBackgroundTaskOnMain(idToEnd)
    }

    private static func endBackgroundTaskOnMain(_ id: UIBackgroundTaskIdentifier) {
        guard id != .invalid else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(id)
            }
        } else {
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(id)
            }
        }
    }
}
