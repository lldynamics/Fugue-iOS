import Foundation

/// Extracts headings, paragraphs, tables, and footnotes from WordprocessingML (.docx) packages
/// while ignoring tracked deletions and moved-from ranges.
enum DocxManuscriptExtractor {
    static func extract(from package: OOXMLPackageReader, title: String) throws -> BookManuscript {
        let rootRels = try package.readOptional("_rels/.rels").map {
            try OOXMLBoundedXMLParser.parseRels($0, basePart: "")
        } ?? []
        let mainPath = rootRels.first {
            $0.type.lowercased().hasSuffix("/officedocument")
        }?.target ?? "word/document.xml"

        let mainText = try parseWordXML(try package.readRequired(mainPath))
        let docDir = mainPath.contains("/") ? String(mainPath[..<mainPath.lastIndex(of: "/")!]) : ""
        let notesPath = docDir.isEmpty ? "footnotes.xml" : "\(docDir)/footnotes.xml"
        let notesText = try package.readOptional(notesPath).map { try parseWordXML($0) } ?? ""

        var combined = mainText
        if !notesText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !combined.isEmpty { combined += "\n\n" }
            combined += String(localized: "[脚注]\n") + notesText
        }
        combined = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !combined.isEmpty else { throw BookImportError.noText }
        guard combined.utf8.count <= BookManuscript.maximumTextBytes else { throw BookImportError.textLimit }
        let chapters: [BookChapter]
        do {
            chapters = try BookImporter.splitChapters(combined)
        } catch BookImportError.noText {
            chapters = [BookChapter(title: title, text: combined)]
        }
        return BookManuscript(title: title, chapters: chapters)
    }

    static func parseWordXML(_ data: Data) throws -> String {
        var lines: [String] = []
        var tableDepth = 0
        var deletedDepth = 0
        var inParagraph = false
        var inTextRun = false
        var headingLevel = 0
        var paragraphBuf = ""
        var rowCellsStack: [[String]] = []
        var cellBufStack: [String] = []

        try OOXMLBoundedXMLParser.parse(
            data,
            onStart: { name, attrs in
                if name == "del" || name == "movefrom" { deletedDepth += 1 }
                guard deletedDepth == 0 else { return }
                switch name {
                case "tbl": tableDepth += 1
                case "tr":
                    if tableDepth > 0 { rowCellsStack.append([]) }
                case "tc":
                    if tableDepth > 0 { cellBufStack.append("") }
                case "p":
                    inParagraph = true
                    headingLevel = 0
                    paragraphBuf = ""
                case "pstyle":
                    if inParagraph, let rawStyle = OOXMLBoundedXMLParser.attr(attrs, "val")?.trimmingCharacters(in: .whitespacesAndNewlines) {
                        if let level = parseWordHeadingLevel(rawStyle) { headingLevel = level }
                    }
                case "t":
                    if inParagraph { inTextRun = true }
                case "br":
                    if inParagraph { paragraphBuf.append("\n") }
                case "tab":
                    if inParagraph { paragraphBuf.append(" ") }
                default: break
                }
            },
            onChars: { str in
                if deletedDepth == 0 && inParagraph && inTextRun { paragraphBuf += str }
            },
            onEnd: { name in
                if name == "del" || name == "movefrom" { deletedDepth -= 1; return }
                guard deletedDepth == 0 else { return }
                switch name {
                case "t": inTextRun = false
                case "p":
                    let rawPara = paragraphBuf.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rawPara.isEmpty {
                        let collapsed = rawPara.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                        if !cellBufStack.isEmpty {
                            let idx = cellBufStack.count - 1
                            if !cellBufStack[idx].isEmpty { cellBufStack[idx] += "; " }
                            cellBufStack[idx] += collapsed
                        } else if (1...6).contains(headingLevel) {
                            let hashes = String(repeating: "#", count: min(headingLevel, 4))
                            lines.append("\(hashes) \(collapsed)")
                        } else {
                            lines.append(rawPara)
                        }
                    }
                    inParagraph = false
                    inTextRun = false
                    paragraphBuf = ""
                case "tc":
                    if let finishedCell = cellBufStack.popLast() {
                        let cleanCell = finishedCell.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !rowCellsStack.isEmpty {
                            rowCellsStack[rowCellsStack.count - 1].append(cleanCell)
                        }
                    }
                case "tr":
                    if let row = rowCellsStack.popLast(), row.contains(where: { !$0.isEmpty }) {
                        let formattedRow = row.joined(separator: " | ")
                        if !cellBufStack.isEmpty {
                            let parentIdx = cellBufStack.count - 1
                            if !cellBufStack[parentIdx].isEmpty { cellBufStack[parentIdx] += "; " }
                            cellBufStack[parentIdx] += formattedRow
                        } else {
                            lines.append(formattedRow)
                        }
                    }
                case "tbl":
                    if tableDepth > 0 { tableDepth -= 1 }
                default: break
                }
            }
        )
        return lines.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseWordHeadingLevel(_ style: String) -> Int? {
        let lower = style.lowercased()
        if lower.hasPrefix("heading") {
            let suffix = lower.dropFirst("heading".count).trimmingCharacters(in: .whitespaces)
            if let lvl = Int(suffix), (1...6).contains(lvl) { return lvl }
        }
        if style.hasPrefix("标题") {
            let suffix = style.dropFirst("标题".count).trimmingCharacters(in: .whitespaces)
            if let lvl = Int(suffix), (1...6).contains(lvl) { return lvl }
        }
        if let lvl = Int(lower), (1...6).contains(lvl) { return lvl }
        return nil
    }
}
