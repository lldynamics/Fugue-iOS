import Foundation

struct MarkdownStreamingPrefixEntry {
    var committedPrefix: String
    var committedBlocks: [MarkdownBlock]
    var remainingTableCells: Int
}

/// Lock-protected prefix checkpoint cache allowing streaming Markdown updates to re-parse only
/// the active trailing slice while reusing already-closed prefix blocks.
final class MarkdownStreamingPrefixCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [MarkdownStreamingPrefixEntry] = []
    private let maxEntries: Int

    init(maxEntries: Int = 8) {
        self.maxEntries = maxEntries
    }

    func matchLongestPrefix(for source: String) -> MarkdownStreamingPrefixEntry? {
        lock.lock()
        defer { lock.unlock() }
        var best: MarkdownStreamingPrefixEntry?
        for entry in entries where source.count >= entry.committedPrefix.count && source.hasPrefix(entry.committedPrefix) {
            if best == nil || entry.committedPrefix.count > best!.committedPrefix.count {
                best = entry
            }
        }
        return best
    }

    func store(_ entry: MarkdownStreamingPrefixEntry) {
        guard !entry.committedPrefix.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if let idx = entries.firstIndex(where: { entry.committedPrefix.hasPrefix($0.committedPrefix) }) {
            if entry.committedPrefix.count > entries[idx].committedPrefix.count {
                entries[idx] = entry
            }
            return
        }
        if entries.count >= maxEntries {
            entries.removeFirst()
        }
        entries.append(entry)
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}
