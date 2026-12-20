import Foundation

/// Extracts headings, paragraphs, tables, and footnotes from WordprocessingML (.docx) packages
/// while ignoring tracked deletions and moved-from ranges.
public enum DocxManuscriptExtractor {
    public static func extract(from package: OOXMLPackageReader, title: String) throws -> BookManuscript {
        let mainPath: String
        if let rootRelsData = try package.readOptional("_rels/.rels") {
            let rootRels = try OOXMLBoundedXMLParser.parseRels(rootRelsData, basePart: "")
            guard let relationship = rootRels.first(where: { $0.type.lowercased().hasSuffix("/officedocument") }) else {
                throw BookImportError.invalidBook
            }
            mainPath = relationship.target
        } else {
            mainPath = "word/document.xml"
        }

        let mainText = try parseWordXML(try package.readRequired(mainPath))
        let docDir = mainPath.contains("/") ? String(mainPath[..<mainPath.lastIndex(of: "/")!]) : ""
        let notesPath = docDir.isEmpty ? "footnotes.xml" : "\(docDir)/footnotes.xml"
        let notesPrefix = String(localized: "[脚注]\n")
        let notesBudget = max(0, BookManuscript.maximumTextBytes - mainText.utf8.count - notesPrefix.utf8.count - (mainText.isEmpty ? 0 : 2))
        let notesText = try package.readOptional(notesPath).map { try parseWordXML($0, maxOutputBytes: notesBudget) } ?? ""

        var combined = mainText
        if !notesText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !combined.isEmpty { combined += "\n\n" }
            combined += notesPrefix + notesText
        }
        combined = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !combined.isEmpty else { throw BookImportError.noText }
        guard combined.utf8.count <= BookManuscript.maximumTextBytes else { throw BookImportError.textLimit }
        let chapters: [BookChapter]
        do {
            chapters = try BookChapterSplitter.splitChapters(combined)
        } catch BookImportError.noText {
            chapters = [BookChapter(title: title, text: combined)]
        }
        return BookManuscript(title: title, chapters: chapters)
    }

    public static func parseWordXML(_ data: Data, maxOutputBytes: Int = BookManuscript.maximumTextBytes) throws -> String {
        var lines: [String] = []
        var tableDepth = 0
        var deletedDepth = 0
        var inParagraph = false
        var inTextRun = false
        var headingLevel = 0
        var paragraphBuf = ""
        var parents: [(text: String, heading: Int, inRun: Bool, cellDepth: Int)] = []
        var rowCellsStack: [[String]] = []
        var cellBufStack: [String] = []
        var elementCount = 0
        var textBytes = 0
        var outputBytes = 0
        let control = OOXMLParseControl()

        func appendText(_ text: String) {
            let bytes = text.utf8.count
            guard bytes <= maxOutputBytes - textBytes else { control.abort(with: .textLimit); return }
            textBytes += bytes
            paragraphBuf += text
        }

        func appendLine(_ text: String) {
            let bytes = text.utf8.count + (lines.isEmpty ? 0 : 2)
            guard bytes <= maxOutputBytes - outputBytes else { control.abort(with: .textLimit); return }
            outputBytes += bytes
            lines.append(text)
        }

        try OOXMLBoundedXMLParser.parse(
            data,
            control: control,
            onStart: { name, attrs in
                elementCount += 1
                guard elementCount <= OOXMLPackageLimits.maxWordElements else { control.abort(with: .textLimit); return }
                if name == "del" || name == "movefrom" { deletedDepth += 1 }
                guard deletedDepth == 0 else { return }
                switch name {
                case "tbl": tableDepth += 1
                case "tr":
                    if tableDepth > 0 { rowCellsStack.append([]) }
                case "tc":
                    if tableDepth > 0 { cellBufStack.append("") }
                case "p":
                    if inParagraph { parents.append((paragraphBuf, headingLevel, inTextRun, cellBufStack.count)) }
                    inTextRun = false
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
                    if inParagraph { appendText("\n") }
                case "tab":
                    if inParagraph { appendText(" ") }
                default: break
                }
            },
            onChars: { str in
                if deletedDepth == 0 && inParagraph && inTextRun { appendText(str) }
            },
            onEnd: { name in
                if name == "del" || name == "movefrom" { deletedDepth -= 1; return }
                guard deletedDepth == 0 else { return }
                switch name {
                case "t": inTextRun = false
                case "p":
                    let rawPara = paragraphBuf.trimmingCharacters(in: .whitespacesAndNewlines)
                    let parent = parents.popLast()
                    if let parent, parent.cellDepth == cellBufStack.count {
                        paragraphBuf = parent.text
                        headingLevel = parent.heading
                        inTextRun = parent.inRun
                        if !rawPara.isEmpty {
                            if !paragraphBuf.isEmpty { appendText("\n") }
                            paragraphBuf += rawPara // Already charged to textBytes in onChars.
                            appendText("\n")
                        }
                        return
                    }
                    if !rawPara.isEmpty {
                        if !cellBufStack.isEmpty {
                            let collapsed = OOXMLBoundedXMLParser.collapseWhitespace(rawPara)
                            let idx = cellBufStack.count - 1
                            if !cellBufStack[idx].isEmpty { cellBufStack[idx] += "; " }
                            cellBufStack[idx] += collapsed
                        } else if (1...6).contains(headingLevel) {
                            let collapsed = OOXMLBoundedXMLParser.collapseWhitespace(rawPara)
                            let hashes = String(repeating: "#", count: min(headingLevel, 4))
                            appendLine("\(hashes) \(collapsed)")
                        } else {
                            appendLine(rawPara)
                        }
                    }
                    inParagraph = parent != nil
                    inTextRun = parent?.inRun ?? false
                    headingLevel = parent?.heading ?? 0
                    paragraphBuf = parent?.text ?? ""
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
                            appendLine(formattedRow)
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

    public static func parseWordHeadingLevel(_ style: String) -> Int? {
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
