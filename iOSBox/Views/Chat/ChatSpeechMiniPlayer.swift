import SwiftUI

/// Isolated floating TTS mini-player bar so observing `SpeechService` state does not
/// invalidate `ChatDetailView` or individual message rows in the timeline.
struct ChatSpeechMiniPlayer: View {
    let conversationID: UUID
    let onJumpToMessage: (UUID) -> Void

    @Environment(AppEnvironment.self) private var injectedEnvironment: AppEnvironment?
    @State private var fallbackSpeech = SpeechService.shared

    private var speech: SpeechService { injectedEnvironment?.speech ?? fallbackSpeech }
    private var theme: DS.AccentTheme { (injectedEnvironment?.preferences ?? .shared).accentTheme }

    var body: some View {
        if let messageID = speech.speakingMessageID {
            let canJump = speech.speakingConversationID == nil || speech.speakingConversationID == conversationID
            HStack(spacing: DS.Spacing.sm) {
                Button {
                    if canJump {
                        onJumpToMessage(messageID)
                    }
                } label: {
                    HStack(spacing: DS.Spacing.sm) {
                        if speech.isSynthesizingCloudSpeech {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 22, height: 22)
                        } else {
                            Image(systemName: speech.isPaused ? "speaker.slash" : "waveform")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(theme.readableText)
                                .frame(width: 22, height: 22)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(statusTitle)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(theme.readableText)
                            if !speech.speakingPreviewText.isEmpty {
                                Text(verbatim: speech.speakingPreviewText)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canJump)
                .accessibilityLabel(statusTitle)
                .accessibilityHint(canJump ? Text("定位到正在朗读的消息") : Text(verbatim: ""))
                .accessibilityIdentifier("speech.jump")

                Menu {
                    ForEach(SpeechPlaybackRate.allCases) { rate in
                        Button {
                            AppPreferences.shared.triggerSelectionHaptic()
                            speech.setPlaybackRate(rate)
                        } label: {
                            if speech.playbackRate == rate {
                                Label(rate.label, systemImage: "checkmark")
                            } else {
                                Text(verbatim: rate.label)
                            }
                        }
                    }
                } label: {
                    Text(verbatim: speech.playbackRate.label)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .padding(.horizontal, DS.Spacing.sm)
                        .padding(.vertical, 5)
                        .background(DS.Surface.subtle, in: Capsule())
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("朗读倍速")
                .accessibilityValue(Text(verbatim: speech.playbackRate.label))
                .accessibilityIdentifier("speech.rate")

                Button {
                    AppPreferences.shared.triggerSelectionHaptic()
                    speech.togglePauseSpeaking()
                } label: {
                    Image(systemName: speech.isPaused ? "play.fill" : "pause.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel(speech.isPaused ? Text("继续朗读") : Text("暂停朗读"))
                .accessibilityIdentifier("speech.pauseResume")

                Button {
                    AppPreferences.shared.triggerLightHaptic()
                    speech.stopSpeaking()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("停止朗读")
                .accessibilityIdentifier("speech.stop")
            }
            .padding(.leading, DS.Spacing.md)
            .padding(.trailing, DS.Spacing.xs)
            .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
            )
            .padding(.horizontal, DS.Spacing.md)
            .padding(.top, DS.Spacing.xs)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("speech.miniPlayer")
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var statusTitle: LocalizedStringKey {
        if speech.isPaused {
            return "朗读已暂停"
        }
        if speech.isSynthesizingCloudSpeech {
            return "正在合成语音…"
        }
        return "正在朗读"
    }
}
