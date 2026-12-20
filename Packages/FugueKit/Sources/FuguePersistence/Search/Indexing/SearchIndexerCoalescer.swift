import Foundation

public struct SearchIndexerBatch: Sendable {
    public var dirtyConversations = Set<UUID>()
    public var changedMessages: [UUID: Set<UUID>] = [:]
    public var removedConversations = Set<UUID>()
    public var dirtyBooks = Set<UUID>()
    public var removedBooks = Set<UUID>()
    public var fullRebuild = false

    public var isEmpty: Bool {
        !fullRebuild
            && dirtyConversations.isEmpty
            && changedMessages.isEmpty
            && removedConversations.isEmpty
            && dirtyBooks.isEmpty
            && removedBooks.isEmpty
    }

    public init() {}
}

/// Coalesces write-side mutation events (~200ms window) and serializes background indexing work
/// so user keystrokes during search only read SQLite FTS5 with zero full-DB SwiftData scans.
public actor SearchIndexerCoalescer {
    public typealias Handler = @Sendable (SearchIndexerBatch) async -> Void

    private let debounceDuration: Duration
    private var handler: Handler?
    private var pending = SearchIndexerBatch()
    private var flushTask: Task<Void, Never>?
    private var flushGeneration: UInt64 = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isProcessing = false
    private var isProcessingFullRebuild = false

    public init(
        debounceDuration: Duration = .milliseconds(200),
        handler: Handler? = nil
    ) {
        self.debounceDuration = debounceDuration
        self.handler = handler
    }

    public func setHandler(_ newHandler: @escaping Handler) {
        self.handler = newHandler
        if !pending.isEmpty { scheduleFlush() }
    }

    public func markConversationDirty(_ id: UUID) {
        pending.changedMessages.removeValue(forKey: id)
        pending.removedConversations.remove(id)
        pending.dirtyConversations.insert(id)
        scheduleFlush()
    }

    public func markConversationRemoved(_ id: UUID) {
        pending.changedMessages.removeValue(forKey: id)
        pending.dirtyConversations.remove(id)
        pending.removedConversations.insert(id)
        scheduleFlush()
    }

    public func markMessagesChanged(_ ids: Set<UUID>, conversationID: UUID) {
        guard !pending.removedConversations.contains(conversationID),
              !pending.dirtyConversations.contains(conversationID) else { return }
        pending.changedMessages[conversationID, default: []].formUnion(ids)
        scheduleFlush()
    }

    public func markBookDirty(_ id: UUID) {
        pending.removedBooks.remove(id)
        pending.dirtyBooks.insert(id)
        scheduleFlush()
    }

    public func markBookRemoved(_ id: UUID) {
        pending.dirtyBooks.remove(id)
        pending.removedBooks.insert(id)
        scheduleFlush()
    }

    public func scheduleFullRebuild() {
        pending.fullRebuild = true
        scheduleFlush()
    }

    public func flushNow(allowReadsDuringRebuild: Bool = false) async {
        guard handler != nil else { return }
        if allowReadsDuringRebuild && (pending.fullRebuild || isProcessingFullRebuild) { return }
        flushTask?.cancel()
        flushTask = nil
        flushGeneration &+= 1
        await drainPending()
        await waitUntilIdle()
    }

    public func waitUntilIdle() async {
        if pending.isEmpty && flushTask == nil && !isProcessing {
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func scheduleFlush() {
        guard handler != nil, flushTask == nil else { return }
        let delay = debounceDuration
        flushGeneration &+= 1
        let generation = flushGeneration
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.runScheduledFlush(generation: generation)
        }
    }

    private func runScheduledFlush(generation: UInt64) async {
        guard generation == flushGeneration else { return }
        flushTask = nil
        await drainPending()
    }

    private func drainPending() async {
        guard let handler, !isProcessing else { return }
        isProcessing = true
        defer {
            isProcessing = false
            if !pending.isEmpty {
                scheduleFlush()
            } else if flushTask == nil {
                let pendingWaiters = waiters
                waiters.removeAll(keepingCapacity: false)
                for waiter in pendingWaiters {
                    waiter.resume()
                }
            }
        }

        while !pending.isEmpty {
            let batch = pending
            pending = SearchIndexerBatch()
            isProcessingFullRebuild = batch.fullRebuild
            await handler(batch)
            isProcessingFullRebuild = false
        }
    }
}
