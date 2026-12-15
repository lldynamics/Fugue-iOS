import Foundation

/// Extracts visible worksheets from SpreadsheetML (.xlsx) packages with strict shared-string
/// amplification byte budgets, column/row ceilings, and cached whitespace normalization.
public enum XlsxManuscriptExtractor {
    private struct WorkbookSheetSpec {
        let name: String
        let relId: String
    }

    public final class CleanedSharedStrings {
        public var values: [Int: String] = [:]
        public var remainingNormalizationBytes: Int
        public init(count _: Int, normalizationByteBudget: Int = 48 * 1024 * 1024) {
            remainingNormalizationBytes = max(0, normalizationByteBudget)
        }
    }

    public static func extract(
        from package: OOXMLPackageReader,
        title: String,
        requiresManifest: Bool
    ) throws -> BookManuscript {
        if requiresManifest && !package.contains("xl/workbook.xml") {
            throw BookImportError.invalidBook
        }

        let sharedStrings = try package.readOptional("xl/sharedStrings.xml").map { try parseSharedStrings($0) } ?? []
        let workbookRels = try package.readOptional("xl/_rels/workbook.xml.rels").map {
            Dictionary(
                try OOXMLBoundedXMLParser.parseRels($0, basePart: "xl/workbook.xml").map { ($0.id, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
        } ?? [:]
        let workbook = try package.readOptional("xl/workbook.xml")
        let declaredSheets = try workbook.map { try parseWorkbookSheets($0) } ?? []

        var sheetTargets: [(name: String, path: String)] = declaredSheets.compactMap { sheet in
            workbookRels[sheet.relId].map { (sheet.name, $0.target) }
        }
        if workbook == nil {
            sheetTargets = package.entryPaths.compactMap { path -> (Int, String, String)? in
                guard let num = OOXMLPackageReader.trailingNumber(matching: "^xl/worksheets/sheet(\\d+)\\.xml$", in: path) else {
                    return nil
                }
                return (num, String(localized: "工作表 \(num)"), path)
            }
            .sorted { $0.0 < $1.0 }
            .map { ($0.1, $0.2) }
        }
        guard !sheetTargets.isEmpty else { throw BookImportError.noText }

        var chapters: [BookChapter] = []
        var totalBytes = 0
        let cleanedSharedStrings = CleanedSharedStrings(count: sharedStrings.count)
        for (sheetName, path) in sheetTargets.prefix(OOXMLPackageLimits.maxSheets) {
            try Task.checkCancellation()
            guard let sheetBytes = try package.readOptional(path) else { continue }
            let cleanSheetName = String(
                sheetName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)
            )
            let chapterTitle = cleanSheetName.isEmpty ? String(localized: "工作表") : cleanSheetName
            let remainingSheetBudget = BookManuscript.maximumTextBytes - totalBytes - chapterTitle.utf8.count
            guard remainingSheetBudget > 0 else { throw BookImportError.textLimit }
            let sheetText = try parseWorksheetXML(
                sheetBytes,
                sharedStrings: sharedStrings,
                cleanedSharedStrings: cleanedSharedStrings,
                maxOutputBytes: remainingSheetBudget
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sheetText.isEmpty else { continue }
            let added = chapterTitle.utf8.count + sheetText.utf8.count
            guard added <= BookManuscript.maximumTextBytes - totalBytes else { throw BookImportError.textLimit }
            totalBytes += added
            chapters.append(BookChapter(title: chapterTitle, text: sheetText))
        }
        guard !chapters.isEmpty else { throw BookImportError.noText }
        return BookManuscript(title: title, chapters: chapters)
    }

    public static func parseSharedStrings(_ data: Data) throws -> [String] {
        var list: [String] = []
        var inSi = false
        var inPhonetic = false
        var inText = false
        var buf = ""
        let control = OOXMLParseControl()

        try OOXMLBoundedXMLParser.parse(
            data,
            control: control,
            onStart: { name, _ in
                switch name {
                case "si": inSi = true; buf = ""
                case "rph": if inSi { inPhonetic = true }
                case "t": if inSi && !inPhonetic { inText = true }
                default: break
                }
            },
            onChars: { str in
                if inSi && !inPhonetic && inText { buf += str }
            },
            onEnd: { name in
                switch name {
                case "t": inText = false
                case "rph": inPhonetic = false
                case "si":
                    guard list.count < OOXMLPackageLimits.maxSharedStrings else {
                        control.abort(with: .textLimit)
                        return
                    }
                    list.append(buf)
                    inSi = false
                    inText = false
                default: break
                }
            }
        )
        return list
    }

    private static func parseWorkbookSheets(_ data: Data) throws -> [WorkbookSheetSpec] {
        var sheets: [WorkbookSheetSpec] = []
        try OOXMLBoundedXMLParser.parse(data) { name, attrs in
            guard name == "sheet", (OOXMLBoundedXMLParser.attr(attrs, "state") ?? "visible").lowercased() == "visible" else { return }
            let sheetName = OOXMLBoundedXMLParser.attr(attrs, "name") ?? ""
            guard let relId = OOXMLBoundedXMLParser.attr(attrs, "id") else { return }
            sheets.append(WorkbookSheetSpec(name: sheetName, relId: relId))
        }
        return sheets
    }

    public static func parseWorksheetXML(
        _ data: Data,
        sharedStrings: [String],
        cleanedSharedStrings: CleanedSharedStrings,
        maxOutputBytes: Int = BookManuscript.maximumTextBytes
    ) throws -> String {
        let maxRowsPerSheet = OOXMLPackageLimits.maxRowsPerSheet
        let maxColsPerRow = OOXMLPackageLimits.maxColsPerRow

        var rows: [String] = []
        var materializedBytes = 0
        var currentRowBytes = 0
        var inRow = false
        var rowLimitHit = false
        var currentRow: [(Int, String)] = []
        var nextCol = 0

        var inCell = false
        var cellCol = 0
        var cellType = ""
        var inValue = false
        var inInlineText = false
        var valBuf = ""

        let control = OOXMLParseControl()
        try OOXMLBoundedXMLParser.parse(
            data,
            control: control,
            onStart: { name, attrs in
                switch name {
                case "row":
                    if rows.count >= maxRowsPerSheet {
                        rowLimitHit = true
                        control.stopCleanly()
                        return
                    }
                    inRow = true
                    currentRow = []
                    currentRowBytes = 0
                    nextCol = 0
                case "c":
                    if inRow {
                        inCell = true
                        cellCol = parseColumnIndex(OOXMLBoundedXMLParser.attr(attrs, "r")) ?? nextCol
                        nextCol = min(cellCol + 1, maxColsPerRow + 1)
                        cellType = (OOXMLBoundedXMLParser.attr(attrs, "t") ?? "").lowercased()
                        valBuf = ""
                    }
                case "v":
                    if inCell && cellType != "inlinestr" {
                        inValue = true
                        valBuf = ""
                    }
                case "t":
                    if inCell && cellType == "inlinestr" {
                        inInlineText = true
                    }
                default: break
                }
            },
            onChars: { str in
                if inCell && (inValue || inInlineText) {
                    if str.utf8.count > maxOutputBytes - materializedBytes - currentRowBytes - valBuf.utf8.count {
                        control.abort(with: .textLimit)
                        return
                    }
                    valBuf += str
                }
            },
            onEnd: { name in
                switch name {
                case "v": inValue = false
                case "t": inInlineText = false
                case "c":
                    if inCell && cellCol >= 0 && cellCol < maxColsPerRow {
                        let raw = valBuf.trimmingCharacters(in: .whitespacesAndNewlines)
                        let clean: String
                        switch cellType {
                        case "s":
                            if let idx = Int(raw), sharedStrings.indices.contains(idx) {
                                if let cached = cleanedSharedStrings.values[idx] {
                                    clean = cached
                                } else {
                                    let rawShared = sharedStrings[idx]
                                    let inputBytes = rawShared.utf8.count
                                    if inputBytes > maxOutputBytes || inputBytes > cleanedSharedStrings.remainingNormalizationBytes {
                                        control.abort(with: .textLimit)
                                        return
                                    }
                                    cleanedSharedStrings.remainingNormalizationBytes -= inputBytes
                                    let normalized = normalizeCellText(rawShared)
                                    if cleanedSharedStrings.values.count < OOXMLPackageLimits.maxSharedStringCacheEntries {
                                        cleanedSharedStrings.values[idx] = normalized
                                    }
                                    clean = normalized
                                }
                            } else {
                                clean = ""
                            }
                        case "b":
                            if raw == "1" || raw.lowercased() == "true" { clean = "TRUE" }
                            else if raw.isEmpty { clean = "" }
                            else { clean = "FALSE" }
                        default:
                            clean = normalizeCellText(raw)
                        }
                        if !clean.isEmpty {
                            let cellUTF8 = clean.utf8.count + (currentRow.isEmpty ? 0 : 3)
                            if cellUTF8 > maxOutputBytes - materializedBytes - currentRowBytes {
                                control.abort(with: .textLimit)
                                return
                            }
                            currentRowBytes += cellUTF8
                            currentRow.append((cellCol, clean))
                        }
                    }
                    inCell = false
                    inValue = false
                    inInlineText = false
                case "row":
                    if inRow && !currentRow.isEmpty {
                        let maxCol = min(currentRow.map(\.0).max() ?? 0, maxColsPerRow - 1)
                        var dense = Array(repeating: "", count: maxCol + 1)
                        for (col, val) in currentRow where col <= maxCol {
                            dense[col] = val
                        }
                        let rowLine = dense.joined(separator: " | ")
                        let addedRowBytes = rowLine.utf8.count + (rows.isEmpty ? 0 : 1)
                        if addedRowBytes > maxOutputBytes - materializedBytes {
                            control.abort(with: .textLimit)
                            return
                        }
                        materializedBytes += addedRowBytes
                        rows.append(rowLine)
                    }
                    currentRow = []
                    currentRowBytes = 0
                    inRow = false
                default: break
                }
            }
        )
        if rowLimitHit {
            rows.append(String(localized: "…[工作表超过 \(maxRowsPerSheet) 行，已截断]…"))
        }
        return rows.joined(separator: "\n")
    }

    private static func normalizeCellText(_ text: String) -> String {
        OOXMLBoundedXMLParser.collapseWhitespace(text)
    }

    public static func parseColumnIndex(_ ref: String?) -> Int? {
        guard let clean = ref?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
        let maxColsPerRow = OOXMLPackageLimits.maxColsPerRow
        var acc = 0, hasLetter = false
        for scalar in clean.unicodeScalars {
            let base: UInt32
            if (65...90).contains(scalar.value) { base = 64 }
            else if (97...122).contains(scalar.value) { base = 96 }
            else { break }
            hasLetter = true
            if acc <= maxColsPerRow { acc = acc * 26 + Int(scalar.value - base) }
        }
        return (hasLetter && acc >= 1) ? acc - 1 : nil
    }
}
