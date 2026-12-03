import Foundation
import FugueCore

/// Stateless planning and routing helper resolving targets, fallbacks, personas,
/// book-friend spoiler limits, reply metadata, and automatic background AI recipients.
@MainActor
enum SendTargetPlanner {
    struct SendTargets {
        let candidates: [[ResolvedModelTarget]]
        let routeNotice: String?
        let groupMentions: GroupDiscussionCoordinator.MentionParseResult?
        let mentionOnly: Bool
    }

    static func availableTargets(from providers: [ProviderConfig]) -> [ResolvedModelTarget] {
        ProviderConfig.readyTargets(in: providers)
    }

    static func restrictedFriend(_ friend: BookFriend, in chat: Conversation) -> BookFriend {
        var restricted = friend
        if let limit = chat.readingChapterLimits[friend.bookID] {
            restricted.throughChapter = min(friend.throughChapter ?? limit, limit)
        }
        return restricted
    }

    static func replyMetadata(for assistant: ChatMessage, prior: [ChatMessage]) -> AssistanceMetadata {
        var meta = assistant.assistanceMetadata
        if let user = prior.last(where: { $0.role == .user }) {
            let scope = user.assistanceMetadata
            meta.omittedMemory = meta.omittedMemory || scope.omittedMemory
            if let selected = scope.selectedMemoryIDs {
                meta.selectedMemoryIDs = meta.selectedMemoryIDs?.intersection(selected) ?? selected
            }
        } else {
            meta.omittedMemory = true
        }
        return meta
    }

    /// Used by both disclosure previews and the send path, including routing and fallback.
    static func sendTargets(
        text: String,
        attachments: [MessageAttachment],
        in conversation: Conversation,
        providers: [ProviderConfig],
        kind: RequestKind = .answer,
        override: ResolvedModelTarget? = nil,
        pickedMentions: [PickedGroupMention] = [],
        forGroupAction: Bool = false
    ) -> SendTargets? {
        let requiresVision = attachments.contains { $0.kind == .image }
        var routeNotice: String?
        var groupMentions: GroupDiscussionCoordinator.MentionParseResult?
        var mentionOnly = false
        let slotsTargets: [[ResolvedModelTarget]]

        if conversation.isGroupMode {
            let activeMembers = conversation.activeGroupMembers
            var members = activeMembers
            if !forGroupAction {
                let mentions = GroupDiscussionCoordinator.extractMentions(
                    in: text,
                    activeMembers: conversation.groupMembers,
                    pickedMentions: pickedMentions
                )
                groupMentions = .init(mentionsAll: mentions.mentionsAll, members: mentions.members.filter {
                    !$0.isMuted && AssistancePolicy.resolve($0.target, providers: providers) != nil
                })
                mentionOnly = conversation.assistanceSettings.groupSpeakingMode == .mentionOnly
                if mentionOnly { members = groupMentions?.members ?? [] }
            }
            let groupResolved = members.compactMap { AssistancePolicy.resolve($0.target, providers: providers) }
            guard !groupResolved.isEmpty else { return nil }
            var unique: [ResolvedModelTarget] = []
            var seen = Set<String>()
            for t in groupResolved where seen.insert(t.id).inserted {
                unique.append(t)
            }
            slotsTargets = unique.map { [$0] }
        } else if conversation.isArenaMode {
            var seen = Set<String>()
            let arenaResolved = conversation.arenaTargets.compactMap { target -> ResolvedModelTarget? in
                guard seen.insert(target.id).inserted else { return nil }
                return AssistancePolicy.resolve(target, providers: providers)
            }
            guard arenaResolved.count >= 2 else { return nil }
            slotsTargets = arenaResolved.prefix(4).map { [$0] }
        } else {
            let chosenPrimary: ResolvedModelTarget
            if let override {
                guard let resolved = AssistancePolicy.resolve(override, providers: providers, requiresVision: requiresVision) else {
                    return nil
                }
                chosenPrimary = resolved
                if resolved.id != conversation.primaryTarget?.id {
                    routeNotice = String(localized: "本次指定：\(resolved.providerName) · \(resolved.modelDisplayName)")
                }
            } else {
                guard let basePrimary = conversation.primaryTarget else { return nil }

                if kind != .shortcut && conversation.assistanceSettings.automaticRouting {
                    if let routed = AssistancePolicy.route(
                        primary: basePrimary,
                        settings: conversation.assistanceSettings,
                        text: text,
                        attachments: attachments,
                        providers: providers
                    ) {
                        if routed.id != basePrimary.id {
                            routeNotice = String(localized: "已按输入类型选择：\(routed.providerName) · \(routed.modelDisplayName)")
                        }
                        chosenPrimary = routed
                    } else {
                        let intendedTarget: ResolvedModelTarget
                        if requiresVision {
                            intendedTarget = conversation.assistanceSettings.imageTarget ?? basePrimary
                        } else if AssistancePolicy.isCode(text: text, attachments: attachments),
                                  let code = conversation.assistanceSettings.codeTarget {
                            intendedTarget = code
                        } else {
                            intendedTarget = basePrimary
                        }
                        let earlyBackups = AssistancePolicy.fallbacks(
                            after: intendedTarget,
                            settings: conversation.assistanceSettings,
                            providers: providers,
                            requiresVision: requiresVision
                        )
                        guard !earlyBackups.isEmpty else { return nil }
                        chosenPrimary = intendedTarget
                    }
                } else if let live = AssistancePolicy.resolve(basePrimary, providers: providers) {
                    chosenPrimary = live
                } else {
                    let earlyBackups = kind == .shortcut ? [] : AssistancePolicy.fallbacks(
                        after: basePrimary,
                        settings: conversation.assistanceSettings,
                        providers: providers,
                        requiresVision: requiresVision
                    )
                    guard !earlyBackups.isEmpty else { return nil }
                    chosenPrimary = basePrimary
                }
            }

            let backups = kind == .shortcut ? [] : AssistancePolicy.fallbacks(
                after: chosenPrimary,
                settings: conversation.assistanceSettings,
                providers: providers,
                requiresVision: requiresVision
            )
            slotsTargets = [[chosenPrimary] + backups]
        }
        return SendTargets(
            candidates: slotsTargets,
            routeNotice: routeNotice,
            groupMentions: groupMentions,
            mentionOnly: mentionOnly
        )
    }

    static func replyTarget(_ message: ChatMessage, in conversation: Conversation, providers: [ProviderConfig]) -> ResolvedModelTarget? {
        guard let id = message.providerID else {
            return conversation.primaryTarget.flatMap { AssistancePolicy.resolve($0, providers: providers) }
        }
        guard let provider = providers.first(where: { $0.id == id && $0.isEnabled && !$0.isDeleted }),
              let model = provider.enabledModels.first(where: { $0.id == message.modelID }) else { return nil }
        return provider.makeTarget(for: model)
    }

    static func replyPersona(for message: ChatMessage, in conversation: Conversation, target: ResolvedModelTarget) -> GroupMember? {
        let meta = message.assistanceMetadata
        if let id = meta.groupMemberID, var member = conversation.groupMembers.first(where: { $0.id == id }) {
            // An alternate model may keep the public role and AI attribution, but receives none of the bound samples.
            if member.target.id != target.id {
                member.persona = member.isSimulatedPersona ? GroupPersona() : nil
                member.bookFriend = nil
            }
            if member.persona == nil, meta.isPersonaSimulation { member.persona = GroupPersona() }
            return member
        }
        guard let name = meta.groupMemberName, !name.isEmpty else { return nil }
        var historical = GroupMember(
            id: meta.groupMemberID ?? UUID(),
            name: name,
            title: meta.groupMemberTitle ?? "",
            avatarEmoji: meta.groupMemberEmoji ?? "🤖",
            accentHex: message.accentHex,
            rolePrompt: "",
            target: target
        )
        if meta.isPersonaSimulation { historical.persona = GroupPersona() }
        return historical
    }

    static func titleTarget(in conversation: Conversation, providers: [ProviderConfig]) -> ResolvedModelTarget? {
        if let utility = AppPreferences.shared.resolvedUtilityTarget(in: providers) {
            return utility
        }
        let target = conversation.primaryTarget
            ?? conversation.activeGroupMembers.first?.target
            ?? conversation.arenaTargets.first
            ?? availableTargets(from: providers).first
        return target.flatMap { AssistancePolicy.resolve($0, providers: providers) }
    }

    static func rollingSummaryTarget(in conversation: Conversation, providers: [ProviderConfig]) -> ResolvedModelTarget? {
        if let utility = AppPreferences.shared.resolvedUtilityTarget(in: providers) { return utility }
        guard let primary = conversation.primaryTarget else { return nil }
        return AssistancePolicy.resolve(primary, providers: providers)
    }

    static func resolveFriendTarget(
        for subject: FriendMemorySubject,
        in conversation: Conversation,
        providers: [ProviderConfig]
    ) -> ResolvedModelTarget? {
        if let utility = AppPreferences.shared.resolvedUtilityTarget(in: providers) {
            return utility
        }
        if conversation.isGroupMode {
            if let matchingMember = conversation.activeGroupMembers.first(where: {
                FriendMemoryStore.SubjectMatch.matches(member: $0, subject: subject)
            }) ?? conversation.groupMembers.first(where: {
                FriendMemoryStore.SubjectMatch.matches(member: $0, subject: subject)
            }), let resolved = AssistancePolicy.resolve(matchingMember.target, providers: providers) {
                return resolved
            }
            return nil
        } else {
            if let privatePersona = conversation.assistanceSettings.privatePersona {
                return AssistancePolicy.resolve(privatePersona.target, providers: providers)
            }
            if let primary = conversation.primaryTarget,
               let resolved = AssistancePolicy.resolve(primary, providers: providers) {
                return resolved
            }
            return nil
        }
    }

    static func replyFallbacks(
        for message: ChatMessage,
        after target: ResolvedModelTarget,
        in conversation: Conversation,
        providers: [ProviderConfig],
        requiresVision: Bool = false
    ) -> [ResolvedModelTarget] {
        guard !conversation.isGroupMode, !conversation.isArenaMode, !message.isSynthesis,
              message.comparisonGroupID == nil, message.assistanceMetadata.groupMemberID == nil,
              message.assistanceMetadata.groupMemberName?.isEmpty != false else { return [] }
        return AssistancePolicy.fallbacks(
            after: target,
            settings: conversation.assistanceSettings,
            providers: providers,
            requiresVision: requiresVision
        )
    }

    static func automaticAIRecipientPlan(
        in conversation: Conversation,
        providers: [ProviderConfig],
        answerTargets: [ResolvedModelTarget],
        omitMemory: Bool = false,
        includeAutoTitle: Bool = false,
        memoryStore: FriendMemoryStore = .shared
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
            add(
                rollingSummaryTarget(in: conversation, providers: providers),
                purpose: .rollingSummary,
                usualProviders: answerProviders
            )
        }
        if !useOnDeviceUtilities, includeAutoTitle, conversation.assistanceSettings.autoGenerateTitle {
            add(
                titleTarget(in: conversation, providers: providers),
                purpose: .automaticTitle,
                usualProviders: Set(answerTargets.map(\.providerID))
            )
        }
        if !useOnDeviceUtilities, !omitMemory, AppPreferences.shared.friendMemoryInterval > 0 {
            let answerIDs = Set(answerTargets.map(\.id))
            for subject in FriendMemorySubject.subjects(in: conversation) {
                let record = memoryStore.record(for: subject)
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
                add(
                    resolveFriendTarget(for: subject, in: conversation, providers: providers),
                    purpose: .friendMemory,
                    friendKey: subject.friendKey,
                    usualProviders: friendProviders
                )
            }
        }
        return .init(conversationID: conversation.id, entries: entries)
    }
}
