import SwiftData
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

extension ComposerBarView {
    var microphoneButton: some View {
        Group {
            if speech.isRecording {
                Button { speech.stopDictation() } label: { microphoneIcon }
                    .accessibilityLabel("停止语音输入")
            } else {
                Menu {
                    if let onOpenLiveCall {
                        Button(action: onOpenLiveCall) { Label("实时通话", systemImage: "waveform.circle") }
                            .accessibilityIdentifier("chatComposer.liveCall")
                    }
                    Button { startDictation() } label: { Label("语音输入", systemImage: "mic") }
                    if let onOpenAudioTranscription {
                        Button {
                            isCapabilityDrawerOpen = false
                            onOpenAudioTranscription()
                        } label: { Label("音频纪要", systemImage: "waveform") }
                    }
                } label: { microphoneIcon }
                .accessibilityLabel("语音")
            }
        }
        .buttonStyle(.plain)
        .disabled(!speech.isRecording && (!draft.isLoaded || isGenerating))
        .accessibilityIdentifier("chatComposer.voice")
    }

    var microphoneIcon: some View {
        Image(systemName: speech.isRecording ? "mic.fill" : "mic")
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(speech.isRecording ? .red : .secondary)
            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
    }
    func startDictation() {
        dictationBaseText = draft.text
        speech.startDictation(onTranscript: Self.dictationHandler(for: draft, speech: speech))
    }

    static func dictationHandler(for draft: ChatDraftState, speech: SpeechService) -> (String) -> Void {
        let baseText = draft.text
        var lastTranscriptText = baseText
        return { transcript in
            guard !draft.isDeleted, draft.text == lastTranscriptText else {
                speech.stopDictationIfActive()
                return
            }
            lastTranscriptText = applyingDictationTranscript(transcript, toBase: baseText)
            draft.text = lastTranscriptText
        }
    }

    @MainActor
    @discardableResult
    static func handleConversationSwitch(
        from oldID: UUID,
        to newID: UUID,
        speech: SpeechService,
        dictationBaseText: inout String
    ) -> Bool {
        guard oldID != newID else { return false }
        speech.stopDictationIfActive()
        dictationBaseText = ""
        return true
    }

    static func applyingDictationTranscript(_ transcript: String, toBase baseText: String) -> String {
        let prefix = baseText.trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? transcript : "\(prefix) \(transcript)"
    }
    var recordingBanner: some View {
        HStack(spacing: DS.Spacing.sm) {
            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
            Text("正在聆听，请直接说话…")
                .font(.caption.weight(.medium))
                .foregroundStyle(DS.StatusText.error)
            Spacer()
            Button("完成") {
                speech.stopDictation()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(theme.readableText)
        }
        .padding(.horizontal, DS.Spacing.md)
        .padding(.vertical, DS.Spacing.xs)
        .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        .padding(.horizontal, DS.Spacing.md)
    }
}
