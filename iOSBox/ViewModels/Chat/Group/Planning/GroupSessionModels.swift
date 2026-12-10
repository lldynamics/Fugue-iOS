import Foundation

enum GroupSessionRunMode {
    case afterUserMessage(
        userMessage: ChatMessage,
        priorMessages: [ChatMessage],
        searchQuery: String?,
        omitMemory: Bool,
        memoryInfo: (systemPrompt: String, count: Int),
        expectedTitleForAutoGenerate: AutoTitleApproval?,
        mentions: GroupMentionParseResult?,
        mentionOnly: Bool,
        personalMemory: PersonalMemoryExtraction?
    )
    case followUp(GroupFollowUp)
}

enum GroupFollowUp {
    case continueDiscussion, vote, summary(GroupMember)

    var hostMessage: String? {
        switch self {
        case .continueDiscussion: return nil
        case .vote:
            return String(localized: "🗳️ 发起圆桌表决：请各位明确亮牌（赞成 / 反对 / 中立），并用 1～3 句话说明核心理由。")
        case .summary(let member):
            let prefix = "@\(member.mentionToken) "
            return String(localized: "📋 \(prefix)请帮大家梳理总结目前讨论的核心共识、关键分歧与下一步行动建议。")
        }
    }
}

enum GroupOpeningAction {
    case question(String, GroupMentionParseResult?)
    case followUp(GroupFollowUp)
}

struct GroupOpening {
    typealias Step = (member: GroupMember, intent: GroupSpeechIntent, allowPass: Bool)
    let roster: [GroupMember]
    let steps: [Step]
    let maxTurns: Int
    let dynamic: Bool
}

@MainActor
enum GroupConnectionSnapshot {
    static func snapshot(for targets: [ResolvedModelTarget], providers: [ProviderConfig]) -> [String: String] {
        var result: [String: String] = [:]
        for target in targets {
            guard let provider = providers.first(where: { $0.id == target.providerID && $0.isEnabled && !$0.isDeleted }) else { continue }
            result[target.id] = AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider)
        }
        return result
    }
}
