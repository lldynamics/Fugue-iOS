import Foundation
import FugueCore
import FugueLLM
import SwiftData
import SwiftUI

// MARK: - Editorial Live Transcript Section (Shared by Chat Timeline & Coach Studio)

struct LiveTranscriptSection: View {
    let transcript: LiveVoiceTranscriptStore
    var theme: DS.AccentTheme = AppPreferences.shared.accentTheme

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            ForEach(transcript.lines) { line in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(line.role == .user ? String(localized: "你") : String(localized: "模型"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(line.role == .user ? theme.readableText : DS.Surface.inkSecondary)
                        if line.interrupted {
                            DSBadge(text: "已打断", icon: "waveform.slash", style: .neutral)
                        } else if !line.isFinal {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }
                    Text(line.text)
                        .font(DS.Typography.prose(.callout, serif: AppPreferences.shared.literarySerifBody, weight: line.role == .user ? .medium : .regular))
                        .lineSpacing(3.5)
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier(line.role == .user ? "liveVoice.transcript.user" : "liveVoice.transcript.assistant")
                }
                .padding(DS.Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    line.role == .user ? theme.softFill : DS.Surface.card,
                    in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                        .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                )
            }
        }
    }
}

// MARK: - Smart Realtime Model Picker (OpenAI Realtime + Google Gemini Live)

struct RealtimeModelDiscoveryPicker: View {
    let providers: [ProviderConfig]
    @Binding var selectedProviderID: UUID?
    @AppStorage("model.openAIRealtimeID") private var openAIModel = RealtimeVoiceHostPolicy.defaultOpenAIModel
    @AppStorage("model.liveVoiceID") private var geminiModel = RealtimeVoiceHostPolicy.defaultGeminiModel
    @State private var showCustomModelInput = false

    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }

    var supportedProviders: [ProviderConfig] {
        providers.filter(LiveVoicePolicy.supports)
    }

    var selectedProvider: ProviderConfig? {
        supportedProviders.first { $0.id == selectedProviderID } ?? supportedProviders.first
    }

    var activeBackend: RealtimeVoiceBackend? {
        selectedProvider.flatMap(LiveVoicePolicy.backend)
    }

    var activeModelID: String {
        guard let backend = activeBackend else { return "" }
        switch backend {
        case .openAI:
            let trimmed = openAIModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? RealtimeVoiceHostPolicy.defaultOpenAIModel : trimmed
        case .gemini:
            let trimmed = geminiModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? RealtimeVoiceHostPolicy.defaultGeminiModel : trimmed
        }
    }

    private var modelBinding: Binding<String> {
        activeBackend == .gemini ? $geminiModel : $openAIModel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            if supportedProviders.count > 1 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("实时语音账号")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DS.Surface.inkSecondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DS.Spacing.xs) {
                            ForEach(supportedProviders) { provider in
                                let isSelected = selectedProvider?.id == provider.id
                                let backend = LiveVoicePolicy.backend(for: provider)
                                Button {
                                    selectedProviderID = provider.id
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: backend == .gemini ? "wand.and.stars" : "bolt.horizontal.circle")
                                            .font(.caption.weight(.semibold))
                                        Text(provider.name)
                                            .font(.caption.weight(.semibold))
                                    }
                                    .foregroundStyle(isSelected ? theme.solidForeground : .primary)
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: DS.TouchTarget.minimum)
                                    .background(
                                        isSelected ? theme.solidFill : DS.Surface.subtle,
                                        in: Capsule()
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            } else if let single = selectedProvider, let backend = activeBackend {
                HStack {
                    Label(single.name, systemImage: backend == .gemini ? "wand.and.stars" : "bolt.horizontal.circle")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    DSBadge(text: backend.displayName, style: .accent(theme))
                }
            }

            if let provider = selectedProvider, let backend = activeBackend {
                let candidates = RealtimeVoiceHostPolicy.suggestedModelIDs(
                    for: backend,
                    discoveredModelIDs: provider.models.map(\.id)
                )
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("实时音频模型")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DS.Surface.inkSecondary)
                        Spacer()
                        Button {
                            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.18)) {
                                showCustomModelInput.toggle()
                            }
                        } label: {
                            Text(showCustomModelInput ? String(localized: "收起自定义") : String(localized: "自定义模型名"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(theme.readableText)
                        }
                        .buttonStyle(.plain)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DS.Spacing.xs) {
                            ForEach(candidates, id: \.self) { candidate in
                                let selected = activeModelID.caseInsensitiveCompare(candidate) == .orderedSame
                                Button {
                                    modelBinding.wrappedValue = candidate
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(verbatim: candidate)
                                            .font(.caption.monospaced().weight(.semibold))
                                        if selected {
                                            Image(systemName: "checkmark")
                                                .font(.caption2.weight(.bold))
                                        }
                                    }
                                    .foregroundStyle(selected ? theme.readableText : .primary)
                                    .padding(.horizontal, 11)
                                    .frame(minHeight: 36)
                                    .background(selected ? theme.softFill : DS.Surface.subtle, in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(
                                            selected ? theme.tintColor.opacity(0.35) : DS.Surface.hairline,
                                            lineWidth: 1
                                        )
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if showCustomModelInput {
                        TextField(backend.defaultModelID, text: modelBinding)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                    }
                }
            }
        }
        .onAppear {
            if geminiModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                geminiModel = RealtimeVoiceHostPolicy.defaultGeminiModel
            }
            if openAIModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                openAIModel = RealtimeVoiceHostPolicy.defaultOpenAIModel
            }
            if selectedProviderID == nil || !supportedProviders.contains(where: { $0.id == selectedProviderID }) {
                selectedProviderID = supportedProviders.first?.id
            }
        }
    }

    static func resolvedModelID(for provider: ProviderConfig) -> String {
        let defaults = UserDefaults.standard
        switch LiveVoicePolicy.backend(for: provider) {
        case .gemini:
            let stored = (defaults.string(forKey: "model.liveVoiceID") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return stored.isEmpty ? RealtimeVoiceHostPolicy.defaultGeminiModel : stored
        case .openAI, .none:
            let stored = (defaults.string(forKey: "model.openAIRealtimeID") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return stored.isEmpty ? RealtimeVoiceHostPolicy.defaultOpenAIModel : stored
        }
    }

    static func consentRecipients(for provider: ProviderConfig, modelID: String, isCoaching: Bool) -> [String] {
        var models = [modelID]
        if LiveVoicePolicy.isOpenAI(provider) {
            models.append(isCoaching ? LiveVoicePolicy.practiceTranscriptionModel : LiveVoicePolicy.chatTranscriptionModel)
        }
        var unique: [String] = []
        var seen = Set<String>()
        for m in models where seen.insert(m.lowercased()).inserted {
            unique.append(AppCompliance.recipient(provider: provider.name, model: m, baseURL: provider.baseURL))
        }
        return unique
    }
}

// MARK: - Live Acoustic Waveform Visualizer

struct RealtimeVoiceWaveformBar: View {
    let meters: LiveVoiceAudioMeters
    let isMuted: Bool
    var theme: DS.AccentTheme = AppPreferences.shared.accentTheme

    private static let weights: [CGFloat] = [0.32, 0.55, 0.82, 0.64, 1.0, 0.76, 0.92, 0.58, 0.84, 0.50, 0.30]

    var body: some View {
        let inputLevel = meters.inputAudioLevel
        let outputLevel = meters.outputAudioLevel
        let activeLevel = isMuted ? outputLevel : max(inputLevel, outputLevel)
        let assistantDominant = outputLevel > inputLevel && outputLevel > 0.04
        let barColor = isMuted && !assistantDominant
            ? Color.secondary.opacity(0.35)
            : (assistantDominant ? theme.solidFill : DS.AccentTheme.teal.solidFill)

        HStack(spacing: 4) {
            ForEach(Array(Self.weights.enumerated()), id: \.offset) { _, weight in
                let height = max(5, 5 + CGFloat(activeLevel) * 24 * weight)
                Capsule(style: .continuous)
                    .fill(barColor)
                    .frame(width: 3.5, height: height)
                    .dsAnimation(.easeOut(duration: 0.12), value: activeLevel)
            }
        }
        .frame(height: 30)
        .accessibilityHidden(true)
    }
}

// MARK: - Floating Island Realtime Call Control Bar

struct RealtimeVoiceCallControlBar: View {
    let voice: LiveVoiceRuntime
    let providerName: String
    let modelID: String
    let endButtonTitle: String
    var endButtonAccessibilityID: String = "chatLive.end"
    var onCaptureCamera: (() -> Void)? = nil
    var onPickPhoto: (() -> Void)? = nil
    var onShareBookPage: (() -> Void)? = nil
    var onResumeInterrupted: (() -> Void)? = nil
    let onEndCall: () -> Void

    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }
    private var state: LiveVoiceCallState { voice.state }

    private var hasVisionInput: Bool {
        onCaptureCamera != nil || onPickPhoto != nil || onShareBookPage != nil
    }

    var body: some View {
        VStack(spacing: DS.Spacing.sm) {
            HStack(spacing: DS.Spacing.sm) {
                RealtimeVoiceWaveformBar(
                    meters: voice.meters,
                    isMuted: state.muted,
                    theme: theme
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(state.status.isEmpty ? String(localized: "实时语音") : state.status)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .accessibilityIdentifier("liveVoice.status")

                        if let start = state.connectedAt, state.isRunning {
                            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                let secs = max(0, Int(ctx.date.timeIntervalSince(start)))
                                Text(Duration.seconds(secs).formatted(.time(pattern: .minuteSecond)))
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(DS.Surface.inkSecondary)
                            }
                        }
                    }

                    HStack(spacing: 6) {
                        Text("\(providerName) · \(modelID)")
                            .font(.caption2)
                            .foregroundStyle(DS.Surface.inkSecondary)
                            .lineLimit(1)
                        if let latency = voice.audibleReplyLatencyMs {
                            DSBadge(text: "\(latency) ms", style: .neutral)
                        }
                        if state.interruptedPlaybackCount > 0 {
                            DSBadge(text: String(localized: "打断 \(state.interruptedPlaybackCount)"), style: .neutral)
                                .accessibilityIdentifier("liveVoice.interruptions")
                        }
                        if state.sentImageFrameCount > 0 {
                            DSBadge(text: String(localized: "画面 \(state.sentImageFrameCount)"), icon: "photo", style: .neutral)
                        }
                        if state.executedToolCallCount > 0 {
                            DSBadge(text: String(localized: "工具 \(state.executedToolCallCount)"), icon: "wrench.and.screwdriver", style: .neutral)
                        }
                    }
                }
                Spacer(minLength: 0)
            }

            if let toolLabel = state.activeToolCallLabel {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("正在调用工具：\(toolLabel)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.readableText)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            if state.speakerRequiresTapTurns {
                Text("当前扬声器外放未启用硬件回声消除，已自动切换为点按轮流发言。")
                    .font(.caption2)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if state.isRunning && state.usesTapTurns {
                Button {
                    Task {
                        if state.manualTurn == .recording {
                            await voice.submitManualTurn()
                        } else {
                            await voice.beginManualTurn()
                        }
                    }
                } label: {
                    Label(
                        state.manualTurn == .recording ? String(localized: "说完了 · 立即发送") : String(localized: "我来说（打断并开口）"),
                        systemImage: state.manualTurn == .recording ? "checkmark.circle.fill" : "mic.circle.fill"
                    )
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(theme.solidForeground)
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                    .background(
                        state.manualTurn == .recording ? DS.AccentTheme.teal.solidFill : theme.solidFill,
                        in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!state.isReadyForSpeech || state.isFinishing || [.preparing, .waiting].contains(state.manualTurn))
                .accessibilityIdentifier("practice.takeTurn")
            }

            HStack(spacing: DS.Spacing.sm) {
                if state.isRunning {
                    Button {
                        voice.toggleMuted()
                    } label: {
                        Label(
                            state.muted ? String(localized: "取消静音") : String(localized: "静音"),
                            systemImage: state.muted ? "mic.slash.fill" : "mic.fill"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(state.muted ? DS.StatusText.error : .primary)
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(state.isFinishing)

                    if state.isReadyForSpeech && hasVisionInput {
                        Menu {
                            if let onCaptureCamera {
                                Button {
                                    onCaptureCamera()
                                } label: {
                                    Label("拍照 / 拍书页", systemImage: "camera")
                                }
                            }
                            if let onPickPhoto {
                                Button {
                                    onPickPhoto()
                                } label: {
                                    Label("从相册发图", systemImage: "photo.on.rectangle")
                                }
                            }
                            if let onShareBookPage {
                                Button {
                                    onShareBookPage()
                                } label: {
                                    Label("发送本书 PDF 页", systemImage: "doc.richtext")
                                }
                            }
                        } label: {
                            Label("发画面", systemImage: "camera.viewfinder")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                                .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                        }
                        .disabled(state.isFinishing)
                        .accessibilityIdentifier("chatLive.sendFrame")
                    }

                    if state.isReadyForSpeech && !state.speakerRequiresTapTurns {
                        Button {
                            Task {
                                if state.usesTapTurns {
                                    await voice.switchToAutomaticTurns()
                                } else {
                                    await voice.switchToTapTurns()
                                }
                            }
                        } label: {
                            Label(
                                state.usesTapTurns ? String(localized: "改自动插话") : String(localized: "改点按发言"),
                                systemImage: state.usesTapTurns ? "waveform.badge.mic" : "hand.tap"
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(state.changingTurnMode || state.isFinishing || state.manualTurn == .recording)
                        .accessibilityIdentifier("practice.switchToTap")
                    }
                } else if let onResumeInterrupted {
                    Button(action: onResumeInterrupted) {
                        Label("一键续接通话", systemImage: "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(theme.solidForeground)
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("chatLive.resume")
                }

                Button(action: onEndCall) {
                    Label(
                        endButtonTitle,
                        systemImage: state.isRunning ? "phone.down.fill" : "checkmark.circle"
                    )
                    .font(.caption.weight(.bold))
                    .foregroundStyle(state.isRunning ? Color.white : .primary)
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                    .background(
                        state.isRunning ? DS.StatusText.error : DS.Surface.subtle,
                        in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(state.isFinishing)
                .accessibilityIdentifier(endButtonAccessibilityID)
            }
        }
        .padding(DS.Spacing.md)
        .dsFloatingIsland(cornerRadius: DS.Radius.island)
    }
}
