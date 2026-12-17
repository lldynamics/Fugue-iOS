#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import SwiftData
import FugueCore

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
    @State private var callWriter: ConversationVoiceWriter?
    @Environment(\.modelContext) private var context

    var body: some View {
        VStack(spacing: 0) {
            if ProcessInfo.processInfo.arguments.contains("-ui-test-live-controls") {
                Button(action: presentCall) { Text(verbatim: "Simulate live call") }
                    .accessibilityIdentifier("fixture.simulateCall")
            }
            Button(action: advance) { Text(verbatim: "Advance fixture output: \(batch)") }
                .accessibilityIdentifier("fixture.advanceOutput")
            timeline(kind == .transcript ? voice : nil)
        }
        .sheet(isPresented: Binding(get: { callWriter != nil }, set: { if !$0 { callWriter = nil } })) {
            ConversationVoiceView(chat: chat, omitMemory: true, voice: voice, writer: callWriter) { runtime in
                ScrollView { LiveTranscriptSection(transcript: runtime.transcript) }
            }
        }
        .onDisappear {
            if let slot {
                ConversationSessionStore.shared.finishSlot(messageID: slot.messageID, conversationID: chat.id)
                self.slot = nil
            }
        }
    }

    // Only reachable from the in-memory simulator fixture. No credentials, socket or microphone.
    private func presentCall() {
        let target = ProviderConfig(name: "Fixture", protocolType: .openAIResponses, baseURL: "https://api.openai.com/v1")
            .makeTarget(for: ModelSpec(id: "fixture"))
        voice.transcript.reset()
        voice.transcript.lines = [
            .init(role: .user, text: "I'll practise after class.", isFinal: true),
            .init(role: .assistant, text: "What would you like to learn?", isFinal: true)
        ]
        let id = UUID()
        voice.state.resetForStart(generation: id, tapToTalk: true)
        voice.state.phase = .active(generation: id)
        voice.state.connectedAt = Date()
        voice.meters.outputAudioLevel = 0.65
        callWriter = ConversationVoiceWriter(chat: chat, target: target, context: context)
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
