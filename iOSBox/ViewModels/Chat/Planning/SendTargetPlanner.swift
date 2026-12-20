import Foundation
import FugueCore
import FugueLLM

/// Stateless planning and routing helper resolving targets, fallbacks, personas,
/// book-friend spoiler limits, reply metadata, and automatic background AI recipients.
@MainActor
enum SendTargetPlanner {
    struct SendTargets {
        let candidates: [[ResolvedModelTarget]]
        let routeNotice: String?
        var startsWithFallback = false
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

    static func editOptions(question: ChatMessage, active: [ChatMessage], index: Int) -> GenerationOptions {
        let source = question.assistanceMetadata
        let next = active.dropFirst(index + 1).prefix(while: { $0.role != .user }).first { $0.role == .assistant }
        let reply = next.map { replyMetadata(for: $0, prior: [question]) }
        return GenerationOptions(
            selectedMemoryIDs: reply?.selectedMemoryIDs ?? source.selectedMemoryIDs,
            omitMemory: source.omittedMemory || reply?.omittedMemory == true,
            omitKnowledge: source.omittedKnowledge || reply?.omittedKnowledge == true,
            quotedExcerpt: source.quotedExcerpt, quoteOrigin: source.quoteOrigin,
            quotedMaterials: source.quotedMaterials, historySelection: source.historySelection
        )
    }

    static func replyMetadata(for assistant: ChatMessage, prior: [ChatMessage],
                              reviewedMemoryIDs: Set<UUID>? = nil) -> AssistanceMetadata {
        var meta = assistant.assistanceMetadata
        if let user = prior.last(where: { $0.role == .user }) {
            let scope = user.assistanceMetadata
            meta.omittedMemory = meta.omittedMemory || scope.omittedMemory
            meta.omittedKnowledge = meta.omittedKnowledge || scope.omittedKnowledge
            if let selected = scope.selectedMemoryIDs {
                meta.selectedMemoryIDs = meta.selectedMemoryIDs?.intersection(selected) ?? selected
            }
        } else {
            meta.omittedMemory = true
        }
        if let reviewedMemoryIDs {
            meta.selectedMemoryIDs = meta.selectedMemoryIDs?.intersection(reviewedMemoryIDs) ?? reviewedMemoryIDs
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
        override: ResolvedModelTarget? = nil
    ) -> SendTargets? {
        guard !conversation.isGroupMode else { return nil }
        let requiresVision = attachments.contains { $0.kind == .image }
        var routeNotice: String?
        func fallbacks(after target: ResolvedModelTarget) -> [ResolvedModelTarget] {
            kind == .shortcut ? [] : AssistancePolicy.fallbacks(
                after: target, settings: conversation.assistanceSettings, providers: providers, requiresVision: requiresVision
            )
        }
        let chosenPrimary: ResolvedModelTarget
        let backups: [ResolvedModelTarget]
        func promoteFallback(after intended: ResolvedModelTarget) -> SendTargets? {
            let chain = fallbacks(after: intended)
            guard let first = chain.first else { return nil }
            return SendTargets(candidates: [chain],
                routeNotice: String(localized: "备用切换：\(intended.providerName) · \(intended.modelDisplayName) → \(first.providerName) · \(first.modelDisplayName)"),
                startsWithFallback: true)
        }
        if let override {
            guard let resolved = AssistancePolicy.resolve(override, providers: providers, requiresVision: requiresVision) else { return nil }
            chosenPrimary = resolved
            backups = fallbacks(after: resolved)
            if resolved.id != conversation.primaryTarget?.id {
                routeNotice = String(localized: "本次指定：\(resolved.providerName) · \(resolved.modelDisplayName)")
            }
        } else {
            guard let basePrimary = conversation.primaryTarget else { return nil }
            if kind != .shortcut && conversation.assistanceSettings.automaticRouting {
                if let routed = AssistancePolicy.route(primary: basePrimary, settings: conversation.assistanceSettings,
                                                       text: text, attachments: attachments, providers: providers) {
                    if routed.id != basePrimary.id {
                        routeNotice = String(localized: "已按输入类型选择：\(routed.providerName) · \(routed.modelDisplayName)")
                    }
                    chosenPrimary = routed
                    backups = fallbacks(after: routed)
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
                    return promoteFallback(after: intendedTarget)
                }
            } else if let live = AssistancePolicy.resolve(basePrimary, providers: providers, requiresVision: requiresVision) {
                chosenPrimary = live
                backups = fallbacks(after: live)
            } else {
                return promoteFallback(after: basePrimary)
            }
        }
        return SendTargets(candidates: [[chosenPrimary] + backups], routeNotice: routeNotice)
    }

    static func replyTarget(_ message: ChatMessage, in conversation: Conversation, providers: [ProviderConfig]) -> ResolvedModelTarget? {
        guard let id = message.providerID else {
            return conversation.primaryTarget.flatMap { AssistancePolicy.resolve($0, providers: providers) }
        }
        return AssistancePolicy.resolve(providerID: id, modelID: message.modelID, providers: providers)
    }

    static func titleTarget(in conversation: Conversation, providers: [ProviderConfig]) -> ResolvedModelTarget? {
        if let utility = AppPreferences.shared.resolvedUtilityTarget(in: providers) {
            return utility
        }
        let target = conversation.primaryTarget
            ?? conversation.activeGroupMembers.first?.target
            ?? availableTargets(from: providers).first
        return target.flatMap { AssistancePolicy.resolve($0, providers: providers) }
    }

    static func personalMemoryTarget(answerTargets: [ResolvedModelTarget], providers: [ProviderConfig]) -> ResolvedModelTarget? {
        if let utility = AppPreferences.shared.resolvedUtilityTarget(in: providers) { return utility }
        let ready = Set(ProviderConfig.readyTargets(in: providers).map(\.id))
        return answerTargets.first { ready.contains($0.id) }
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
        if let utility = AppPreferences.shared.resolvedUtilityTarget(in: providers) { return utility }
        let candidate: ResolvedModelTarget? = if conversation.isGroupMode {
            (conversation.activeGroupMembers.first(where: { FriendMemoryStore.SubjectMatch.matches(member: $0, subject: subject) })
                ?? conversation.groupMembers.first(where: { FriendMemoryStore.SubjectMatch.matches(member: $0, subject: subject) }))?.target
        } else {
            conversation.assistanceSettings.privatePersona?.target ?? conversation.primaryTarget
        }
        return candidate.flatMap { AssistancePolicy.resolve($0, providers: providers) }
    }

    static func replyFallbacks(
        for message: ChatMessage,
        after target: ResolvedModelTarget,
        in conversation: Conversation,
        providers: [ProviderConfig],
        requiresVision: Bool = false
    ) -> [ResolvedModelTarget] {
        guard !conversation.isGroupMode, !message.isSynthesis,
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
        includePersonalMemory: Bool = false,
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
           !conversation.isGroupMode {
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
        if includePersonalMemory, conversation.assistanceSettings.project == nil, !useOnDeviceUtilities, !omitMemory, AppPreferences.shared.automaticPersonalMemory {
            add(personalMemoryTarget(answerTargets: answerTargets, providers: providers),
                purpose: .personalMemory, usualProviders: answerProviders)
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
