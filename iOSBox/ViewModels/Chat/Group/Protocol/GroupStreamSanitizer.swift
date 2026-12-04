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

        if !isContinuation {
            let trimmedCheck = rawBuffer.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if trimmedCheck == "[PASS]" || trimmedCheck == "[[PASS]]" || "[PASS]".hasPrefix(trimmedCheck) || "[[PASS]]".hasPrefix(trimmedCheck) {
                return ""
            }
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
        if !isContinuation {
            let upper = trimmed.uppercased()
            if upper == "[PASS]" || upper == "[[PASS]]" {
                directive.isPass = true
                return FinalizedOutput(visibleText: "", directive: directive)
            }
        }

        if Self.detectsHostQuestion(in: trimmed) {
            directive.asksHost = true
        }

        return FinalizedOutput(visibleText: trimmed, directive: directive)
    }

    // MARK: - Internal Parsing Helpers

    private func mayStillBeFormingPrefixOrPass(_ trimmedLead: String) -> Bool {
        let upper = trimmedLead.uppercased()
        if "[PASS]".hasPrefix(upper) || "[[PASS]]".hasPrefix(upper) {
            return true
        }
        if trimmedLead.hasPrefix("[") || trimmedLead.hasPrefix("【") {
            let closeIndex = trimmedLead.firstIndex(where: { $0 == "]" || $0 == "】" })
            guard let closeIndex else { return true }
            let afterClose = trimmedLead[trimmedLead.index(after: closeIndex)...]
            if afterClose.isEmpty { return true }
            return false
        }
        for label in [speakerDisplayLabel, speakerName] where !label.isEmpty {
            if label.hasPrefix(trimmedLead) || trimmedLead.hasPrefix(label) {
                if !trimmedLead.contains(":") && !trimmedLead.contains("：") {
                    return true
                }
            }
        }
        return false
    }

    private func stripLeadingSelfPrefix(from text: String) -> String {
        let leadingTrimmed = String(text.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" }))
        var candidates: [String] = []
        for label in [speakerDisplayLabel, speakerName] where !label.isEmpty {
            candidates.append("[\(label)]:")
            candidates.append("[\(label)]：")
            candidates.append("【\(label)】:")
            candidates.append("【\(label)】：")
            candidates.append("\(label):")
            candidates.append("\(label)：")
        }
        for prefix in candidates {
            if leadingTrimmed.hasPrefix(prefix) {
                let rest = leadingTrimmed.dropFirst(prefix.count).drop(while: { $0 == " " || $0 == "\t" })
                return String(rest)
            }
        }
        return text
    }

    private func safeEmitUTF16Count(in text: String) -> Int {
        // Hold back if a complete or in-progress [[GROUP_META or <!-- block has started.
        if let metaRange = text.range(of: "[[GROUP_META", options: [.caseInsensitive, .backwards]) {
            return metaRange.lowerBound.utf16Offset(in: text)
        }
        if let commentRange = text.range(of: "<!--", options: [.backwards]) {
            let tail = text[commentRange.lowerBound...]
            if tail.count <= 160 {
                return commentRange.lowerBound.utf16Offset(in: text)
            }
        }

        // Hold back partial marker prefixes right at the end of the stream.
        let markerPrefixes = ["[[GROUP_META", "<!--"]
        let suffixWindow = String(text.suffix(14))
        for marker in markerPrefixes {
            let maxCheck = min(marker.count - 1, suffixWindow.count)
            if maxCheck >= 1 {
                for len in stride(from: maxCheck, through: 1, by: -1) {
                    let candidateSuffix = suffixWindow.suffix(len)
                    if marker.uppercased().hasPrefix(candidateSuffix.uppercased()) {
                        return text.utf16.count - String(candidateSuffix).utf16.count
                    }
                }
            }
        }
        return text.utf16.count
    }

    static func extractTailDirective(from raw: String) -> (String, GroupTurnDirective) {
        var working = raw
        var directive = GroupTurnDirective()

        if let startRange = working.range(of: "[[GROUP_META:", options: [.caseInsensitive, .backwards]) {
            let afterStart = working[startRange.upperBound...]
            if let endRange = afterStart.range(of: "]]") {
                let body = String(afterStart[..<endRange.lowerBound])
                parseKeyValuePairs(body, into: &directive)
                working.removeSubrange(startRange.lowerBound..<endRange.upperBound)
            } else {
                let body = String(afterStart)
                parseKeyValuePairs(body, into: &directive)
                working.removeSubrange(startRange.lowerBound..<working.endIndex)
            }
        } else if let startRange = working.range(of: "<!--", options: [.backwards]),
                  working[startRange.lowerBound...].count <= 180 {
            let afterStart = working[startRange.upperBound...]
            if let endRange = afterStart.range(of: "-->") {
                let body = String(afterStart[..<endRange.lowerBound])
                if body.lowercased().contains("next") || body.lowercased().contains("intent") || body.lowercased().contains("react") {
                    parseKeyValuePairs(body, into: &directive)
                    working.removeSubrange(startRange.lowerBound..<endRange.upperBound)
                }
            }
        }

        return (working, directive)
    }

    private static func parseKeyValuePairs(_ body: String, into directive: inout GroupTurnDirective) {
        let segments = body.split(separator: "|")
        for seg in segments {
            let pair: [Substring]
            if seg.contains("=") {
                pair = seg.split(separator: "=", maxSplits: 1)
            } else if seg.contains(":") {
                pair = seg.split(separator: ":", maxSplits: 1)
            } else {
                continue
            }
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }

            switch key {
            case "next":
                let upper = value.uppercased()
                if upper == "HOST" || value == "@群主" || value == "群主" || value == "@你" || upper == "@HOST" || upper == "@YOU" {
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
