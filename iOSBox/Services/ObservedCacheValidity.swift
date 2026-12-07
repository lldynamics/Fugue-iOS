import Observation
import os

/// One-shot change signal for cached values derived from observable models.
final class ObservedCacheValidity: Observable, Sendable {
    private let valid = OSAllocatedUnfairLock(initialState: true)
    private let registrar = ObservationRegistrar()

    var isValid: Bool {
        registrar.access(self, keyPath: \.isValid)
        return valid.withLock { $0 }
    }

    func tracking<T>(_ build: () -> T) -> T {
        withObservationTracking {
            // Retiring this entry must also release subscriptions to still-live models.
            _ = isValid
            return build()
        } onChange: { [weak self] in self?.invalidate() }
    }

    func invalidate() {
        let wasValid = valid.withLock { value in
            let previous = value
            value = false
            return previous
        }
        // Signal once, including when our own one-shot observation calls back.
        if wasValid { registrar.withMutation(of: self, keyPath: \.isValid) {} }
    }

    deinit { invalidate() }
}
