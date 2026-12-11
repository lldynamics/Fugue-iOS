import Foundation

/// Produces short plain-text previews (conversation lists, widgets) from Markdown replies,
/// so list rows never show raw markup such as `**bold**`, `# Heading` or table pipes.
enum MarkdownPreviewText {
    private static let inlineRules: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            (#"!\[([^\]]*)\]\([^)]*\)"#, "$1"),          // images → alt text
            (#"\[([^\]]+)\]\([^)]*\)"#, "$1"),           // links → label
            (#"\*\*(.+?)\*\*"#, "$1"),                    // **bold**
            (#"__(.+?)__"#, "$1"),                        // __bold__
            (#"~~(.+?)~~"#, "$1"),                        // ~~strike~~
            (#"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])"#, "$1"), // *italic*
            (#"`([^`]+)`"#, "$1"),                         // `code`
            (#"</?[A-Za-z][A-Za-z0-9-]*(?:\s[^<>]*)?>"#, "")  // inline HTML / <think> tags
        ]
        return specs.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    private static let blockPrefix = try? NSRegularExpression(
        pattern: #"^(?:\s{0,3}(?:#{1,6}\s+|>\s?|[-*+]\s+(?:\[[ xX]\]\s+)?|\d{1,3}[.)]\s+))+"#
    )

    /// Strips Markdown syntax from a single line of text.
    static func strip(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        if let blockPrefix {
            text = blockPrefix.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""
            )
        }
        if text.hasPrefix("|") || text.hasSuffix("|") {
            text = text
                .split(separator: "|")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
        }
        for (regex, template) in inlineRules {
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template
            )
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func isStructuralLine(_ trimmed: String) -> Bool {
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        if compact.count >= 3, Set(compact).isSubset(of: ["-", "*", "_"]) { return true }   // horizontal rule
        if compact.hasPrefix("|"), Set(compact).isSubset(of: ["|", "-", ":"]) { return true } // table separator
        return false
    }

    /// First meaningful plain-text line of a Markdown document, skipping code fences,
    /// rules and table separators. Falls back to the first code line when nothing else exists.
    static func firstLine(of markdown: String) -> String {
        var inFence = false
        var firstCodeLine: String?
        for raw in markdown.split(whereSeparator: \.isNewline) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            if trimmed.isEmpty { continue }
            if inFence {
                if firstCodeLine == nil { firstCodeLine = trimmed }
                continue
            }
            if isStructuralLine(trimmed) { continue }
            let plain = strip(trimmed)
            if !plain.isEmpty { return plain }
        }
        return firstCodeLine ?? ""
    }
}
