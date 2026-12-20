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
        c.totalCostLimit = 6 * 1024 * 1024
        return c
    }()

    static let maximumCachedLength = 16_000

    static func attributedString(for raw: String, cacheable: Bool = true) -> AttributedString? {
        let key: NSString? = cacheable && raw.count <= maximumCachedLength ? raw as NSString : nil
        if let key, let hit = cache.object(forKey: key) { return hit.value }
        guard let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else { return nil }
        if let key { cache.setObject(MarkdownAttributedStringBox(parsed), forKey: key, cost: raw.utf8.count * 4 + parsed.runs.count * 128) }
        return parsed
    }

    static func clear() {
        cache.removeAllObjects()
    }
}
