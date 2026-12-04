import Foundation

struct GroupMentionParseResult: Equatable, Sendable {
    let mentionsAll: Bool
    let members: [GroupMember]
}

/// Pure `@mention` boundary parser handling explicit picker selections, broadcast tokens (`@all`,
/// `@everyone`, `@所有人`, `@全体`), ambiguous aliases, and email/URL boundary protection.
enum GroupMentionParser {
    static func extractMentions(
        in text: String,
        activeMembers: [GroupMember],
        pickedMentions: [PickedGroupMention] = []
    ) -> GroupMentionParseResult {
        let broadcasts: Set<String> = ["@所有人", "@全体", "@all", "@everyone"]
        var membersByAlias: [String: Set<UUID>] = [:]
        for member in activeMembers {
            for alias in [member.mentionToken, member.name, member.displayLabel, member.title] {
                let name = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !name.isEmpty { membersByAlias["@" + name, default: []].insert(member.id) }
            }
        }
        let aliases = broadcasts.union(membersByAlias.keys).sorted { $0.utf16.count > $1.utf16.count }
        let membersByID = Dictionary(activeMembers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let picks = Dictionary(pickedMentions.map { ($0.offset, $0) }, uniquingKeysWith: { _, last in last })
        let source = text as NSString

        func matches(_ token: String, at offset: Int) -> Bool {
            let count = token.utf16.count
            return count > 1 && count <= source.length - offset
                && source.compare(token, options: .caseInsensitive, range: NSRange(location: offset, length: count)) == .orderedSame
        }

        func isASCIIWord(_ unit: UInt16) -> Bool {
            (48...57).contains(unit) || (65...90).contains(unit) || (97...122).contains(unit) || unit == 95 || unit == 45
        }

        let attachedPunctuation = Set("@/:.\\=+#%&?".utf16)

        func endsAtBoundary(_ end: Int, token: String) -> Bool {
            guard end < source.length else { return true }
            let unit = source.character(at: end)
            if unit == 46, end + 1 < source.length, isASCIIWord(source.character(at: end + 1)) { return false }
            if let scalar = UnicodeScalar(unit) {
                if CharacterSet.nonBaseCharacters.contains(scalar) || isASCIIWord(unit) {
                    return false
                }
                if (token == "@所有人" || token == "@全体") && !isASCIIWord(unit) {
                    return true
                }
                return !CharacterSet.alphanumerics.contains(scalar)
            }
            return !(0xD800...0xDBFF).contains(unit)
        }

        var found: [GroupMember] = []
        var seen = Set<UUID>()
        var offset = 0
        while offset < source.length {
            guard source.character(at: offset) == 64 else {
                offset += 1
                continue
            }
            let startsAtBoundary: Bool
            if offset == 0 {
                startsAtBoundary = true
            } else {
                let before = source.character(at: offset - 1)
                startsAtBoundary = !isASCIIWord(before) && !attachedPunctuation.contains(before)
            }
            if let pick = picks[offset], matches(pick.token, at: offset) {
                offset += pick.token.utf16.count
                guard startsAtBoundary, endsAtBoundary(offset, token: pick.token.lowercased()) else { continue }
                guard let id = pick.memberID else { return GroupMentionParseResult(mentionsAll: true, members: activeMembers) }
                if let member = membersByID[id], seen.insert(member.id).inserted {
                    found.append(member)
                }
                continue
            }
            guard startsAtBoundary,
                  let alias = aliases.first(where: { matches($0, at: offset) && endsAtBoundary(offset + $0.utf16.count, token: $0) }) else {
                offset += 1
                continue
            }
            offset += alias.utf16.count
            if broadcasts.contains(alias), membersByAlias[alias] == nil {
                return GroupMentionParseResult(mentionsAll: true, members: activeMembers)
            }
            if let ids = membersByAlias[alias], ids.count == 1, let id = ids.first,
               let member = membersByID[id], seen.insert(id).inserted {
                found.append(member)
            }
        }
        return GroupMentionParseResult(mentionsAll: false, members: found)
    }
}
