import CryptoKit
import Foundation
import FugueCore
import FugueLLM

struct AutomaticAIRecipientPlan: Equatable, Sendable {
    enum Purpose: String, Sendable {
        case rollingSummary
        case friendMemory
        case personalMemory
        case practiceReview
        case lessonJournal
        case realtimeMicrophone
        case cloudSpeechPlayback
        case automaticTitle
    }

    struct Entry: Equatable, Sendable {
        let purpose: Purpose
        let friendKey: String?
        let targetID: String
        let recipient: String
        let connection: String
        let requiresConsent: Bool

        var scope: String {
            Self.digest([purpose.rawValue, targetID, connection])
        }

        var disclosure: String {
            switch purpose {
            case .rollingSummary:
                String(localized: "长对话滚动摘要：\(recipient)\n发送移出上下文的历史消息和已有滚动摘要。")
            case .practiceReview:
                String(localized: "口语复盘：\(recipient)\n发送练习场景和学员的转写文字。")
            case .lessonJournal:
                String(localized: "课程总结：\(recipient)\n发送本课对话、跟读表现、练习表达和学情备注。")
            case .personalMemory:
                String(localized: "个人记忆提炼：\(recipient)\n仅发送本条用户文字，提炼结果自动保存到个人长期记忆。")
            case .friendMemory:
                String(localized: "好友记忆提取：\(recipient)\n发送近期好友对话、关系摘要和已有好友记忆。")
            case .realtimeMicrophone:
                String(localized: "实时通话：\(recipient)\n发送麦克风音频与用于续接的近期对话文字。")
            case .cloudSpeechPlayback:
                String(localized: "云端朗读：\(recipient)\n发送所选文字以生成语音。")
            case .automaticTitle:
                String(localized: "自动标题：\(recipient)\n发送开场问题与回答的节选以生成标题。")
            }
        }

        @MainActor
        func authorizes(_ target: ResolvedModelTarget, provider: ProviderConfig, defaults: UserDefaults = AppCompliance.consentDefaults) -> Bool {
            target.id == targetID && Self.connectionIdentity(for: provider) == connection &&
                (!requiresConsent || AppCompliance.hasAcceptedAutomaticRecipients([scope], defaults: defaults))
        }

        @MainActor
        static func connectionIdentity(for provider: ProviderConfig) -> String {
            let plan = provider.usesChatGPTPlan ? ChatGPTPlanSession.load(provider.credentialID)?.authorizationIdentity : nil
            return digest([
                provider.id.uuidString,
                provider.credentialID.uuidString,
                provider.protocolRaw,
                provider.baseURL,
                plan?.clientID ?? "", plan?.subject ?? "", plan?.revision?.uuidString ?? ""
            ] + provider.allAPIKeys.sorted().map { "key:" + $0 } + provider.resolvedCustomHeaders.filter(\.isEnabled).map {
                "header:" + digest([$0.key.lowercased(), $0.value])
            }.sorted())
        }

        private static func digest(_ values: [String]) -> String {
            let data = Data(values.map { "\($0.utf8.count):\($0)" }.joined().utf8)
            return SHA256.hash(data: data).lowercaseHexString()
        }
    }

    let conversationID: UUID
    let entries: [Entry]

    var supplementaryScopes: Set<String> {
        Set(entries.filter(\.requiresConsent).map(\.scope))
    }

    var disclosures: [String] {
        var shown = Set<String>()
        return entries.map(\.disclosure).filter { shown.insert($0).inserted }
    }

    func recipient(for purpose: Purpose, friendKey: String? = nil, in conversationID: UUID) -> Entry? {
        guard self.conversationID == conversationID else { return nil }
        return entries.first { $0.purpose == purpose && $0.friendKey == friendKey }
    }
}
