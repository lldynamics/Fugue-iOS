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
    private let now: @Sendable () -> ContinuousClock.Instant
    public let timeout: Duration

    public convenience init(timeoutSeconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void) {
        self.init(timeoutSeconds: timeoutSeconds, clock: ContinuousClock(), onTimeout: onTimeout)
    }

    init<C: Clock>(timeoutSeconds: TimeInterval, clock: C, onTimeout: @escaping @Sendable () -> Void)
    where C.Instant == ContinuousClock.Instant {
        let clamped = min(max(timeoutSeconds, 0.05), 3600)
        let ms = max(50, Int((clamped * 1000).rounded()))
        self.timeout = .milliseconds(ms)
        self.now = { clock.now }
        self.state = Mutex(WatchdogState(lastActivity: clock.now))

        let task = Task { [weak self] in
            while !Task.isCancelled, let deadline = self?.deadline() {
                if clock.now >= deadline {
                    if self?.markExpiredIfActive() == true {
                        onTimeout()
                        return
                    }
                    continue
                }
                do {
                    try await clock.sleep(until: deadline, tolerance: nil)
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

    deinit { state.withLock { $0.task }?.cancel() }

    public func touch() {
        state.withLock { s in
            if !s.stopped {
                s.lastActivity = now()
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

    private func deadline() -> ContinuousClock.Instant? {
        state.withLock { s in
            guard !s.stopped else { return nil }
            return s.lastActivity.advanced(by: timeout)
        }
    }

    private func markExpiredIfActive() -> Bool {
        state.withLock { s in
            guard !s.stopped else { return false }
            let deadline = s.lastActivity.advanced(by: timeout)
            guard now() >= deadline else { return false }
            s.expired = true
            s.stopped = true
            return true
        }
    }
}
