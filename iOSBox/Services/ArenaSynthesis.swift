import Foundation
import CryptoKit
import FugueCore

/// Compatibility helpers for previously saved replies and their attribution.
enum ArenaSynthesis {
    static func sources(in messages: [ChatMessage], groupID: UUID) -> [ChatMessage] {
        messages.filter { $0.comparisonGroupID == groupID && !$0.isSynthesis }
    }

    static func isComplete(_ message: ChatMessage) -> Bool {
        !message.isStreaming && message.errorMessage == nil && message.finishReason == nil
            && !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (message.latestRequest == nil || message.latestRequest?.status == .succeeded)
    }

    static func eligibleSources(in messages: [ChatMessage], groupID: UUID) -> [ChatMessage] {
        sources(in: messages, groupID: groupID).filter { isComplete($0) && !$0.assistanceMetadata.isExcludedFromContext }
    }

    static func digest(of sources: [ChatMessage], errorDescription: (ChatMessage) -> String? = { $0.errorMessage }) -> String {
        // Length-delimited JSON prevents user content from colliding with separators.
        let snapshot = sources.sorted { $0.id.uuidString < $1.id.uuidString }.map {
            [$0.id.uuidString, $0.providerID?.uuidString ?? "", $0.modelID, $0.content,
             errorDescription($0) ?? "", $0.finishReason ?? "", String($0.isStreaming),
             $0.latestRequest?.id.uuidString ?? "", $0.latestRequest?.statusRaw ?? ""]
                + ($0.assistanceMetadata.isExcludedFromContext ? ["excluded"] : [])
        }
        let data = (try? JSONEncoder().encode(snapshot)) ?? Data()
        return SHA256.hash(data: data).lowercaseHexString()
    }

    static func isCurrent(_ summary: ChatMessage, in messages: [ChatMessage]) -> Bool {
        guard let gid = summary.comparisonGroupID, let expected = summary.synthesisSourceDigest else { return false }
        let originals = sources(in: messages, groupID: gid).filter { $0.parentMessageID == summary.parentMessageID }
        return !originals.isEmpty && !originals.contains(where: \.isStreaming) && digest(of: originals) == expected
    }

    static func visibleSpeakerName(for message: ChatMessage) -> String {
        if message.isSynthesis {
            return String(localized: "汇总 · \(message.modelDisplayName)")
        }
        let meta = message.assistanceMetadata
        if let notice = meta.sourceNotice { return notice.byline }
        if let book = meta.bookReply { return book.byline }
        if let persona = meta.groupSpeakerDisplayTitle {
            let emoji = meta.groupMemberEmoji ?? ""
            let prefix = emoji.isEmpty ? persona : "\(emoji) \(persona)"
            return message.modelDisplayName.isEmpty ? prefix : "\(prefix) · \(message.modelDisplayName)"
        }
        return message.modelDisplayName.isEmpty ? String(localized: "AI 助手") : message.modelDisplayName
    }
}
