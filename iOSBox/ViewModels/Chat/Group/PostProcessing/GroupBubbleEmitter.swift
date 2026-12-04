import Foundation
import SwiftData

/// Applies post-stream annotations (host-question flag, reply quote, bystander emoji reaction)
/// and emits natural two-bubble burst segments with safe text restoration on mid-burst cancellation.
@MainActor
struct GroupBubbleEmitter {
    let burstDelay: Duration

    init(burstDelay: Duration = .milliseconds(200)) {
        self.burstDelay = burstDelay
    }

    func finalizeAndEmit(
        replyMsg: ChatMessage,
        step: GroupOpening.Step,
        target: ResolvedModelTarget,
        directive: GroupTurnDirective,
        settings: AssistanceSettings,
        activeMembers: [GroupMember],
        priorActive: [ChatMessage],
        shouldUseTree: Bool,
        conversation: Conversation,
        context: ModelContext,
        roundMessages: inout [ChatMessage]
    ) async -> String {
        var updatedMeta = replyMsg.assistanceMetadata
        if directive.asksHost {
            updatedMeta.groupAskedHost = true
        }
        if let quote = GroupReplyPostProcessor.resolveReplyQuote(
            for: step.member,
            visibleReply: replyMsg.content,
            directive: directive,
            intent: step.intent,
            roundMessages: roundMessages,
            activeMembers: activeMembers
        ) {
            updatedMeta.groupReplyToMessageID = quote.messageID
            updatedMeta.groupReplyToSpeaker = quote.speakerName
            updatedMeta.groupReplyToExcerpt = quote.excerpt
        }
        replyMsg.assistanceMetadata = updatedMeta

        if let reactionEmoji = directive.reactionEmoji {
            let targetForReaction: ChatMessage? = roundMessages.last ?? priorActive.last
            if let targetForReaction, ChatExecutionUtilities.isAlive(targetForReaction) {
                var targetMeta = targetForReaction.assistanceMetadata
                if targetMeta.groupReactions.count < 2,
                   let reaction = GroupReplyPostProcessor.pickBystanderReaction(
                       emojiHint: reactionEmoji,
                       excludingMemberIDs: Set([step.member.id] + targetMeta.groupReactions.map(\.memberID)),
                       activeMembers: activeMembers
                   ) {
                    targetMeta.groupReactions.append(reaction)
                    targetForReaction.assistanceMetadata = targetMeta
                }
            }
        }

        let fullTextForRouting = replyMsg.content
        let burstParts = replyMsg.errorMessage == nil
            ? GroupReplyPostProcessor.splitShortBubbles(
                fullTextForRouting,
                style: settings.groupSpeechStyle,
                enabled: settings.groupSplitShortBubbles,
                intent: step.intent
            )
            : [fullTextForRouting]

        guard burstParts.count > 1 else {
            roundMessages.append(replyMsg)
            return fullTextForRouting
        }

        replyMsg.content = burstParts[0]
        try? context.save()
        roundMessages.append(replyMsg)
        var lastEmittedBubble = replyMsg

        for segIdx in 1..<burstParts.count {
            if burstDelay > .zero {
                try? await Task.sleep(for: burstDelay)
            }
            if Task.isCancelled || !ChatExecutionUtilities.isAlive(conversation) {
                if ChatExecutionUtilities.isAlive(lastEmittedBubble) {
                    if segIdx == 1 {
                        lastEmittedBubble.content = fullTextForRouting
                    } else {
                        let remainingText = burstParts[segIdx...].joined(separator: "\n\n")
                        lastEmittedBubble.content = lastEmittedBubble.content.isEmpty
                            ? remainingText
                            : (lastEmittedBubble.content + "\n\n" + remainingText)
                    }
                    if directive.asksHost {
                        var restoredMeta = lastEmittedBubble.assistanceMetadata
                        restoredMeta.groupAskedHost = true
                        lastEmittedBubble.assistanceMetadata = restoredMeta
                    }
                    try? context.save()
                }
                break
            }

            let burstSort = conversation.nextMessageSortIndex()
            let extraBubble = ChatMessage(
                role: .assistant,
                content: burstParts[segIdx],
                target: target,
                comparisonGroupID: nil,
                isSelectedInGroup: true,
                isStreaming: false,
                sortIndex: burstSort
            )
            extraBubble.accentHex = step.member.accentHex
            extraBubble.parentMessageID = shouldUseTree ? lastEmittedBubble.id : nil
            var extraMeta = AssistanceMetadata()
            extraMeta.groupMemberID = step.member.id
            extraMeta.groupMemberName = step.member.name
            extraMeta.isPersonaSimulation = step.member.isSimulatedPersona
            extraMeta.groupMemberTitle = step.member.title
            extraMeta.groupMemberEmoji = step.member.avatarEmoji
            extraMeta.omittedKnowledge = replyMsg.assistanceMetadata.omittedKnowledge
            extraMeta.omittedMemory = replyMsg.assistanceMetadata.omittedMemory
            extraMeta.selectedMemoryIDs = replyMsg.assistanceMetadata.selectedMemoryIDs
            extraMeta.bookReply = replyMsg.assistanceMetadata.bookReply
            extraMeta.personaExcerpts = replyMsg.assistanceMetadata.personaExcerpts
            let isLastSegment = segIdx == burstParts.count - 1
            if directive.asksHost {
                var prevMeta = lastEmittedBubble.assistanceMetadata
                prevMeta.groupAskedHost = false
                lastEmittedBubble.assistanceMetadata = prevMeta
                if isLastSegment {
                    extraMeta.groupAskedHost = true
                }
            }
            extraBubble.assistanceMetadata = extraMeta
            extraBubble.conversation = conversation
            conversation.messages.append(extraBubble)
            context.insert(extraBubble)
            if shouldUseTree {
                conversation.activeLeafMessageID = extraBubble.id
            }
            try? context.save()
            roundMessages.append(extraBubble)
            lastEmittedBubble = extraBubble
        }

        return fullTextForRouting
    }
}
