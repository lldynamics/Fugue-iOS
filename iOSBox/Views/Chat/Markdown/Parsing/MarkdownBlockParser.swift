import Foundation

private final class CachedBlocksBox: NSObject {
    let blocks: [MarkdownBlock]
    init(_ blocks: [MarkdownBlock]) { self.blocks = blocks }
}

/// Block-level Markdown parser with full-document `NSCache` and incremental streaming prefix checkpointing.
enum MarkdownBlockParser {
    private nonisolated(unsafe) static let parseCache: NSCache<NSString, CachedBlocksBox> = {
        let c = NSCache<NSString, CachedBlocksBox>()
        c.countLimit = 256
        return c
    }()

    private static let streamingCache = MarkdownStreamingPrefixCache()
    static let streamingIncrementalThreshold = 320
    static let defaultTableCellBudget = 2_048

    static func resetStreamingCache() {
        streamingCache.clear()
    }

    static func parseCached(_ source: String) -> [MarkdownBlock] {
        guard !source.isEmpty else { return [] }
        let key = source as NSString
        if let hit = parseCache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = parse(source)
        parseCache.setObject(CachedBlocksBox(parsed), forKey: key)
        return parsed
    }

    /// Incrementally parses a growing streaming Markdown string by caching closed prefix blocks
    /// and re-parsing only the active trailing slice on each token flush. Guaranteed to produce
    /// the exact same `[MarkdownBlock]` output as `parse(_:)`.
    static func parseStreaming(_ source: String) -> [MarkdownBlock] {
        guard !source.isEmpty else { return [] }
        guard source.index(source.startIndex, offsetBy: streamingIncrementalThreshold, limitedBy: source.endIndex) != nil else {
            return parse(source)
        }

        if let cached = streamingCache.matchLongestPrefix(for: source) {
            // The cache matches the original UTF-8 bytes, and every checkpoint ends after a newline.
            let tailStart = source.utf8.index(source.utf8.startIndex, offsetBy: cached.committedPrefix.utf8.count)
            let tail = String(source[tailStart...])
            let result = parseWithCheckpoint(tail, initialRemainingTableCells: cached.remainingTableCells)
            if let cpEnd = result.checkpointEndIndex, cpEnd > tail.startIndex {
                let newPrefix = cached.committedPrefix + String(tail[..<cpEnd])
                var mergedCommitted = cached.committedBlocks
                mergedCommitted.append(contentsOf: result.blocks.prefix(result.checkpointBlockCount))
                streamingCache.store(MarkdownStreamingPrefixEntry(
                    committedPrefix: newPrefix,
                    committedBlocks: mergedCommitted,
                    remainingTableCells: result.checkpointRemainingTableCells
                ))
            }
            if result.blocks.isEmpty {
                return cached.committedBlocks
            }
            var combined = cached.committedBlocks
            combined.reserveCapacity(cached.committedBlocks.count + result.blocks.count)
            combined.append(contentsOf: result.blocks)
            return combined
        }

        let result = parseWithCheckpoint(source, initialRemainingTableCells: defaultTableCellBudget)
        if let cpEnd = result.checkpointEndIndex, cpEnd > source.startIndex {
            streamingCache.store(MarkdownStreamingPrefixEntry(
                committedPrefix: String(source[..<cpEnd]),
                committedBlocks: Array(result.blocks.prefix(result.checkpointBlockCount)),
                remainingTableCells: result.checkpointRemainingTableCells
            ))
        }
        return result.blocks
    }

    static func parse(_ source: String) -> [MarkdownBlock] {
        parseWithCheckpoint(source, initialRemainingTableCells: defaultTableCellBudget).blocks
    }

    private struct CheckpointParseResult {
        let blocks: [MarkdownBlock]
        let checkpointEndIndex: String.Index?
        let checkpointBlockCount: Int
        let checkpointRemainingTableCells: Int
    }

    private static func splitLinesWithNextStarts(_ source: String) -> [(text: String, nextStart: String.Index)] {
        var entries: [(String, String.Index)] = []
        var start = source.startIndex
        var idx = start
        let scalars = source.unicodeScalars
        while idx < scalars.endIndex {
            if scalars[idx] == "\n" {
                let next = scalars.index(after: idx)
                entries.append((String(source[start..<idx]), next))
                start = next
                idx = next
            } else {
                idx = scalars.index(after: idx)
            }
        }
        entries.append((String(source[start..<source.endIndex]), source.endIndex))
        return entries
    }

    private static func parseWithCheckpoint(
        _ source: String,
        initialRemainingTableCells: Int
    ) -> CheckpointParseResult {
        guard !source.isEmpty else {
            return CheckpointParseResult(
                blocks: [],
                checkpointEndIndex: nil,
                checkpointBlockCount: 0,
                checkpointRemainingTableCells: initialRemainingTableCells
            )
        }
        let lineEntries = splitLinesWithNextStarts(source)
        let lines = lineEntries.map(\.text)
        var blocks: [MarkdownBlock] = []
        var paragraphBuffer: [String] = []
        var quoteBuffer: [String] = []
        var index = 0
        var remainingTableCells = initialRemainingTableCells

        var checkpointEndIndex: String.Index?
        var checkpointBlockCount = 0
        var checkpointRemainingTableCells = initialRemainingTableCells

        func flushQuote() {
            guard !quoteBuffer.isEmpty else { return }
            blocks.append(.blockquote(quoteBuffer.joined(separator: "\n")))
            quoteBuffer.removeAll(keepingCapacity: true)
        }

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            blocks.append(.paragraph(paragraphBuffer.joined(separator: "\n")))
            paragraphBuffer.removeAll()
        }

        func isLastBlockBlockquote() -> Bool {
            if case .blockquote = blocks.last { return true }
            return false
        }

        while index < lines.count {
            if index > 0 && paragraphBuffer.isEmpty && quoteBuffer.isEmpty && !blocks.isEmpty && !isLastBlockBlockquote() {
                let prevLine = lines[index - 1]
                let safeFromTableLookahead = (index + 1 < lines.count)
                    || prevLine.trimmingCharacters(in: .whitespaces).isEmpty
                    || !prevLine.contains("|")
                if safeFromTableLookahead {
                    checkpointEndIndex = lineEntries[index - 1].nextStart
                    checkpointBlockCount = blocks.count
                    checkpointRemainingTableCells = remainingTableCells
                }
            }

            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let fence = fenceMarker(trimmed) {
                flushQuote()
                flushParagraph()
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(.codeBlock(language: language, code: codeLines.joined(separator: "\n")))
                index += 1
                continue
            }

            if let math = MarkdownMathBlockParser.parseMathBlock(lines: lines, from: index) {
                flushQuote()
                flushParagraph()
                blocks.append(.mathBlock(math.tex))
                index = math.nextIndex
                continue
            }

            if let table = MarkdownTableParser.parseTable(lines: lines, from: index, remainingCells: remainingTableCells) {
                flushQuote()
                flushParagraph()
                blocks.append(table.block)
                remainingTableCells -= table.cellCount
                index = table.nextIndex
                continue
            }

            index += 1

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushQuote()
                flushParagraph()
                blocks.append(.divider)
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushQuote()
                flushParagraph()
                blocks.append(.heading(heading.level, heading.text))
                continue
            }

            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushParagraph()
                let quoteBody = trimmed.count > 2 ? String(trimmed.dropFirst(2)) : ""
                quoteBuffer.append(quoteBody)
                continue
            }

            let level = indentLevel(of: line)
            flushQuote()

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                flushParagraph()
                var body = String(trimmed.dropFirst(2))
                var marker = level == 0 ? "•" : "◦"
                if body.hasPrefix("[ ] ") {
                    marker = "☐"
                    body = String(body.dropFirst(4))
                } else if body.lowercased().hasPrefix("[x] ") {
                    marker = "☑"
                    body = String(body.dropFirst(4))
                }
                blocks.append(.listItem(marker: marker, content: body, level: level))
                continue
            }

            if let orderedMatch = parseOrderedList(trimmed) {
                flushParagraph()
                blocks.append(.listItem(marker: orderedMatch.marker, content: orderedMatch.body, level: level))
                continue
            }

            paragraphBuffer.append(line)
        }

        flushQuote()
        flushParagraph()
        return CheckpointParseResult(
            blocks: blocks,
            checkpointEndIndex: checkpointEndIndex,
            checkpointBlockCount: checkpointBlockCount,
            checkpointRemainingTableCells: checkpointRemainingTableCells
        )
    }

    private static func fenceMarker(_ trimmed: String) -> String? {
        if trimmed.hasPrefix("```") { return "```" }
        if trimmed.hasPrefix("~~~") { return "~~~" }
        return nil
    }

    private static func indentLevel(of line: String) -> Int {
        var width = 0
        for char in line {
            if char == " " { width += 1 } else if char == "\t" { width += 4 } else { break }
        }
        return min(width / 2, 4)
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix(while: { $0 == "#" })
        let level = hashes.count
        guard (1...6).contains(level) else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " else { return nil }
        return (level, String(rest.dropFirst()))
    }

    private static func parseOrderedList(_ trimmed: String) -> (marker: String, body: String)? {
        guard let dotIdx = trimmed.firstIndex(where: { $0 == "." || $0 == ")" }) else { return nil }
        let prefix = trimmed[..<dotIdx]
        guard !prefix.isEmpty, prefix.count <= 3, prefix.allSatisfy(\.isNumber) else { return nil }
        let afterDot = trimmed.index(after: dotIdx)
        guard afterDot < trimmed.endIndex, trimmed[afterDot] == " " else { return nil }
        let bodyStart = trimmed.index(after: afterDot)
        return ("\(prefix).", String(trimmed[bodyStart...]))
    }
}
