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
              let delimiters = parseDelimiterRow(lines[start + 1].trimmingCharacters(in: .whitespaces)) else {
            return nil
        }
        let header = splitRow(headerLine)
        guard header.count == delimiters.count, header.count >= 1 else { return nil }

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
            let source = lines[start..<index]
            var preview = ""
            for line in source {
                let separator = preview.isEmpty ? "" : "\n"
                let remaining = maximumFallbackPreviewBytes - preview.utf8.count - separator.utf8.count
                if line.utf8.count > remaining {
                    // Preserve original rows for copy and lazy full-text viewing. Prefer
                    // a complete row boundary, even when a cell is a single huge line.
                    if preview.isEmpty {
                        for character in line {
                            guard preview.utf8.count + character.utf8.count <= maximumFallbackPreviewBytes else { break }
                            preview.append(character)
                        }
                    }
                    return (.tablePreview(lines: Array(source), preview: preview), index, 0)
                }
                preview += separator + line
            }
            return (.codeBlock(language: "", code: preview), index, 0)
        }
        let alignments = delimiters.enumerated().map { column, explicit in
            explicit ?? inferredAlignment(column: column, rows: rows)
        }
        return (.table(MarkdownTable(header: header, alignments: alignments, rows: rows)), index, columns * (rows.count + 1))
    }

    // Resolve once while parsing. Missing or empty cells do not disqualify a numeric column.
    private static func inferredAlignment(column: Int, rows: [[String]]) -> MarkdownTable.Alignment {
        var hasNumber = false
        for row in rows where column < row.count && !row[column].isEmpty {
            guard Double(row[column])?.isFinite == true else { return .leading }
            hasNumber = true
        }
        return hasNumber ? .trailing : .leading
    }

    private static func parseDelimiterRow(_ line: String) -> [MarkdownTable.Alignment?]? {
        guard line.contains("-") else { return nil }
        let cells = splitRow(line)
        guard !cells.isEmpty else { return nil }
        var result: [MarkdownTable.Alignment?] = []
        for cell in cells {
            let starts = cell.hasPrefix(":")
            let ends = cell.hasSuffix(":")
            let dashes = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard dashes.count >= 1, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            switch (starts, ends) {
            case (true, true): result.append(.center)
            case (true, false): result.append(.leading)
            case (false, true): result.append(.trailing)
            case (false, false): result.append(nil)
            }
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
