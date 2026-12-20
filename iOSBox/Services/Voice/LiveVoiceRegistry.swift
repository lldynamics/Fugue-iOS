import Foundation

/// Weak-reference registry tracking active `LiveVoiceRuntime` instances for App Lock shutdown.
@MainActor
final class LiveVoiceRegistry {
    static let shared = LiveVoiceRegistry()

    private struct WeakBox {
        weak var value: LiveVoiceRuntime?
    }

    private var entries: [WeakBox] = []

    init() {}

    func register(_ runtime: LiveVoiceRuntime) {
        prune()
        guard !entries.contains(where: { $0.value === runtime }) else { return }
        entries.append(WeakBox(value: runtime))
    }

    var hasRunningCall: Bool {
        entries.contains { $0.value?.state.isRunning == true }
    }

    var registeredCount: Int {
        prune()
        return entries.count
    }

    func stopAllForPrivacyLock() {
        prune()
        for entry in entries {
            if let runtime = entry.value, runtime.state.isRunning {
                runtime.stop()
            }
        }
    }

    private func prune() {
        entries.removeAll { $0.value == nil }
    }
}
