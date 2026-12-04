import Foundation

/// Pure speaker selection, opening plan calculation, relevance ranking, and relay turn routing
/// for multi-persona roundtable discussions.
@MainActor
enum GroupSpeakerScheduler {
    static func groupOpening(
        _ action: GroupOpeningAction,
        in conversation: Conversation,
        providers: [ProviderConfig],
        prior: [ChatMessage],
        speakingMode: GroupSpeakingMode
    ) -> GroupOpening? {
        var roster = conversation.activeGroupMembers.compactMap { member -> GroupMember? in
            guard let target = AssistancePolicy.resolve(member.target, providers: providers) else { return nil }
            var resolved = member
            resolved.target = target
            return resolved
        }
        let limit = conversation.assistanceSettings.groupMaxRelayTurns
        switch action {
        case .question(let text, let requested):
            let mentions = requested.map { selection in
                GroupMentionParseResult(
                    mentionsAll: selection.mentionsAll,
                    members: selection.members.compactMap { selected in
                        roster.first { $0.id == selected.id && $0.target.id == selected.target.id }
                    }
                )
            }
            if speakingMode == .mentionOnly, let mentions {
                roster = roster.filter { mentions.members.contains($0) }
            }
            let planned = selectInitialPlan(
                userText: text,
                activeMembers: roster,
                speakingMode: speakingMode,
                maxRelayTurns: limit,
                priorMessages: prior,
                resolvedMentions: mentions
            )
            guard !planned.isEmpty else { return nil }
            let explicit = planned.contains(where: \.explicitMention)
            let dynamic = speakingMode == .smartRelay
            let steps = dynamic && !explicit ? Array(planned.prefix(1)) : planned
            let maximum = maximumTurnsForUserMessage(
                speakingMode: speakingMode,
                plannedCount: planned.count,
                explicitMentions: explicit,
                activeCount: roster.count,
                configuredLimit: limit
            )
            return GroupOpening(
                roster: roster,
                steps: steps.map { ($0.member, $0.intent, !dynamic && !explicit) },
                maxTurns: maximum,
                dynamic: dynamic
            )

        case .followUp(let action):
            guard !roster.isEmpty else { return nil }
            switch action {
            case .continueDiscussion:
                let last = prior.last(where: { $0.role == .assistant })?.assistanceMetadata.groupMemberID
                let index = roster.firstIndex { $0.id == last }.map { ($0 + 1) % roster.count } ?? 0
                let dynamic = speakingMode != .mentionOnly
                let maximum = dynamic ? min(max(limit, 2), max(roster.count, 2)) : 1
                return GroupOpening(
                    roster: roster,
                    steps: [(roster[index], .rebuttal, false)],
                    maxTurns: maximum,
                    dynamic: dynamic
                )
            case .vote:
                return GroupOpening(
                    roster: roster,
                    steps: roster.map { ($0, .vote, false) },
                    maxTurns: roster.count,
                    dynamic: false
                )
            case .summary(let preferred):
                guard let chosen = roster.first(where: { $0.id == preferred.id && $0.target.id == preferred.target.id }) else {
                    return nil
                }
                return GroupOpening(
                    roster: roster,
                    steps: [(chosen, .summarize, false)],
                    maxTurns: 1,
                    dynamic: false
                )
            }
        }
    }

    static func groupSummarizer(
        _ preferred: GroupMember?,
        in conversation: Conversation,
        providers: [ProviderConfig]
    ) -> (member: GroupMember, target: ResolvedModelTarget)? {
        let candidates = conversation.activeGroupMembers.reversed()
        for member in candidates {
            if let preferred, preferred.id != member.id || preferred.target.id != member.target.id { continue }
            if let target = AssistancePolicy.resolve(member.target, providers: providers),
               providers.contains(where: { $0.id == target.providerID && $0.hasConfiguredChatAPI }) {
                return (member, target)
            }
        }
        return nil
    }

    static func groupTurnOptions(in active: [ChatMessage]) -> AssistanceMetadata {
        guard let lastUser = active.lastIndex(where: { $0.role == .user }) else { return AssistanceMetadata() }
        var original = active[lastUser].assistanceMetadata
        let answers = active[lastUser...].filter { $0.role == .assistant }.map(\.assistanceMetadata)
        original.selectedMemoryIDs = original.selectedMemoryIDs ?? answers.compactMap(\.selectedMemoryIDs).first
        original.omittedMemory = original.omittedMemory || answers.contains(where: \.omittedMemory)
        original.omittedKnowledge = original.omittedKnowledge || answers.contains(where: \.omittedKnowledge)
        return original
    }

    static func maximumTurnsForUserMessage(
        speakingMode: GroupSpeakingMode,
        plannedCount: Int,
        explicitMentions: Bool,
        activeCount: Int,
        configuredLimit: Int
    ) -> Int {
        guard plannedCount > 0 else { return 0 }
        guard speakingMode == .smartRelay else { return plannedCount }
        return explicitMentions ? max(plannedCount, configuredLimit) : min(max(configuredLimit, 1), max(activeCount + 1, 2))
    }

    static func selectInitialPlan(
        userText: String,
        activeMembers: [GroupMember],
        speakingMode: GroupSpeakingMode,
        maxRelayTurns: Int,
        priorMessages: [ChatMessage],
        resolvedMentions: GroupMentionParseResult? = nil
    ) -> [(member: GroupMember, intent: GroupSpeechIntent, explicitMention: Bool)] {
        guard !activeMembers.isEmpty else { return [] }
        let mentions = resolvedMentions ?? GroupMentionParser.extractMentions(in: userText, activeMembers: activeMembers)

        if mentions.mentionsAll {
            return mentions.members.enumerated().map { idx, m in
                let intent: GroupSpeechIntent = idx == 0 ? .openPerspective : (idx % 2 == 1 ? .rebuttal : .alternative)
                return (m, intent, true)
            }
        }

        if !mentions.members.isEmpty {
            return mentions.members.enumerated().map { idx, m in
                let intent: GroupSpeechIntent = idx == 0 ? .openPerspective : .rebuttal
                return (m, intent, true)
            }
        }

        switch speakingMode {
        case .mentionOnly:
            return []

        case .roundRobin:
            let lastSpeakerID = priorMessages.last(where: { $0.role == .assistant })?.assistanceMetadata.groupMemberID
            let startOffset: Int
            if let lastSpeakerID, let lastIdx = activeMembers.firstIndex(where: { $0.id == lastSpeakerID }) {
                startOffset = (lastIdx + 1) % activeMembers.count
            } else {
                startOffset = 0
            }
            return (0..<activeMembers.count).map { step in
                let member = activeMembers[(startOffset + step) % activeMembers.count]
                let intent: GroupSpeechIntent
                switch step {
                case 0: intent = .openPerspective
                case 1: intent = .rebuttal
                case activeMembers.count - 1 where activeMembers.count >= 3: intent = .mediate
                default: intent = .alternative
                }
                return (member, intent, false)
            }

        case .smartRelay:
            let lastSpeakerID = priorMessages.last(where: { $0.role == .assistant })?.assistanceMetadata.groupMemberID
            let ranked = rankMembersByRelevance(
                query: userText,
                members: activeMembers,
                penalizingMemberID: lastSpeakerID
            )
            guard !ranked.isEmpty else { return [] }
            let count = min(max(maxRelayTurns, 1), activeMembers.count)
            return Array(ranked.prefix(count)).enumerated().map { idx, m in
                let intent: GroupSpeechIntent = idx == 0 ? .openPerspective : (idx == 1 ? .rebuttal : .alternative)
                return (m, intent, false)
            }
        }
    }

    static func selectNextRelaySpeaker(
        after speaker: GroupMember,
        visibleReply: String,
        directive: GroupTurnDirective,
        activeMembers: [GroupMember],
        spokenMemberIDs: Set<UUID>,
        turnsCompleted: Int,
        maxRelayTurns: Int,
        speakingMode: GroupSpeakingMode
    ) -> (member: GroupMember, intent: GroupSpeechIntent)? {
        guard turnsCompleted < maxRelayTurns else { return nil }
        if directive.asksHost || directive.nextTargetRaw?.uppercased() == "HOST" {
            return nil
        }

        // 1. Explicit inline @mention from the AI speaker takes highest priority!
        let inlineMentions = GroupMentionParser.extractMentions(in: visibleReply, activeMembers: activeMembers)
        if let calledPeer = inlineMentions.members.first(where: { $0.id != speaker.id }) {
            let intent = directive.suggestedIntent ?? .rebuttal
            return (calledPeer, intent)
        }

        if speakingMode == .mentionOnly {
            return nil
        }

        // 2. Tail-tag `next` directive
        if let rawNext = directive.nextTargetRaw {
            if rawNext.uppercased() == "NONE" && turnsCompleted >= 2 {
                return nil
            }
            let cleaned = rawNext.hasPrefix("@") ? rawNext : "@\(rawNext)"
            let tagMentions = GroupMentionParser.extractMentions(in: cleaned, activeMembers: activeMembers)
            if let nextPeer = tagMentions.members.first(where: { $0.id != speaker.id && !spokenMemberIDs.contains($0.id) }) {
                let fallbackIntent: GroupSpeechIntent = (turnsCompleted + 1 == maxRelayTurns && turnsCompleted >= 2) ? .mediate : .rebuttal
                return (nextPeer, directive.suggestedIntent ?? fallbackIntent)
            }
        }

        // 3. Complementary unvisited speaker in the room
        let remaining = activeMembers.filter { !spokenMemberIDs.contains($0.id) && $0.id != speaker.id }
        guard let nextMember = rankMembersByRelevance(query: visibleReply, members: remaining, penalizingMemberID: speaker.id).first else {
            return nil
        }

        let defaultIntent: GroupSpeechIntent
        if turnsCompleted == 1 {
            defaultIntent = .rebuttal
        } else if turnsCompleted + 1 >= maxRelayTurns {
            defaultIntent = .mediate
        } else {
            defaultIntent = .alternative
        }
        return (nextMember, directive.suggestedIntent ?? defaultIntent)
    }

    static func rankMembersByRelevance(
        query: String,
        members: [GroupMember],
        penalizingMemberID: UUID?
    ) -> [GroupMember] {
        let q = query.lowercased()
        let scored = members.enumerated().map { index, member -> (index: Int, score: Int, member: GroupMember) in
            var score = 0
            let profile = "\(member.name) \(member.title) \(member.rolePrompt)".lowercased()

            let asciiWords = profile
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 3 }
            for word in Set(asciiWords) where q.contains(word) {
                score += 6
            }

            let cjkScalars = Array(q.unicodeScalars.filter { $0.value >= 0x4E00 && $0.value <= 0x9FFF })
            if cjkScalars.count >= 2 {
                for i in 0..<(min(cjkScalars.count - 1, 60)) {
                    let bigram = String(String.UnicodeScalarView([cjkScalars[i], cjkScalars[i + 1]]))
                    if profile.contains(bigram) {
                        score += 4
                    }
                }
            }

            if member.id == penalizingMemberID {
                score -= 5
            }
            return (index, score, member)
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                return lhs.index < rhs.index
            }
            .map(\.member)
    }
}
