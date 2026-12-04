import Foundation
import Synchronization

/// Single-task idle timer guarding both initial HTTP header wait and SSE inter-chunk gaps.
public final class StreamIdleWatchdog: Sendable {
    private struct WatchdogState: Sendable {
        var lastActivity: ContinuousClock.Instant
        var expired = false
        var stopped = false
        var task: Task<Void, Never>?
    }

    private let state: Mutex<WatchdogState>
    public let timeout: Duration

    public init(timeoutSeconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void) {
        let clamped = min(max(timeoutSeconds, 0.05), 3600)
        let ms = max(50, Int((clamped * 1000).rounded()))
        self.timeout = .milliseconds(ms)
        self.state = Mutex(WatchdogState(lastActivity: ContinuousClock.now))

        let task = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                guard let wait = self.remainingDuration() else { return }
                if wait <= .zero {
                    if self.markExpiredIfActive() {
                        onTimeout()
                        return
                    }
                    continue
                }
                do {
                    try await Task.sleep(for: wait, clock: .continuous)
                } catch {
                    return
                }
            }
        }
        self.state.withLock { s in
            if s.stopped {
                task.cancel()
            } else {
                s.task = task
            }
        }
    }

    public func touch() {
        state.withLock { s in
            if !s.stopped {
                s.lastActivity = ContinuousClock.now
            }
        }
    }

    public var didExpire: Bool {
        state.withLock { $0.expired }
    }

    public func stop() {
        let t = state.withLock { s -> Task<Void, Never>? in
            s.stopped = true
            let task = s.task
            s.task = nil
            return task
        }
        t?.cancel()
    }

    private func remainingDuration() -> Duration? {
        state.withLock { s in
            guard !s.stopped else { return nil }
            let deadline = s.lastActivity.advanced(by: timeout)
            return ContinuousClock.now.duration(to: deadline)
        }
    }

    private func markExpiredIfActive() -> Bool {
        state.withLock { s in
            guard !s.stopped else { return false }
            let deadline = s.lastActivity.advanced(by: timeout)
            guard ContinuousClock.now >= deadline else { return false }
            s.expired = true
            s.stopped = true
            return true
        }
    }
}
