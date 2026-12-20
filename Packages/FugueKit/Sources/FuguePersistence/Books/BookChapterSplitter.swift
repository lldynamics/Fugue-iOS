import Foundation

public enum BookChapterSplitter {
    private static let chapterHeadingRegex = try! NSRegularExpression(
        pattern: #"^(?:#{1,4}\s+\S|第[〇零一二三四五六七八九十百千万两\d壹贰叁肆伍陆柒捌玖拾佰仟]+[章节回卷部篇]|(?:chapter|part|book)\s+(?:\d+|[ivxlcdm]+|one|two|three|four|five|six|seven|eight|nine|ten)\b|序章$|楔子$|尾声$|后记$)"#,
        options: .caseInsensitive
    )

    public static func splitChapters(_ text: String) throws -> [BookChapter] {
        let heading = chapterHeadingRegex
        var result: [BookChapter] = []
        var title = String(localized: "正文")
        var body = ""
        func flush() {
            let cleaned = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { result.append(BookChapter(title: title, text: cleaned)) }
            body.removeAll(keepingCapacity: true)
        }
        var start = text.startIndex
        while start < text.endIndex {
            try Task.checkCancellation()
            let end = text[start...].firstIndex(where: \.isNewline) ?? text.endIndex
            let raw = text[start..<end]
            start = end == text.endIndex ? end : text.index(after: end)
            if raw.utf8.count <= 300 {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if heading.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    flush()
                    let stripped = line.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                    title = stripped.isEmpty ? (line.isEmpty ? String(localized: "正文") : line) : stripped
                    guard result.count < BookManuscript.maximumChapters else { throw BookImportError.textLimit }
                    continue
                }
            }
            body.append(contentsOf: raw)
            body.append("\n")
        }
        flush()
        guard !result.isEmpty else { throw BookImportError.noText }
        return result
    }
}
