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
                    members: selection.members.compactMap { selected in roster.first { matches($0, selected) } }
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
                let index = nextRotationIndex(after: lastAssistantMemberID(in: prior), in: roster)
                let dynamic = speakingMode != .mentionOnly
                let maximum = dynamic ? min(max(limit, 2), max(roster.count, 2)) : 1
                return GroupOpening(roster: roster, steps: [(roster[index], .rebuttal, false)], maxTurns: maximum, dynamic: dynamic)
            case .vote:
                return GroupOpening(roster: roster, steps: roster.map { ($0, .vote, false) }, maxTurns: roster.count, dynamic: false)
            case .summary(let preferred):
                guard let chosen = roster.first(where: { matches($0, preferred) }) else { return nil }
                return GroupOpening(roster: roster, steps: [(chosen, .summarize, false)], maxTurns: 1, dynamic: false)
            }
        }
    }

    static func groupSummarizer(
        _ preferred: GroupMember?,
        in conversation: Conversation,
        providers: [ProviderConfig]
    ) -> (member: GroupMember, target: ResolvedModelTarget)? {
        for member in conversation.activeGroupMembers.reversed() {
            if let preferred, !matches(member, preferred) { continue }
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
            let startOffset = nextRotationIndex(after: lastAssistantMemberID(in: priorMessages), in: activeMembers)
            return (0..<activeMembers.count).map { step in
                let member = activeMembers[(startOffset + step) % activeMembers.count]
                let intent: GroupSpeechIntent = switch step {
                case 0: .openPerspective
                case 1: .rebuttal
                case activeMembers.count - 1 where activeMembers.count >= 3: .mediate
                default: .alternative
                }
                return (member, intent, false)
            }

        case .smartRelay:
            let ranked = rankMembersByRelevance(
                query: userText, members: activeMembers, penalizingMemberID: lastAssistantMemberID(in: priorMessages)
            )
            guard !ranked.isEmpty else { return [] }
            let count = min(max(maxRelayTurns, 1), activeMembers.count)
            return ranked.prefix(count).enumerated().map { idx, m in
                (m, idx == 0 ? .openPerspective : (idx == 1 ? .rebuttal : .alternative), false)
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
        guard turnsCompleted < maxRelayTurns,
              !directive.asksHost, directive.nextTargetRaw?.uppercased() != "HOST" else { return nil }

        // 1. Explicit inline @mention from the AI speaker takes highest priority!
        let inlineMentions = GroupMentionParser.extractMentions(in: visibleReply, activeMembers: activeMembers)
        if let calledPeer = inlineMentions.members.first(where: { $0.id != speaker.id }) {
            return (calledPeer, directive.suggestedIntent ?? .rebuttal)
        }
        if speakingMode == .mentionOnly { return nil }

        // 2. Tail-tag `next` directive
        if let rawNext = directive.nextTargetRaw {
            if rawNext.uppercased() == "NONE" && turnsCompleted >= 2 { return nil }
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

        let defaultIntent: GroupSpeechIntent = turnsCompleted == 1 ? .rebuttal
            : (turnsCompleted + 1 >= maxRelayTurns ? .mediate : .alternative)
        return (nextMember, directive.suggestedIntent ?? defaultIntent)
    }

    static func rankMembersByRelevance(query: String, members: [GroupMember], penalizingMemberID: UUID?) -> [GroupMember] {
        let q = query.lowercased()
        let cjkScalars = Array(q.unicodeScalars.filter { $0.value >= 0x4E00 && $0.value <= 0x9FFF })
        let cjkBigrams: [String] = cjkScalars.count >= 2
            ? (0..<min(cjkScalars.count - 1, 60)).map { String(String.UnicodeScalarView([cjkScalars[$0], cjkScalars[$0 + 1]])) }
            : []

        let scored = members.enumerated().map { index, member -> (index: Int, score: Int, member: GroupMember) in
            let profile = "\(member.name) \(member.title) \(member.rolePrompt)".lowercased()
            let asciiWords = Set(profile.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 3 })
            var score = asciiWords.reduce(into: 0) { if q.contains($1) { $0 += 6 } }
            for bigram in cjkBigrams where profile.contains(bigram) { score += 4 }
            if member.id == penalizingMemberID { score -= 5 }
            return (index, score, member)
        }
        return scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }.map(\.member)
    }

    private static func matches(_ lhs: GroupMember, _ rhs: GroupMember) -> Bool {
        lhs.id == rhs.id && lhs.target.id == rhs.target.id
    }

    private static func lastAssistantMemberID(in messages: [ChatMessage]) -> UUID? {
        messages.last(where: { $0.role == .assistant })?.assistanceMetadata.groupMemberID
    }

    private static func nextRotationIndex(after lastID: UUID?, in members: [GroupMember]) -> Int {
        lastID.flatMap { id in members.firstIndex { $0.id == id } }.map { ($0 + 1) % members.count } ?? 0
    }
}
