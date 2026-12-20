import Foundation

/// Extracts slide body text and speaker notes from PresentationML (.pptx) packages.
public enum PptxManuscriptExtractor {
    public static func extract(
        from package: OOXMLPackageReader,
        title: String,
        requiresManifest: Bool
    ) throws -> BookManuscript {
        if requiresManifest && !package.contains("ppt/presentation.xml") {
            throw BookImportError.invalidBook
        }

        let presentationRels: [String: OOXMLRelationshipEntry] = try package.readOptional("ppt/_rels/presentation.xml.rels").map { data in
            var map: [String: OOXMLRelationshipEntry] = [:]
            for rel in try OOXMLBoundedXMLParser.parseRels(data, basePart: "ppt/presentation.xml") {
                map[rel.id] = rel
            }
            return map
        } ?? [:]

        let presentation = try package.readOptional("ppt/presentation.xml")
        let orderedRelIds = try presentation.map {
            try parsePresentationSlideRelIds($0)
        } ?? []

        var slidePaths = orderedRelIds.compactMap { presentationRels[$0]?.target }
        if presentation == nil {
            slidePaths = package.entryPaths.compactMap { path -> (Int, String)? in
                guard let num = OOXMLPackageReader.trailingNumber(matching: "^ppt/slides/slide(\\d+)\\.xml$", in: path) else {
                    return nil
                }
                return (num, path)
            }
            .sorted { $0.0 < $1.0 }
            .map { $0.1 }
        }
        guard !slidePaths.isEmpty else { throw BookImportError.noText }
        guard slidePaths.count <= BookManuscript.maximumChapters else { throw BookImportError.textLimit }

        var chapters: [BookChapter] = []
        var totalBytes = 0

        for (index, slidePath) in slidePaths.enumerated() {
            try Task.checkCancellation()
            guard let slideBytes = try package.readOptional(slidePath) else { continue }
            let remainingAfterSlide = max(0, BookManuscript.maximumTextBytes - totalBytes)
            let slideBody = try parsePresentationTextXML(slideBytes, ignoreSlideNumbers: false, maxOutputBytes: remainingAfterSlide)

            let slideDir = slidePath.contains("/") ? String(slidePath[..<slidePath.lastIndex(of: "/")!]) : ""
            let slideFile = slidePath.split(separator: "/").last.map(String.init) ?? slidePath
            let relsPath = slideDir.isEmpty ? "_rels/\(slideFile).rels" : "\(slideDir)/_rels/\(slideFile).rels"
            let noteTarget = try package.readOptional(relsPath).flatMap { data in
                try OOXMLBoundedXMLParser.parseRels(data, basePart: slidePath).first {
                    $0.type.lowercased().hasSuffix("/notesslide")
                }?.target
            }

            let remainingForNotes = max(0, BookManuscript.maximumTextBytes - totalBytes - slideBody.utf8.count)
            let notesText = try noteTarget.flatMap { target in
                try package.readOptional(target).map {
                    try parsePresentationTextXML($0, ignoreSlideNumbers: true, maxOutputBytes: remainingForNotes)
                }
            } ?? ""

            var combined = slideBody
            if !notesText.isEmpty {
                if !combined.isEmpty { combined += "\n\n" }
                combined += String(localized: "[备注] ") + notesText
            }
            combined = combined.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !combined.isEmpty else { continue }

            let chapterTitle = String(localized: "第 \(index + 1) 页")
            let added = chapterTitle.utf8.count + combined.utf8.count
            guard added <= BookManuscript.maximumTextBytes - totalBytes else { throw BookImportError.textLimit }
            totalBytes += added
            chapters.append(BookChapter(title: chapterTitle, text: combined))
        }

        guard !chapters.isEmpty else { throw BookImportError.noText }
        return BookManuscript(title: title, chapters: chapters)
    }

    public static func parsePresentationSlideRelIds(_ data: Data) throws -> [String] {
        var ids: [String] = []
        var elementCount = 0
        let control = OOXMLParseControl()
        try OOXMLBoundedXMLParser.parse(data, control: control) { name, attrs in
            elementCount += 1
            guard elementCount <= OOXMLPackageLimits.maxWordElements else { control.abort(with: .textLimit); return }
            if name == "sldid", let id = attrs["r:id"] ?? attrs.first(where: { $0.key.hasSuffix(":id") })?.value {
                guard ids.count < BookManuscript.maximumChapters else { control.abort(with: .textLimit); return }
                ids.append(id)
            }
        }
        return ids
    }

    public static func parsePresentationTextXML(
        _ data: Data,
        ignoreSlideNumbers: Bool,
        maxOutputBytes: Int = BookManuscript.maximumTextBytes
    ) throws -> String {
        var paragraphs: [String] = []
        var inPara = false
        var inText = false
        var suppressedFieldDepth = 0
        var buf = ""
        var elementCount = 0
        var textBytes = 0
        var outputBytes = 0
        let control = OOXMLParseControl()

        try OOXMLBoundedXMLParser.parse(
            data,
            control: control,
            onStart: { name, attrs in
                elementCount += 1
                guard elementCount <= OOXMLPackageLimits.maxWordElements else { control.abort(with: .textLimit); return }
                switch name {
                case "p":
                    inPara = true
                    buf = ""
                case "fld":
                    if inPara && ignoreSlideNumbers && OOXMLBoundedXMLParser.attr(attrs, "type")?.lowercased() == "slidenum" {
                        suppressedFieldDepth += 1
                    }
                case "t":
                    if inPara && suppressedFieldDepth == 0 { inText = true }
                case "br":
                    if inPara && suppressedFieldDepth == 0 {
                        guard 1 <= maxOutputBytes - textBytes else { control.abort(with: .textLimit); return }
                        textBytes += 1
                        buf.append("\n")
                    }
                case "tab":
                    if inPara && suppressedFieldDepth == 0 {
                        guard 1 <= maxOutputBytes - textBytes else { control.abort(with: .textLimit); return }
                        textBytes += 1
                        buf.append(" ")
                    }
                default: break
                }
            },
            onChars: { str in
                if inPara && inText && suppressedFieldDepth == 0 {
                    let bytes = str.utf8.count
                    guard bytes <= maxOutputBytes - textBytes else { control.abort(with: .textLimit); return }
                    textBytes += bytes
                    buf += str
                }
            },
            onEnd: { name in
                switch name {
                case "t": inText = false
                case "fld": if suppressedFieldDepth > 0 { suppressedFieldDepth -= 1 }
                case "p":
                    let clean = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        let bytes = clean.utf8.count + (paragraphs.isEmpty ? 0 : 1)
                        guard bytes <= maxOutputBytes - outputBytes else { control.abort(with: .textLimit); return }
                        outputBytes += bytes
                        paragraphs.append(clean)
                    }
                    inPara = false
                    inText = false
                default: break
                }
            }
        )
        return paragraphs.joined(separator: "\n")
    }
}
