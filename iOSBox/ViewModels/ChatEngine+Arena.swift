import Foundation
import SwiftData

extension ChatEngine {
    // MARK: - Arena Comparison & Synthesis

    /// Promotes a single-chat assistant reply into a side-by-side comparison group with a second model.
    func compareWithAnotherModel(
        assistantMessage: ChatMessage,
        secondTarget: ResolvedModelTarget,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) {
        ArenaRunner.compareWithAnotherModel(
            engine: self,
            assistantMessage: assistantMessage,
            secondTarget: secondTarget,
            in: conversation,
            providers: providers,
            context: context
        )
    }

    @discardableResult
    func synthesize(
        groupID: UUID,
        target: ResolvedModelTarget,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) -> SynthesisOutcome {
        ArenaRunner.synthesize(
            engine: self,
            groupID: groupID,
            target: target,
            in: conversation,
            providers: providers,
            context: context
        )
    }

    func selectContextReply(_ reply: ChatMessage, in conversation: Conversation, context: ModelContext) throws {
        try ArenaRunner.selectContextReply(
            engine: self,
            reply: reply,
            in: conversation,
            context: context
        )
    }
}
