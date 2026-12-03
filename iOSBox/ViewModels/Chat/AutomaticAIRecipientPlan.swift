import CryptoKit
import Foundation

struct AutomaticAIRecipientPlan: Equatable, Sendable {
    enum Purpose: String, Sendable {
        case rollingSummary
        case friendMemory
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
            digest([
                provider.id.uuidString,
                provider.credentialID.uuidString,
                provider.protocolRaw,
                provider.baseURL
            ] + provider.allAPIKeys.sorted().map { "key:" + $0 } + provider.resolvedCustomHeaders.filter(\.isEnabled).map {
                "header:" + digest([$0.key.lowercased(), $0.value])
            }.sorted())
        }

        private static func digest(_ values: [String]) -> String {
            let data = Data(values.map { "\($0.utf8.count):\($0)" }.joined().utf8)
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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

extension ChatEngine {
    func rollingSummaryTarget(in conversation: Conversation, providers: [ProviderConfig]) -> ResolvedModelTarget? {
        if let utility = AppPreferences.shared.resolvedUtilityTarget(in: providers) { return utility }
        guard let primary = conversation.primaryTarget else { return nil }
        return AssistancePolicy.resolve(primary, providers: providers)
    }

    func automaticAIRecipientPlan(
        in conversation: Conversation,
        providers: [ProviderConfig],
        answerTargets: [ResolvedModelTarget],
        omitMemory: Bool = false,
        includeAutoTitle: Bool = false,
        memoryStore: FriendMemoryStore? = nil
    ) -> AutomaticAIRecipientPlan {
        let providerByID = Dictionary(providers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let answerProviders = Set(answerTargets.prefix(1).map(\.providerID))
        var entries: [AutomaticAIRecipientPlan.Entry] = []

        func add(
            _ target: ResolvedModelTarget?,
            purpose: AutomaticAIRecipientPlan.Purpose,
            friendKey: String? = nil,
            usualProviders: Set<UUID>
        ) {
            guard let target, let provider = providerByID[target.providerID], provider.hasConfiguredChatAPI else { return }
            entries.append(.init(
                purpose: purpose,
                friendKey: friendKey,
                targetID: target.id,
                recipient: AppCompliance.recipient(provider: provider.name, model: target.modelDisplayName, baseURL: provider.baseURL),
                connection: AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider),
                requiresConsent: usualProviders != [provider.id]
            ))
        }

        let useOnDeviceUtilities = OnDeviceAssistantService.shouldUseForUtilityTasks
        if !useOnDeviceUtilities, AppPreferences.shared.autoRollingSummaryEnabled, conversation.contextMessageLimit > 0,
           !conversation.isArenaMode, !conversation.isGroupMode {
            add(rollingSummaryTarget(in: conversation, providers: providers),
                purpose: .rollingSummary, usualProviders: answerProviders)
        }
        if !useOnDeviceUtilities, includeAutoTitle, conversation.assistanceSettings.autoGenerateTitle {
            add(titleTarget(in: conversation, providers: providers), purpose: .automaticTitle,
                usualProviders: Set(answerTargets.map(\.providerID)))
        }
        if !useOnDeviceUtilities, !omitMemory, AppPreferences.shared.friendMemoryInterval > 0 {
            let answerIDs = Set(answerTargets.map(\.id))
            let store = memoryStore ?? friendMemoryStore
            for subject in FriendMemorySubject.subjects(in: conversation) {
                let record = store.record(for: subject)
                guard record.isEnabled, record.autoExtractEnabled else { continue }
                let friendProviders: Set<UUID>
                if conversation.isGroupMode {
                    friendProviders = Set(conversation.activeGroupMembers.filter {
                        answerIDs.contains($0.target.id) && FriendMemoryStore.SubjectMatch.matches(member: $0, subject: subject)
                    }.map { $0.target.providerID })
                    guard !friendProviders.isEmpty else { continue }
                } else {
                    friendProviders = answerProviders
                }
                add(resolveFriendTarget(for: subject, in: conversation, providers: providers),
                    purpose: .friendMemory, friendKey: subject.friendKey, usualProviders: friendProviders)
            }
        }
        return .init(conversationID: conversation.id, entries: entries)
    }
}
