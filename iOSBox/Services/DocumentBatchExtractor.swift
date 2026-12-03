import Foundation

/// Splits large reference manuscripts (> 120 KB, up to 2 MB) into bounded batches with overlap,
/// preserves exact chapter UTF-16 offsets for source citations, and merges/deduplicates extracted rows.
enum DocumentBatchExtractor {
    static let maximumTotalBytes = 2_000_000
    static let defaultBatchByteBudget = 96_000
    static let chunkOverlapUTF16 = 300
    static let maximumMergedRows = 1_000

    struct Batch: Equatable, Sendable {
        let index: Int
        let sources: [KnowledgePassage]
        let totalBytes: Int
    }

    static func splitOversizedPassage(
        _ passage: KnowledgePassage,
        maxBytes: Int = defaultBatchByteBudget,
        overlapUTF16: Int = chunkOverlapUTF16
    ) -> [KnowledgePassage] {
        let effectiveMax = max(1_024, maxBytes)
        let text = passage.excerpt
        guard text.utf8.count > effectiveMax else { return [passage] }

        let baseOffset = passage.utf16Offset ?? 0
        var slices: [KnowledgePassage] = []
        var startIndex = text.startIndex
        var part = 1

        while startIndex < text.endIndex {
            // Advance up to effectiveMax UTF-8 bytes without splitting multi-byte scalars.
            var endIndex = startIndex
            var bytes = 0
            while endIndex < text.endIndex {
                let next = text.index(after: endIndex)
                let charBytes = text[endIndex..<next].utf8.count
                if bytes + charBytes > effectiveMax && endIndex > startIndex {
                    break
                }
                bytes += charBytes
                endIndex = next
            }

            // Prefer breaking on paragraph or newline boundary in the second half of the slice.
            if endIndex < text.endIndex {
                let halfDist = text.distance(from: startIndex, to: endIndex) / 2
                let searchStart = text.index(startIndex, offsetBy: max(1, halfDist))
                if let para = text.range(of: "\n\n", options: .backwards, range: searchStart..<endIndex) {
                    endIndex = para.upperBound
                } else if let line = text.range(of: "\n", options: .backwards, range: searchStart..<endIndex) {
                    endIndex = line.upperBound
                }
            }

            let sliceText = String(text[startIndex..<endIndex])
            let sliceUTF16Offset = baseOffset + text.utf16.distance(from: text.startIndex, to: startIndex)
            var piece = passage
            piece.sectionTitle = "\(passage.sectionTitle) (\(part))"
            piece.excerpt = sliceText
            piece.utf16Offset = sliceUTF16Offset
            slices.append(piece)
            part += 1

            if endIndex >= text.endIndex { break }

            // Rewind by overlapUTF16 UTF-16 units so records near chunk boundaries remain intact.
            let endUTF16Pos = text.utf16.distance(from: text.startIndex, to: endIndex)
            let startUTF16Pos = text.utf16.distance(from: text.startIndex, to: startIndex)
            let targetPos = max(startUTF16Pos + 1, endUTF16Pos - max(0, overlapUTF16))
            let utf16Idx = text.utf16.index(text.startIndex, offsetBy: targetPos)
            if let aligned = utf16Idx.samePosition(in: text), aligned > startIndex && aligned < endIndex {
                startIndex = aligned
            } else {
                startIndex = endIndex
            }
        }

        return slices
    }

    static func partitionBatches(
        from sources: [KnowledgePassage],
        batchByteBudget: Int = defaultBatchByteBudget
    ) -> [Batch] {
        let budget = max(1_024, batchByteBudget)
        let expanded = sources.flatMap { splitOversizedPassage($0, maxBytes: budget) }
        guard !expanded.isEmpty else { return [] }

        var batches: [Batch] = []
        var current: [KnowledgePassage] = []
        var currentBytes = 0

        func flush() {
            guard !current.isEmpty else { return }
            let reindexed = current.enumerated().map { idx, item -> KnowledgePassage in
                var copy = item
                copy.id = idx + 1
                return copy
            }
            batches.append(Batch(index: batches.count + 1, sources: reindexed, totalBytes: currentBytes))
            current.removeAll(keepingCapacity: true)
            currentBytes = 0
        }

        for passage in expanded {
            let size = passage.excerpt.utf8.count
            if !current.isEmpty && currentBytes + size > budget {
                flush()
            }
            current.append(passage)
            currentBytes += size
        }
        flush()
        return batches
    }

    static func estimatedBatchCount(forTotalBytes totalBytes: Int, batchByteBudget: Int = defaultBatchByteBudget) -> Int {
        guard totalBytes > 0 else { return 0 }
        let budget = max(1_024, batchByteBudget)
        return max(1, (totalBytes + budget - 1) / budget)
    }

    @MainActor
    static func mergeAndDeduplicateRows(
        _ batchCellGroups: [[ModelWorkshop.ExtractCell]],
        columns: [String],
        maxRows: Int = maximumMergedRows
    ) -> [ModelWorkshop.ExtractCell] {
        struct RowBucket {
            var cellsByColumn: [String: ModelWorkshop.ExtractCell]
            var citationCount: Int
        }

        var orderedFingerprints: [String] = []
        var bucketsByFingerprint: [String: RowBucket] = [:]

        for batchCells in batchCellGroups {
            let grouped = Dictionary(grouping: batchCells, by: \.row)
            for rowIndex in grouped.keys.sorted() {
                let rowCells = grouped[rowIndex] ?? []
                let byColumn = Dictionary(rowCells.map { ($0.column, $0) }, uniquingKeysWith: { first, _ in first })
                let normalizedValues = columns.map { col in
                    (byColumn[col]?.value ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                }
                guard normalizedValues.contains(where: { !$0.isEmpty }) else { continue }
                let fingerprint = normalizedValues.joined(separator: "\u{1F}")
                let citationCount = rowCells.filter { $0.source != nil }.count
                if let existing = bucketsByFingerprint[fingerprint] {
                    if citationCount > existing.citationCount {
                        bucketsByFingerprint[fingerprint] = RowBucket(cellsByColumn: byColumn, citationCount: citationCount)
                    }
                } else {
                    guard orderedFingerprints.count < maxRows else { break }
                    orderedFingerprints.append(fingerprint)
                    bucketsByFingerprint[fingerprint] = RowBucket(cellsByColumn: byColumn, citationCount: citationCount)
                }
            }
        }

        var merged: [ModelWorkshop.ExtractCell] = []
        merged.reserveCapacity(orderedFingerprints.count * columns.count)
        for (idx, fp) in orderedFingerprints.enumerated() {
            guard let bucket = bucketsByFingerprint[fp] else { continue }
            let newRowNumber = idx + 1
            for col in columns {
                if let cell = bucket.cellsByColumn[col] {
                    merged.append(ModelWorkshop.ExtractCell(
                        id: cell.id,
                        value: cell.value,
                        column: col,
                        row: newRowNumber,
                        source: cell.source
                    ))
                } else {
                    merged.append(ModelWorkshop.ExtractCell(
                        value: "",
                        column: col,
                        row: newRowNumber,
                        source: nil
                    ))
                }
            }
        }
        return merged
    }
}
