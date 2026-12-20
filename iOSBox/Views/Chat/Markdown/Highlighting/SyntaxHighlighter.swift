import SwiftUI
import UIKit

/// Regex-based syntax highlighter with LRU `NSCache` and streaming/plain-text fast paths.
enum SyntaxHighlighter {
    private nonisolated(unsafe) static let cache: NSCache<NSString, MarkdownAttributedStringBox> = {
        let c = NSCache<NSString, MarkdownAttributedStringBox>()
        c.countLimit = 180
        c.totalCostLimit = 8 * 1024 * 1024
        return c
    }()

    private static let keywords: Set<String> = [
        "func", "let", "var", "struct", "class", "enum", "protocol", "extension", "import",
        "return", "if", "else", "switch", "case", "default", "break", "continue", "for", "while",
        "in", "guard", "async", "await", "try", "catch", "throw", "throws", "defer", "do",
        "private", "public", "internal", "fileprivate", "open", "static", "final", "override",
        "def", "from", "as", "with", "yield", "lambda", "pass", "raise", "const", "function",
        "export", "interface", "type", "true", "false", "nil", "null", "None", "self", "Self",
        "super", "init", "some", "any", "View", "fn", "pub", "mut", "impl", "match", "use",
        "SELECT", "FROM", "WHERE", "INSERT", "INTO", "UPDATE", "DELETE", "CREATE", "TABLE", "JOIN"
    ]

    private static let wordRegex = try? NSRegularExpression(pattern: "\\b[A-Za-z_][A-Za-z0-9_]*\\b")
    private static let numberRegex = try? NSRegularExpression(pattern: "\\b\\d+(?:\\.\\d+)?\\b")
    private static let stringRegex = try? NSRegularExpression(
        pattern: "\"(?:[^\"\\\\\\n]|\\\\.)*\"|'(?:[^'\\\\\\n]|\\\\.)*'"
    )
    private static let commentRegex = try? NSRegularExpression(
        pattern: "//.*$|(?:^|(?<=\\s))#(?=\\s|$).*$",
        options: [.anchorsMatchLines]
    )

    // Cached runs must still resolve against the current paper or night surface.
    static let commentColor = DS.AccentTheme.teal.readableText
    private static let numberColor = DS.AccentTheme.cobalt.readableText
    private static let stringColor = DS.AccentTheme.vermilion.readableText
    private static let keywordColor = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.88, green: 0.68, blue: 1.00, alpha: 1)
            : UIColor(red: 0.51, green: 0.19, blue: 0.49, alpha: 1)
    })

    private static let plainTextLanguages: Set<String> = [
        "txt", "text", "plain", "plaintext", "md", "markdown", "log", "csv", "tsv", "diff", "patch"
    ]

    private static let dataFormatLanguages: Set<String> = [
        "json", "jsonc", "json5", "yaml", "yml", "toml", "xml", "plist", "ini", "env"
    ]

    private static let jsonLiteralKeywords: Set<String> = ["true", "false", "null"]

    static func clearCache() {
        cache.removeAllObjects()
    }

    static func highlight(code: String, language: String = "", cacheable: Bool = true) -> AttributedString {
        guard code.count < 40_000 else { return AttributedString(code) }
        let normalizedLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if plainTextLanguages.contains(normalizedLang) {
            return AttributedString(code)
        }
        // Defer expensive multi-pass regex & AttributedString range conversion on large trailing blocks
        // while tokens are actively streaming; full highlighting runs as soon as the fence closes.
        if !cacheable && code.count > 1_200 {
            return AttributedString(code)
        }
        let cacheKey: NSString? = cacheable ? ("\(normalizedLang)|\(code)" as NSString) : nil
        if let cacheKey, let hit = cache.object(forKey: cacheKey) {
            return hit.value
        }

        var result = AttributedString(code)
        let nsString = code as NSString
        let fullRange = NSRange(location: 0, length: nsString.length)

        let stringRanges = stringRegex?.matches(in: code, range: fullRange).map(\.range) ?? []
        let isDataFormat = dataFormatLanguages.contains(normalizedLang)
        let commentRanges: [NSRange]
        if normalizedLang == "json" {
            commentRanges = []
        } else {
            commentRanges = commentRegex?.matches(in: code, range: fullRange).map(\.range).filter { range in
                !containsLocation(range.location, inSortedRanges: stringRanges)
            } ?? []
        }

        var numberRanges: [NSRange] = []
        if let numberRegex {
            for match in numberRegex.matches(in: code, range: fullRange) {
                let inside = containsLocation(match.range.location, inSortedRanges: stringRanges)
                    || containsLocation(match.range.location, inSortedRanges: commentRanges)
                if !inside {
                    numberRanges.append(match.range)
                }
            }
        }

        var keywordRanges: [NSRange] = []
        let activeKeywords = isDataFormat ? jsonLiteralKeywords : keywords
        if let wordRegex {
            for match in wordRegex.matches(in: code, range: fullRange) {
                let word = nsString.substring(with: match.range)
                guard activeKeywords.contains(word) else { continue }
                let inside = containsLocation(match.range.location, inSortedRanges: stringRanges)
                    || containsLocation(match.range.location, inSortedRanges: commentRanges)
                if !inside {
                    keywordRanges.append(match.range)
                }
            }
        }

        applyColor(numberColor, toSortedRanges: numberRanges, in: &result)
        applyColor(keywordColor, toSortedRanges: keywordRanges, in: &result)
        applyColor(stringColor, toSortedRanges: stringRanges, in: &result)
        applyColor(commentColor, toSortedRanges: commentRanges, in: &result)

        if let cacheKey {
            cache.setObject(MarkdownAttributedStringBox(result), forKey: cacheKey, cost: code.utf8.count * 4 + result.runs.count * 128)
        }
        return result
    }

    private static func applyColor(
        _ color: Color,
        toSortedRanges ranges: [NSRange],
        in attributed: inout AttributedString
    ) {
        guard !ranges.isEmpty else { return }
        let scalars = attributed.unicodeScalars
        var scalarIdx = scalars.startIndex
        var utf16Offset = 0
        for nsRange in ranges where nsRange.length > 0 {
            while utf16Offset < nsRange.location, scalarIdx < scalars.endIndex {
                utf16Offset += scalars[scalarIdx].value > 0xFFFF ? 2 : 1
                scalarIdx = scalars.index(after: scalarIdx)
            }
            guard utf16Offset == nsRange.location else { continue }
            let startIdx = scalarIdx
            let targetEnd = nsRange.location + nsRange.length
            while utf16Offset < targetEnd, scalarIdx < scalars.endIndex {
                utf16Offset += scalars[scalarIdx].value > 0xFFFF ? 2 : 1
                scalarIdx = scalars.index(after: scalarIdx)
            }
            if startIdx < scalarIdx {
                attributed[startIdx..<scalarIdx].foregroundColor = color
            }
        }
    }

    private static func containsLocation(_ location: Int, inSortedRanges ranges: [NSRange]) -> Bool {
        var low = 0
        var high = ranges.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let r = ranges[mid]
            if location < r.location {
                high = mid - 1
            } else if location >= r.location + r.length {
                low = mid + 1
            } else {
                return true
            }
        }
        return false
    }
}
