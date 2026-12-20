import CryptoKit
import Foundation

struct MeetingActionItem: Identifiable {
    let id: String
    var title: String
    var due: Date?
    var includesTime = false
    var selected = false

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    private static let heading = try! NSRegularExpression(
        pattern: #"(?im)^\s{0,3}(?:#{1,6}\s*)?(?:\d+[.)、．]\s*)?[*_]{0,2}(?:待办(?:行动项|事项|清单)?|待辦(?:行動項|事項|清單)?|行动项|行動項|后续行动|後續行動|action items?|next steps?|to-?dos?|アクションアイテム|対応事項|タスク)(?:与日程|與日程|\s+(?:and|&)\s+schedule)?[*_：:\s]*$"#
    )
    private static let bullet = try! NSRegularExpression(pattern: #"^(?:[-*+•]|\d+[.)、．])\s+"#)
    private static let datePattern = try! NSRegularExpression(pattern: #"(?<![0-9])([0-9]{4}-[0-9]{2}-[0-9]{2})(?:[ T]([0-9]{2}:[0-9]{2}))?(?![0-9:])"#)

    private static let fastActionTokens = [
        "- [ ] ", "待办", "待辦", "行动项", "行動項", "后续行动", "後續行動",
        "action item", "next step", "todo", "to-do",
        "アクションアイテム", "対応事項", "タスク"
    ]
    private final class CacheBox: NSObject {
        let value: Bool
        init(_ value: Bool) { self.value = value }
    }
    private nonisolated(unsafe) static let actionListCache: NSCache<NSString, CacheBox> = {
        let cache = NSCache<NSString, CacheBox>()
        cache.countLimit = 256
        return cache
    }()

    static func hasActionList(_ text: String) -> Bool {
        guard text.utf8.count >= 4 else { return false }
        let key: NSString
        if text.utf8.count <= 256 {
            key = text as NSString
        } else {
            let digest = SHA256.hash(data: Data(text.utf8))
            key = "h:\(text.utf8.count):\(digest.map { String(format: "%02x", $0) }.joined())" as NSString
        }
        if let cached = actionListCache.object(forKey: key) {
            return cached.value
        }
        let result: Bool
        if text.contains("- [ ] ") {
            result = true
        } else {
            let lowered = text.lowercased()
            if fastActionTokens.contains(where: { lowered.contains($0) }) {
                result = heading.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            } else {
                result = false
            }
        }
        actionListCache.setObject(CacheBox(result), forKey: key)
        return result
    }

    static func parse(_ text: String) -> [Self] {
        var items: [Self] = []
        var occurrences: [String: Int] = [:]
        var inActions = false
        var fence: String?
        let hasHeading = heading.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        var tableHeaders: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let delimiter = String(line.prefix(3))
                if fence == delimiter { fence = nil } else if fence == nil { fence = delimiter }
                continue
            }
            guard fence == nil, !line.isEmpty else { continue }
            if heading.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                inActions = true
                tableHeaders = []
                continue
            }
            if line.hasPrefix("#") || (line.hasPrefix("**") && line.hasSuffix("**") && !line.contains("|")) {
                inActions = false
                tableHeaders = []
                continue
            }
            var dateText: String?
            if inActions, line.hasPrefix("|") {
                let cells = line.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                    .components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                if tableHeaders.isEmpty { tableHeaders = cells; continue }
                guard cells.count == tableHeaders.count,
                      !cells.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } }) else { continue }
                let columns = tableHeaders.map { $0.lowercased().replacingOccurrences(of: "**", with: "") }
                let deadline = columns.firstIndex { column in
                    ["截止", "期限", "到期", "due", "deadline", "期日"].contains { column.contains($0) }
                }
                dateText = deadline.map { cells[$0] } ?? ""
                line = cells.enumerated().filter { $0.offset != deadline && !$0.element.isEmpty }
                    .map(\.element).joined(separator: " · ")
            } else {
                tableHeaders = []
                let range = NSRange(line.startIndex..., in: line)
                guard let marker = bullet.firstMatch(in: line, range: range), let prefix = Range(marker.range, in: line) else {
                    // A new plain-text section also ends an older action list.
                    if line.hasSuffix(":") || line.hasSuffix("：") { inActions = false }
                    continue
                }
                line.removeSubrange(prefix)
                if line.lowercased().hasPrefix("[x]") { continue }
                if line.hasPrefix("[ ]"), inActions || !hasHeading { line = String(line.dropFirst(3)) }
                else if !inActions { continue }
            }
            line = line.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !["无", "暂无", "无。", "無", "なし", "none", "n/a"].contains(line.lowercased()) else { continue }
            let number = occurrences[line, default: 0]
            occurrences[line] = number + 1
            let digest = SHA256.hash(data: Data("\(number):\(line):\(dateText ?? "")".utf8))
            let id = digest.map { String(format: "%02x", $0) }.joined()
            let dateInput = dateText ?? line
            let dates = datePattern.matches(in: dateInput, range: NSRange(dateInput.startIndex..., in: dateInput))
            var due: Date?
            var includesTime = false
            if dates.count == 1, let match = dates.first, let range = Range(match.range, in: dateInput) {
                let stamp = String(dateInput[range]).replacingOccurrences(of: "T", with: " ")
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = calendar
                formatter.timeZone = calendar.timeZone
                formatter.dateFormat = match.range(at: 2).location == NSNotFound ? "yyyy-MM-dd" : "yyyy-MM-dd HH:mm"
                if let date = formatter.date(from: stamp), formatter.string(from: date) == stamp {
                    due = date
                    includesTime = match.range(at: 2).location != NSNotFound
                    if dateText == nil, range.upperBound == line.endIndex {
                        let before = line[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                        if before.hasSuffix("|") { line = before.dropLast().trimmingCharacters(in: .whitespaces) }
                    }
                }
            }
            if !line.isEmpty { items.append(Self(id: id, title: line, due: due, includesTime: includesTime)) }
        }
        return items
    }

    @MainActor static func source(for reply: ChatMessage) -> ChatMessage? {
        guard let chat = reply.conversation else { return nil }
        let path = ConversationTree.activeMessages(in: chat, endingAt: reply.id)
        guard let index = path.firstIndex(where: { $0.id == reply.id }) else { return nil }
        return path[..<index].last { $0.role == .user }
    }
}
