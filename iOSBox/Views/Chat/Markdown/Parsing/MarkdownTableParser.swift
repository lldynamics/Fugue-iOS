import Foundation

/// Pure GFM table parser with column, row, and total cell budgets plus bounded fallback for oversized tables.
enum MarkdownTableParser {
    static let maximumTableColumns = 24
    static let maximumTableRows = 128
    static let maximumFallbackPreviewBytes = 16_000

    static func parseTable(
        lines: [String],
        from start: Int,
        remainingCells: Int
    ) -> (block: MarkdownBlock, nextIndex: Int, cellCount: Int)? {
        guard start + 1 < lines.count else { return nil }
        let headerLine = lines[start].trimmingCharacters(in: .whitespaces)
        guard headerLine.contains("|"),
              let alignments = parseDelimiterRow(lines[start + 1].trimmingCharacters(in: .whitespaces)) else {
            return nil
        }
        let header = splitRow(headerLine)
        guard header.count == alignments.count, header.count >= 1 else { return nil }

        var rows: [[String]] = []
        var columns = header.count
        var oversized = columns > maximumTableColumns || columns > remainingCells
        var index = start + 2
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed.contains("|") else { break }
            if !oversized {
                let row = splitRow(trimmed)
                columns = max(columns, row.count)
                oversized = columns > maximumTableColumns
                    || rows.count >= maximumTableRows
                    || columns * (rows.count + 2) > remainingCells
                if !oversized { rows.append(row) }
            }
            index += 1
        }
        if oversized {
            var preview = ""
            for line in lines[start..<index] {
                let remaining = maximumFallbackPreviewBytes - preview.utf8.count
                guard remaining > 1 else { break }
                preview += String(decoding: line.utf8.prefix(remaining - 1), as: UTF8.self) + "\n"
            }
            return (.codeBlock(language: "", code: preview), index, 0)
        }
        return (.table(MarkdownTable(header: header, alignments: alignments, rows: rows)), index, columns * (rows.count + 1))
    }

    static func parseDelimiterRow(_ line: String) -> [MarkdownTable.Alignment]? {
        guard line.contains("-") else { return nil }
        let cells = splitRow(line)
        guard !cells.isEmpty else { return nil }
        var result: [MarkdownTable.Alignment] = []
        for cell in cells {
            let starts = cell.hasPrefix(":")
            let ends = cell.hasSuffix(":")
            let dashes = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard dashes.count >= 1, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            result.append(starts && ends ? .center : (ends ? .trailing : .leading))
        }
        return result
    }

    static func splitRow(_ line: String) -> [String] {
        var content = Substring(line)
        if content.hasPrefix("|") { content = content.dropFirst() }
        if content.hasSuffix("|") && !content.hasSuffix("\\|") { content = content.dropLast() }

        var cells: [String] = []
        var current = ""
        var escaping = false
        for char in content {
            if escaping {
                current.append(char == "|" ? "|" : "\\\(char)")
                escaping = false
            } else if char == "\\" {
                escaping = true
            } else if char == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                if cells.count > maximumTableColumns { return cells }
                current = ""
            } else {
                current.append(char)
            }
        }
        if escaping { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }
}
