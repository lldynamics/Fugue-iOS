import Foundation

/// Pure post-turn formatting and annotation helpers: reply-quote matching, short two-bubble
/// conversation splitting, and bystander emoji reaction selection.
@MainActor
enum GroupReplyPostProcessor {
    static func resolveReplyQuote(
        for speaker: GroupMember,
        visibleReply: String,
        directive: GroupTurnDirective,
        intent: GroupSpeechIntent,
        roundMessages: [ChatMessage],
        activeMembers: [GroupMember]
    ) -> (messageID: UUID, speakerName: String, excerpt: String)? {
        let peerMessages = roundMessages.filter {
            $0.role == .assistant
                && $0.assistanceMetadata.groupMemberID != speaker.id
                && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !peerMessages.isEmpty else { return nil }

        // If speaker @mentioned a specific peer who already spoke in this round, quote that peer.
        let mentions = GroupMentionParser.extractMentions(in: visibleReply, activeMembers: activeMembers)
        if let mentionedPeer = mentions.members.first(where: { $0.id != speaker.id }),
           let targetMsg = peerMessages.last(where: { $0.assistanceMetadata.groupMemberID == mentionedPeer.id }) {
            return makeQuoteTuple(from: targetMsg)
        }

        if let rawReply = directive.replyTargetRaw, !rawReply.isEmpty, rawReply.uppercased() != "NONE" {
            if rawReply.uppercased() == "LAST", let lastPeer = peerMessages.last {
                return makeQuoteTuple(from: lastPeer)
            }
            let tagMentions = GroupMentionParser.extractMentions(
                in: rawReply.hasPrefix("@") ? rawReply : "@\(rawReply)",
                activeMembers: activeMembers
            )
            if let mentionedPeer = tagMentions.members.first,
               let targetMsg = peerMessages.last(where: { $0.assistanceMetadata.groupMemberID == mentionedPeer.id }) {
                return makeQuoteTuple(from: targetMsg)
            }
        }

        if intent == .rebuttal || intent == .probeDetail, let lastPeer = peerMessages.last {
            return makeQuoteTuple(from: lastPeer)
        }

        return nil
    }

    private static func makeQuoteTuple(from msg: ChatMessage) -> (messageID: UUID, speakerName: String, excerpt: String) {
        let speaker = msg.assistanceMetadata.groupSpeakerDisplayTitle ?? msg.modelDisplayName
        let singleLine = msg.content
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let excerpt = singleLine.count > 56 ? String(singleLine.prefix(56)) + "…" : singleLine
        return (msg.id, speaker, excerpt)
    }

    /// Splits a short conversational 2-paragraph response into 2 consecutive chat bubbles
    /// when appropriate (no code blocks, no headings/tables, concise total length).
    static func splitShortBubbles(
        _ text: String,
        style: GroupSpeechStyle,
        enabled: Bool,
        intent: GroupSpeechIntent
    ) -> [String] {
        guard enabled,
              style == .naturalShort,
              intent != .summarize,
              intent != .vote,
              text.count <= 280,
              !text.contains("```"),
              !text.contains("\n#"),
              !text.hasPrefix("#"),
              !text.contains("| ---") else {
            return [text]
        }

        let parts = text
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard parts.count == 2,
              parts[0].count >= 4, parts[0].count <= 160,
              parts[1].count >= 4, parts[1].count <= 180 else {
            return [text]
        }
        return parts
    }

    static func pickBystanderReaction(
        emojiHint: String?,
        excludingMemberIDs: Set<UUID>,
        activeMembers: [GroupMember]
    ) -> GroupReaction? {
        guard let emoji = emojiHint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !emoji.isEmpty,
              let bystander = activeMembers.first(where: { !excludingMemberIDs.contains($0.id) }) else {
            return nil
        }
        return GroupReaction(
            memberID: bystander.id,
            memberName: bystander.name,
            memberEmoji: bystander.avatarEmoji,
            emoji: emoji
        )
    }
}
