#if DEBUG && targetEnvironment(simulator)
import SwiftUI

enum TimelineOutputKind {
    case stream, transcript

    init?(arguments: [String]) {
        if arguments.contains("-ui-test-stream-output") { self = .stream }
        else if arguments.contains("-ui-test-transcript-output") { self = .transcript }
        else { return nil }
    }
}

/// Advances the real chat stream or transcript one batch per tap inside the in-memory UI test workspace.
struct TimelineOutputFixture<Timeline: View>: View {
    let kind: TimelineOutputKind
    let chat: Conversation
    @ViewBuilder let timeline: (LiveVoiceRuntime?) -> Timeline
    @State private var voice = LiveVoiceRuntime()
    @State private var slot: StreamingSlotState?
    @State private var batch = 0

    var body: some View {
        VStack(spacing: 0) {
            Button(action: advance) { Text(verbatim: "Advance fixture output: \(batch)") }
                .accessibilityIdentifier("fixture.advanceOutput")
            timeline(kind == .transcript ? voice : nil)
        }
        .onDisappear {
            if let slot {
                ConversationSessionStore.shared.finishSlot(messageID: slot.messageID, conversationID: chat.id)
                self.slot = nil
            }
        }
    }

    private func advance() {
        batch += 1
        let paragraphs = (1...8).map { "Batch \(batch), observation \($0)." }
        switch kind {
        case .stream:
            if slot == nil {
                guard let reply = chat.messages.max(by: { $0.sortIndex < $1.sortIndex }),
                      reply.role == .assistant else { return }
                let buffer = StreamingSlotState(messageID: reply.id, conversationID: chat.id, initialContent: reply.content)
                ConversationSessionStore.shared.registerSlot(buffer)
                reply.isStreaming = true
                slot = buffer
            }
            slot?.appendContent("\n\n" + paragraphs.joined(separator: "\n\n"))
        case .transcript:
            if voice.transcript.lines.isEmpty { voice.transcript.lines.append(.init(role: .assistant, text: "")) }
            voice.transcript.lines[0].text += paragraphs.joined(separator: "\n") + "\n"
        }
    }
}
#endif
