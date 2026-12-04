import Foundation

final class MarkdownAttributedStringBox: NSObject {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
}

/// Thread-safe `NSCache` backing inline Markdown `AttributedString` parsing.
enum InlineMarkdownCache {
    private nonisolated(unsafe) static let cache: NSCache<NSString, MarkdownAttributedStringBox> = {
        let c = NSCache<NSString, MarkdownAttributedStringBox>()
        c.countLimit = 512
        return c
    }()

    static let maximumCachedLength = 16_000

    static func attributedString(for raw: String, cacheable: Bool = true) -> AttributedString? {
        if cacheable && raw.count <= maximumCachedLength {
            let key = raw as NSString
            if let hit = cache.object(forKey: key) {
                return hit.value
            }
            guard let parsed = try? AttributedString(
                markdown: raw,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ) else {
                return nil
            }
            cache.setObject(MarkdownAttributedStringBox(parsed), forKey: key)
            return parsed
        }
        return try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
    }

    static func clear() {
        cache.removeAllObjects()
    }
}
