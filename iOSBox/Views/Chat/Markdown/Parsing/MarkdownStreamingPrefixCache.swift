import Foundation

struct MarkdownStreamingPrefixEntry {
    let committedPrefix: String
    let committedBlocks: [MarkdownBlock]
    let remainingTableCells: Int

    var estimatedBytes: Int {
        MarkdownBlockParser.estimatedCacheCost(sourceBytes: committedPrefix.utf8.count, blockCount: committedBlocks.count)
            + MarkdownBlockParser.tablePreviewCost(committedBlocks)
    }

    fileprivate func matchesPrefix(of source: String) -> Bool {
        matchesUTF8Prefix(committedPrefix, of: source)
    }
}

// Canonically equivalent Swift strings can contain different code bytes.
private func matchesUTF8Prefix(_ prefix: String, of source: String) -> Bool {
    var source = source, prefix = prefix
    return source.withUTF8 { sourceBytes in
        prefix.withUTF8 { prefixBytes in
            guard prefixBytes.count <= sourceBytes.count,
                  let sourceStart = sourceBytes.baseAddress,
                  let prefixStart = prefixBytes.baseAddress else { return false }
            return memcmp(sourceStart, prefixStart, prefixBytes.count) == 0
        }
    }
}

/// Lock-protected prefix checkpoint cache allowing streaming Markdown updates to re-parse only
/// the active trailing slice while reusing already-closed prefix blocks.
final class MarkdownStreamingPrefixCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [MarkdownStreamingPrefixEntry] = []
    private let maxEntries: Int
    private let maxBytes: Int

    init(maxEntries: Int = 8, maxBytes: Int = 4 * 1_024 * 1_024) {
        self.maxBytes = maxBytes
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
        guard maxEntries > 0, !entry.committedPrefix.isEmpty, entry.estimatedBytes <= maxBytes else { return }
        lock.lock()
        defer { lock.unlock() }
        if let idx = entries.firstIndex(where: { $0.matchesPrefix(of: entry.committedPrefix) }) {
            guard entry.committedPrefix.utf8.count > entries[idx].committedPrefix.utf8.count else { return }
            entries.remove(at: idx)
        }
        var bytes = entries.reduce(entry.estimatedBytes) { $0 + $1.estimatedBytes }
        while entries.count >= maxEntries || bytes > maxBytes {
            bytes -= entries.removeFirst().estimatedBytes
        }
        entries.append(entry)
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}

/// A verified code tail can only stop being literal if a possible closing marker appears.
/// Recheck two bytes before the append point so delimiters split across updates are detected.
final class MarkdownOpenFenceCache: @unchecked Sendable {
    private struct Fence {
        let language: String
        let marker: UInt8
        let bodyOffset: Int
        var source: String
    }

    private let lock = NSLock()
    private var previous: Fence?
    private let maxSourceBytes = 1_024 * 1_024

    func clear() {
        lock.withLock { previous = nil }
    }

    func block(for source: String) -> MarkdownBlock? {
        let bytes = source.utf8
        guard let first = bytes.first, first == 0x60 || first == 0x7E else { return nil }
        let fence: Fence
        let scanOffset: Int
        if let hit = lock.withLock({ previous }), matchesUTF8Prefix(hit.source, of: source) {
            fence = hit
            scanOffset = max(hit.bodyOffset, hit.source.utf8.count - 2)
        } else {
            let marker = first == 0x60 ? "```" : "~~~"
            guard source.hasPrefix(marker), let newline = bytes.firstIndex(of: 10) else { return nil }
            let language = String(source[..<newline].dropFirst(3)).trimmingCharacters(in: .whitespaces)
            let bodyOffset = bytes.distance(from: bytes.startIndex, to: bytes.index(after: newline))
            fence = Fence(language: language, marker: first, bodyOffset: bodyOffset, source: "")
            scanOffset = bodyOffset
        }

        var scan = bytes[bytes.index(bytes.startIndex, offsetBy: scanOffset)...]
        while let candidate = scan.firstIndex(of: fence.marker) {
            scan = scan[scan.index(after: candidate)...]
            if scan.starts(with: [fence.marker, fence.marker]) { return nil }
        }
        if bytes.count <= maxSourceBytes {
            var updated = fence
            updated.source = source
            lock.withLock { previous = updated }
        }
        let start = bytes.index(bytes.startIndex, offsetBy: fence.bodyOffset)
        return .codeBlock(language: fence.language, code: String(source[start...]))
    }
}
