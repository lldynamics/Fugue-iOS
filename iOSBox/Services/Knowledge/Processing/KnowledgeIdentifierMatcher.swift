import Foundation

/// Detects and scores strict alphanumeric product/error identifiers (e.g., `XK-9042`, `FZ-17`, `QXJ7349`)
/// while ignoring common units, file formats, and version tags (`4K`, `100MB`, `v2.0`).
enum KnowledgeIdentifierMatcher {
    private static let nonIdentifierAlphanumerics: Set<String> = [
        "2d", "3d", "4k", "8k", "5g", "4g", "mp3", "mp4", "m4a", "wav", "pdf",
        "a4", "b2b", "b2c", "p2p", "o2o", "i18n", "l10n", "a11y", "utf8", "utf16",
        "base64", "sha256", "h264", "h265", "x86", "arm64", "ios16", "ios17", "ios18",
        "ios26", "gpt4", "gpt4o"
    ]

    static func isStrictIdentifierToken(_ raw: String) -> Bool {
        guard raw.contains(where: \.isLetter), raw.contains(where: \.isNumber) else { return false }
        let lower = raw.lowercased()
        if nonIdentifierAlphanumerics.contains(lower) { return false }
        let hasCodeSeparator = raw.contains("-") || raw.contains("_")
        if !hasCodeSeparator {
            // Quantities/units (e.g. "4.75V", "100MB", "60fps") start with a digit.
            if raw.first?.isNumber == true { return false }
            // Version tags like "v1", "v2.0" are not product/model identifiers.
            if lower.hasPrefix("v"), lower.dropFirst().allSatisfy({ $0.isNumber || $0 == "." }) {
                return false
            }
        }
        return true
    }

    /// Match product/model numbers as complete identifiers even inside a natural-language question.
    static func identifierPattern(in query: String) -> NSRegularExpression? {
        let separators = CharacterSet(charactersIn: "-_.")
        let tokens = query.split { !($0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0))) }
        let patterns = tokens.map { String($0).trimmingCharacters(in: separators) }
            .filter(isStrictIdentifierToken)
            .map(NSRegularExpression.escapedPattern(for:))
        guard !patterns.isEmpty else { return nil }
        let pattern = "(?<![a-z0-9])(?<![a-z0-9][-_.])(?:" + patterns.joined(separator: "|") + ")(?![a-z0-9]|[-_.][a-z0-9])"
        return try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }

    static func scoreByExactIdentifiers(
        chunks: [KnowledgeChunk],
        identifiers: NSRegularExpression,
        phrase: String,
        terms: [String]
    ) throws -> [String: Double] {
        var scores: [String: Double] = [:]
        for (idx, chunk) in chunks.enumerated() {
            if idx.isMultiple(of: 128) { try Task.checkCancellation() }
            var score = 0.0
            func matches(_ text: String) -> Bool {
                identifiers.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            }
            if matches(chunk.text) { score += 6.0 }
            if matches(chunk.sectionTitle) { score += 2.0 }
            if matches(chunk.documentTitle) { score += 1.0 }
            guard score > 0 else { continue }
            if phrase.count >= 4,
               chunk.text.range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                score += 4.0
            }
            for term in terms where chunk.text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                score += 1.0
            }
            scores[chunk.chunkID] = score
        }
        return scores
    }
}
