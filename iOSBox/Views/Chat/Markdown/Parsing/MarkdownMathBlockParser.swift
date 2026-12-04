import Foundation

/// Pure display-math block parser supporting `$$...$$` and `\[...\]` blocks with line and byte bounds.
enum MarkdownMathBlockParser {
    static let maximumBlockLines = 128
    static let maximumBlockBytes = 8_000

    static func parseMathBlock(lines: [String], from start: Int) -> (tex: String, nextIndex: Int)? {
        let first = lines[start].trimmingCharacters(in: .whitespaces)
        let delimiters: [(open: String, close: String)] = [("$$", "$$"), ("\\[", "\\]")]

        for (open, close) in delimiters where first.hasPrefix(open) {
            let afterOpen = String(first.dropFirst(open.count))
            if afterOpen.hasSuffix(close), afterOpen.count >= close.count {
                let tex = String(afterOpen.dropLast(close.count)).trimmingCharacters(in: .whitespaces)
                if !tex.isEmpty { return (tex, start + 1) }
            }
            var body: [String] = afterOpen.trimmingCharacters(in: .whitespaces).isEmpty ? [] : [afterOpen]
            var index = start + 1
            var bytes = afterOpen.utf8.count
            while index < lines.count && index - start <= maximumBlockLines {
                bytes += lines[index].utf8.count + 1
                guard bytes <= maximumBlockBytes else { return nil }
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                if trimmed.hasSuffix(close) {
                    let lastPart = String(trimmed.dropLast(close.count))
                    if !lastPart.trimmingCharacters(in: .whitespaces).isEmpty { body.append(lastPart) }
                    return (body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), index + 1)
                }
                body.append(lines[index])
                index += 1
            }
            if afterOpen.trimmingCharacters(in: .whitespaces).isEmpty {
                return (body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), index)
            }
        }
        return nil
    }
}
