import Foundation

/// Public facade for parsing Office Open XML documents (.docx, .xlsx, .pptx) securely inside
/// an isolated ZIP + XMLParser pass without executing macros, external DTDs, or external entities.
public enum OfficeDocumentReader {
    public static let supportedExtensions: Set<String> = ["docx", "xlsx", "pptx"]
    public static let legacyBinaryExtensions: Set<String> = ["doc", "xls", "ppt"]

    public static func extractText(
        from data: Data,
        ext: String,
        fallbackTitle: String,
        maxCharacters: Int = 80_000
    ) throws -> String {
        let manuscript = try extractChapters(from: data, ext: ext, fallbackTitle: fallbackTitle, requiresManifest: true)
        let body: String
        if manuscript.chapters.count == 1,
           manuscript.chapters[0].title == "正文" || manuscript.chapters[0].title == "Content" {
            body = manuscript.chapters[0].text
        } else {
            body = manuscript.chapters
                .map { "--- \($0.title) ---\n\($0.text)" }
                .joined(separator: "\n\n")
        }
        guard body.count > maxCharacters else { return body }
        let prefix = body.prefix(maxCharacters)
        return String(localized: "\(prefix)\n\n...[文档内容较长，已截取前 \(maxCharacters) 个字符]...")
    }

    public static func extractChapters(
        from data: Data,
        ext: String,
        fallbackTitle: String,
        requiresManifest: Bool = false
    ) throws -> BookManuscript {
        try Task.checkCancellation()
        guard !data.isEmpty else { throw BookImportError.invalidBook }
        let lowerExt = ext.lowercased()
        guard supportedExtensions.contains(lowerExt) else { throw BookImportError.fileType }

        let package = try OOXMLPackageReader(data: data)

        let cleanTitle = String(
            fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(300)
        )
        let resolvedTitle = cleanTitle.isEmpty ? String(localized: "未命名文档") : cleanTitle

        switch lowerExt {
        case "docx":
            return try DocxManuscriptExtractor.extract(from: package, title: resolvedTitle)
        case "xlsx":
            return try XlsxManuscriptExtractor.extract(from: package, title: resolvedTitle, requiresManifest: requiresManifest)
        case "pptx":
            return try PptxManuscriptExtractor.extract(from: package, title: resolvedTitle, requiresManifest: requiresManifest)
        default:
            throw BookImportError.fileType
        }
    }

    public static func resolvePackagePath(_ target: String, relativeTo basePart: String) -> String? {
        OOXMLPackageReader.resolvePackagePath(target, relativeTo: basePart)
    }
}
