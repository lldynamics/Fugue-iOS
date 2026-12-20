import Foundation
import Synchronization

/// Coalescing background serial file writer for JSON sidecar stores.
///
/// Offloads atomic `.write(to:)` disk I/O off `@MainActor` onto a dedicated `.utility`
/// serial queue while preserving linearizable reads: any immediate `readData(from:)` for
/// a URL with an in-flight write observes the latest enqueued bytes without blocking or
/// racing with background persistence.
public final class BackgroundFilePersistenceQueue: Sendable {
    public static let shared = BackgroundFilePersistenceQueue()

    private struct PendingWrite {
        var generation: UInt64
        var data: Data
        var options: Data.WritingOptions
        var failed: Bool = false
    }

    private struct State {
        var generation: UInt64 = 0
        var pendingByURL: [URL: PendingWrite] = [:]
    }

    private let queue: DispatchQueue
    private let state = Mutex(State())

    public init(label: String = "com.iosbox.background-file-persistence") {
        self.queue = DispatchQueue(label: label, qos: .utility)
    }

    public func enqueueWrite(
        _ data: Data,
        to url: URL,
        options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication],
        onError: (@Sendable (Error) -> Void)? = nil
    ) {
        let canonical = url.standardizedFileURL
        let token: UInt64 = state.withLock { s in
            s.generation &+= 1
            s.pendingByURL[canonical] = PendingWrite(generation: s.generation, data: data, options: options)
            return s.generation
        }

        queue.async {
            // Skip superseded writes when rapid mutations have already queued a newer snapshot.
            let snapshot = self.state.withLock { s -> Data? in
                guard let write = s.pendingByURL[canonical], write.generation == token else { return nil }
                return write.data
            }
            guard let snapshot else { return }

            do {
                try FileManager.default.createDirectory(
                    at: canonical.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try snapshot.write(to: canonical, options: options)
                self.state.withLock { s in
                    if s.pendingByURL[canonical]?.generation == token {
                        s.pendingByURL.removeValue(forKey: canonical)
                    }
                }
            } catch {
                self.state.withLock { s in
                    if s.pendingByURL[canonical]?.generation == token {
                        s.pendingByURL[canonical]?.failed = true
                    }
                }
                onError?(error)
            }
        }
    }

    public func readData(from url: URL) throws -> Data {
        let canonical = url.standardizedFileURL
        if let pending = state.withLock({ $0.pendingByURL[canonical]?.data }) {
            return pending
        }
        return try Data(contentsOf: canonical)
    }

    public func flush() {
        queue.sync {
            let retries = self.state.withLock { s -> [(URL, PendingWrite)] in
                s.pendingByURL.filter { $0.value.failed }.map { ($0.key, $0.value) }
            }
            for (canonical, pending) in retries {
                do {
                    try FileManager.default.createDirectory(
                        at: canonical.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try pending.data.write(to: canonical, options: pending.options)
                    self.state.withLock { s in
                        if s.pendingByURL[canonical]?.generation == pending.generation {
                            s.pendingByURL.removeValue(forKey: canonical)
                        }
                    }
                } catch {
                    // Keep pending entry marked failed so readData remains consistent and later retries can succeed.
                }
            }
        }
    }
}
