import Foundation

struct GroupTurnDirective: Equatable, Sendable {
    var isPass = false
    var nextTargetRaw: String?
    var suggestedIntent: GroupSpeechIntent?
    var asksHost = false
    var reactionEmoji: String?
    var replyTargetRaw: String?
}

/// Stateful stream filter that strips accidental `[Name]:` self-prefixes and holds back
/// trailing `[[GROUP_META: ...]]` / `<!-- ... -->` / `[PASS]` directives so raw metadata tags
/// never flash inside a live streaming chat bubble.
struct GroupStreamSanitizer: Sendable {
    struct FinalizedOutput: Equatable, Sendable {
        let visibleText: String
        let directive: GroupTurnDirective
    }

    private let speakerName: String
    private let speakerDisplayLabel: String
    private let isContinuation: Bool
    private var rawBuffer = ""
    private var emittedCount = 0
    private var prefixResolved = false

    init(speakerName: String, speakerDisplayLabel: String, isContinuation: Bool = false) {
        self.speakerName = speakerName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.speakerDisplayLabel = speakerDisplayLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.isContinuation = isContinuation
        self.prefixResolved = isContinuation
    }

    mutating func ingest(_ delta: String) -> String {
        guard !delta.isEmpty else { return "" }
        rawBuffer.append(delta)

        if !prefixResolved {
            let trimmedLead = rawBuffer.drop(while: { $0.isWhitespace })
            if trimmedLead.isEmpty {
                return ""
            }
            if rawBuffer.count < 48 && mayStillBeFormingPrefixOrPass(String(trimmedLead)) {
                return ""
            }
            rawBuffer = stripLeadingSelfPrefix(from: rawBuffer)
            prefixResolved = true
        }

        if !isContinuation, Self.isPartialPassPrefix(rawBuffer.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()) {
            return ""
        }

        let safeLimit = safeEmitUTF16Count(in: rawBuffer)
        let currentUTF16 = rawBuffer.utf16.count
        guard safeLimit > emittedCount, safeLimit <= currentUTF16 else {
            return ""
        }

        let startIdx = String.Index(utf16Offset: emittedCount, in: rawBuffer)
        let endIdx = String.Index(utf16Offset: safeLimit, in: rawBuffer)
        emittedCount = safeLimit
        return String(rawBuffer[startIdx..<endIdx])
    }

    mutating func finalize() -> FinalizedOutput {
        if !prefixResolved {
            rawBuffer = stripLeadingSelfPrefix(from: rawBuffer)
            prefixResolved = true
        }

        let (cleanedText, parsedDirective) = Self.extractTailDirective(from: rawBuffer)
        let trimmed: String
        if isContinuation {
            trimmed = String(cleanedText.reversed().drop(while: { $0.isWhitespace }).reversed())
        } else {
            trimmed = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var directive = parsedDirective
        if !isContinuation, Self.isPassToken(trimmed.uppercased()) {
            directive.isPass = true
            return FinalizedOutput(visibleText: "", directive: directive)
        }

        if Self.detectsHostQuestion(in: trimmed) {
            directive.asksHost = true
        }

        return FinalizedOutput(visibleText: trimmed, directive: directive)
    }

    // MARK: - Internal Parsing Helpers

    private static let markerPrefixes: [[UInt8]] = [Array("[[GROUP_META".utf8), Array("<!--".utf8)]
    private static let hostNextValues: Set<String> = ["HOST", "@HOST", "@YOU", "@群主", "群主", "@你"]

    private static func isPassToken(_ upper: String) -> Bool {
        upper == "[PASS]" || upper == "[[PASS]]"
    }

    private static func isPartialPassPrefix(_ upper: String) -> Bool {
        "[PASS]".hasPrefix(upper) || "[[PASS]]".hasPrefix(upper)
    }

    private func mayStillBeFormingPrefixOrPass(_ trimmedLead: String) -> Bool {
        if Self.isPartialPassPrefix(trimmedLead.uppercased()) { return true }
        if trimmedLead.hasPrefix("[") || trimmedLead.hasPrefix("【") {
            guard let closeIndex = trimmedLead.firstIndex(where: { $0 == "]" || $0 == "】" }) else { return true }
            return trimmedLead[trimmedLead.index(after: closeIndex)...].isEmpty
        }
        return [speakerDisplayLabel, speakerName].contains { label in
            !label.isEmpty
                && (label.hasPrefix(trimmedLead) || trimmedLead.hasPrefix(label))
                && !trimmedLead.contains(":") && !trimmedLead.contains("：")
        }
    }

    private func stripLeadingSelfPrefix(from text: String) -> String {
        let leadingTrimmed = String(text.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" }))
        for label in [speakerDisplayLabel, speakerName] where !label.isEmpty {
            let prefixes = ["[\(label)]:", "[\(label)]：", "【\(label)】:", "【\(label)】：", "\(label):", "\(label)："]
            if let matched = prefixes.first(where: { leadingTrimmed.hasPrefix($0) }) {
                return String(leadingTrimmed.dropFirst(matched.count).drop(while: { $0 == " " || $0 == "\t" }))
            }
        }
        return text
    }

    private func safeEmitUTF16Count(in text: String) -> Int {
        // Hold back if a complete or in-progress [[GROUP_META or <!-- block has started.
        if let metaRange = text.range(of: "[[GROUP_META", options: [.caseInsensitive, .backwards]) {
            return metaRange.lowerBound.utf16Offset(in: text)
        }
        if let commentRange = text.range(of: "<!--", options: [.backwards]),
           text[commentRange.lowerBound...].count <= 160 {
            return commentRange.lowerBound.utf16Offset(in: text)
        }

        // Hold back partial pure-ASCII marker prefixes right at the end of the stream.
        let utf8 = text.utf8
        for marker in Self.markerPrefixes {
            let maxCheck = min(marker.count - 1, utf8.count)
            guard maxCheck >= 1 else { continue }
            for len in stride(from: maxCheck, through: 1, by: -1) {
                var idx = utf8.index(utf8.endIndex, offsetBy: -len)
                var matched = true
                for expected in marker.prefix(len) {
                    let b = utf8[idx]
                    let upper = (b >= 97 && b <= 122) ? b - 32 : b
                    if upper != expected { matched = false; break }
                    utf8.formIndex(after: &idx)
                }
                if matched { return text.utf16.count - len }
            }
        }
        return text.utf16.count
    }

    static func extractTailDirective(from raw: String) -> (String, GroupTurnDirective) {
        var working = raw
        var directive = GroupTurnDirective()

        if let startRange = working.range(of: "[[GROUP_META:", options: [.caseInsensitive, .backwards]) {
            let afterStart = working[startRange.upperBound...]
            let endRange = afterStart.range(of: "]]")
            parseKeyValuePairs(String(afterStart[..<(endRange?.lowerBound ?? working.endIndex)]), into: &directive)
            working.removeSubrange(startRange.lowerBound..<(endRange?.upperBound ?? working.endIndex))
        } else if let startRange = working.range(of: "<!--", options: [.backwards]),
                  working[startRange.lowerBound...].count <= 180,
                  let endRange = working[startRange.upperBound...].range(of: "-->") {
            let body = String(working[startRange.upperBound..<endRange.lowerBound])
            let lower = body.lowercased()
            if lower.contains("next") || lower.contains("intent") || lower.contains("react") {
                parseKeyValuePairs(body, into: &directive)
                working.removeSubrange(startRange.lowerBound..<endRange.upperBound)
            }
        }

        return (working, directive)
    }

    private static func parseKeyValuePairs(_ body: String, into directive: inout GroupTurnDirective) {
        for seg in body.split(separator: "|") {
            let pair = seg.contains("=") ? seg.split(separator: "=", maxSplits: 1) : seg.split(separator: ":", maxSplits: 1)
            guard pair.count == 2, seg.contains("=") || seg.contains(":") else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }

            switch key {
            case "next":
                if hostNextValues.contains(value.uppercased()) || hostNextValues.contains(value) {
                    directive.asksHost = true
                    directive.nextTargetRaw = "HOST"
                } else {
                    directive.nextTargetRaw = value
                }
            case "intent":
                directive.suggestedIntent = GroupSpeechIntent.parse(value)
            case "react", "reaction":
                if let firstScalarCluster = value.first, !firstScalarCluster.isASCII {
                    directive.reactionEmoji = String(firstScalarCluster)
                }
            case "quote", "reply":
                directive.replyTargetRaw = value
            case "pass":
                if value.lowercased() == "true" || value == "1" {
                    directive.isPass = true
                }
            default:
                break
            }
        }
    }

    static func detectsHostQuestion(in text: String) -> Bool {
        guard text.contains("？") || text.contains("?") else { return false }
        let lowered = text.lowercased()
        if text.contains("@群主") || text.contains("@楼主") || lowered.contains("@host") {
            return true
        }
        var searchRange = text.startIndex..<text.endIndex
        while let match = text.range(of: "@你", range: searchRange) {
            let after = text[match.upperBound...]
            if !after.hasPrefix("们") {
                return true
            }
            searchRange = match.upperBound..<text.endIndex
        }
        return false
    }
}
