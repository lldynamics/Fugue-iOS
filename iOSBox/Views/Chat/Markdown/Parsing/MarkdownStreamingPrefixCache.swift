import Foundation

struct MarkdownStreamingPrefixEntry {
    let committedPrefix: String
    let committedBlocks: [MarkdownBlock]
    let remainingTableCells: Int

    // Cached code and text must preserve the incoming Unicode spelling byte for byte.
    fileprivate func matchesPrefix(of source: String) -> Bool {
        var source = source
        var prefix = committedPrefix
        return source.withUTF8 { sourceBytes in
            prefix.withUTF8 { prefixBytes in
                guard prefixBytes.count <= sourceBytes.count,
                      let sourceStart = sourceBytes.baseAddress,
                      let prefixStart = prefixBytes.baseAddress else { return false }
                return memcmp(sourceStart, prefixStart, prefixBytes.count) == 0
            }
        }
    }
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
        var bestLength = 0
        for entry in entries {
            let length = entry.committedPrefix.utf8.count
            if length > bestLength && entry.matchesPrefix(of: source) {
                best = entry
                bestLength = length
            }
        }
        return best
    }

    func store(_ entry: MarkdownStreamingPrefixEntry) {
        guard maxEntries > 0, !entry.committedPrefix.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if let idx = entries.firstIndex(where: { $0.matchesPrefix(of: entry.committedPrefix) }) {
            if entry.committedPrefix.utf8.count > entries[idx].committedPrefix.utf8.count {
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
