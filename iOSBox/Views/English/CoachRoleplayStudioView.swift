import AVFAudio
import FugueCore
import FugueLLM
import SwiftData
import SwiftUI

enum CoachStudioTarget: Identifiable, Equatable {
    case dailyEnglishLesson(initialMode: CoachPracticeMode)
    case freePractice(sessionID: UUID, initialMode: CoachPracticeMode)

    var id: String {
        switch self {
        case .dailyEnglishLesson(let m):
            return "daily-\(m.rawValue)"
        case .freePractice(let id, _):
            return "free-\(id.uuidString)"
        }
    }
}

/// Unified Dual-Mode Roleplay & Oral Practice Studio:
/// Seamlessly switches between Full-Duplex Realtime Call (OpenAI Realtime / Gemini Live)
/// and Low-Cost Turn-Based Coaching (any BYOK LLM + Cached Cloud/Local TTS) over a single shared turn timeline.
struct CoachRoleplayStudioView: View {
    let target: CoachStudioTarget
    let providers: [ProviderConfig]
    let onFinishAndArchive: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    @State private var store = EnglishCoachStore.shared
    @State private var speechCoach = EnglishSpeechCoachService.shared
    @State private var preferences = AppPreferences.shared
    @State private var consent = AIConsentGate()
    @State private var voice = LiveVoiceRuntime()

    @State private var mode: CoachPracticeMode
    @State private var realtimeProviderID: UUID?
    @State private var activeProviderName = ""
    @State private var activeRealtimeModelID = ""
    @State private var activeMicrophoneScope: String?
    @State private var realtimeBaselineSeconds: Double = 0
    @State private var callStartedOnce = false
    @State private var includesAIReview = true
    @State private var approvedReviewScope: String?
    @State private var oldIdleTimer: Bool?
    @State private var startCallTask: Task<Void, Never>?
    @State private var finishTask: Task<Void, Never>?

    @State private var draftInput = ""
    @State private var dictationPrefix = ""
    @State private var replyTask: Task<Void, Never>?
    @State private var isSending = false
    @State private var isReviewingOrArchiving = false
    @State private var slowPlayback = false
    @State private var showHints = false
    @State private var showQuickKeySetup = false
    @State private var errorMessage: String?
    @State private var reviewFailurePrompt: ReviewFailureState?

    private struct ReviewFailureState: Identifiable {
        let id = UUID()
        let message: String
        let archiveAfterReview: Bool
    }

    init(
        target: CoachStudioTarget,
        providers: [ProviderConfig],
        onFinishAndArchive: @escaping () -> Void
    ) {
        self.target = target
        self.providers = providers
        self.onFinishAndArchive = onFinishAndArchive
        switch target {
        case .dailyEnglishLesson(let initial):
            _mode = State(initialValue: initial)
        case .freePractice(_, let initial):
            _mode = State(initialValue: initial)
        }
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var realtimeProviders: [ProviderConfig] {
        providers.filter(LiveVoicePolicy.supports)
    }

    private var selectedRealtimeProvider: ProviderConfig? {
        realtimeProviders.first { $0.id == realtimeProviderID } ?? realtimeProviders.first
    }

    private var isDailyLesson: Bool {
        if case .dailyEnglishLesson = target { return true }
        return false
    }

    private var freeSession: CoachPracticeSession? {
        if case .freePractice(let id, _) = target {
            return store.freeSession(id: id)
        }
        return nil
    }

    private var reviewDestination: CoachReviewDestination? {
        CoachReviewDestination {
            EnglishTutorLLMService.resolveTutorTarget(preferredID: store.profile.preferredTargetID, providers: providers)
        }
    }

    private var activeLanguage: String {
        if let freeSession { return freeSession.profile.language }
        return "en"
    }

    private var activeSpeechLocale: String {
        if isDailyLesson { return store.profile.accent.localeIdentifier }
        return EnglishSpeechCoachService.speechLocaleIdentifier(for: activeLanguage)
    }

    private var sharedTurns: [EnglishRoleplayTurn] {
        if isDailyLesson {
            return store.activeLesson?.roleplayTurns ?? []
        }
        return freeSession?.turns ?? []
    }

    private var ledgerSessionID: UUID {
        if isDailyLesson {
            return store.activeLesson?.id ?? UUID()
        }
        return freeSession?.id ?? UUID()
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                topModeAndMissionHeader
                    .frame(maxWidth: 880)
                    .frame(maxWidth: .infinity)
                Divider().overlay(DS.Surface.hairline)
                turnsTimeline
                    .frame(maxWidth: 880)
                    .frame(maxWidth: .infinity)
                bottomDeck
                    .frame(maxWidth: 880)
                    .frame(maxWidth: .infinity)
            }
            .background(DS.Surface.canvas.ignoresSafeArea())
            .navigationTitle(isDailyLesson ? String(localized: "情景实战与纠偏") : (freeSession?.displayTitle ?? String(localized: "自由陪练")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("暂存退出") {
                        replyTask?.cancel()
                        tearDownActiveAudio()
                        dismiss()
                    }
                    .tint(.primary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        finishPractice(archive: true)
                    } label: {
                        if isReviewingOrArchiving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(isDailyLesson ? String(localized: "结课记日志") : (includesAIReview ? String(localized: "结束并复盘") : String(localized: "完成")))
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isSending || isReviewingOrArchiving || voice.state.isFinishing)
                    .accessibilityIdentifier("practice.finish")
                }
            }
            .aiConsentSheet(consent)
            .sheet(isPresented: $showQuickKeySetup) {
                QuickKeySetupSheet()
            }
            .alert(
                "操作提示",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear {
                if realtimeProviders.isEmpty && mode == .realtime {
                    mode = .turnBased
                }
                if realtimeProviderID == nil {
                    realtimeProviderID = freeSession?.preferredProviderID ?? realtimeProviders.first?.id
                }
                ensureTurnBasedOpeningGreetingIfNeeded()
                if mode == .turnBased, sharedTurns.count == 1, let first = sharedTurns.first, first.speaker == .tutor {
                    speakText(first.text, automatic: true)
                }
            }
            .onChange(of: mode) { _, nextMode in
                if nextMode == .turnBased {
                    let wasEmpty = sharedTurns.isEmpty
                    ensureTurnBasedOpeningGreetingIfNeeded()
                    if wasEmpty, let first = sharedTurns.first, first.speaker == .tutor {
                        speakText(first.text, automatic: true)
                    }
                }
            }
            .onChange(of: voice.state.isRunning) { _, running in
                if running {
                    oldIdleTimer = UIApplication.shared.isIdleTimerDisabled
                    UIApplication.shared.isIdleTimerDisabled = true
                } else {
                    restoreIdleTimer()
                    flushVoiceLines(ending: true)
                    if let failure = voice.state.lastFailure {
                        errorMessage = failure
                    }
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background {
                    tearDownActiveAudio()
                }
            }
            .onDisappear {
                replyTask?.cancel()
                tearDownActiveAudio()
            }
            .alert(
                "AI 复盘未完成",
                isPresented: Binding(
                    get: { reviewFailurePrompt != nil },
                    set: { if !$0 { reviewFailurePrompt = nil } }
                ),
                presenting: reviewFailurePrompt
            ) { failure in
                Button("重试复盘") {
                    reviewFailurePrompt = nil
                    finishPractice(archive: failure.archiveAfterReview)
                }
                if failure.archiveAfterReview {
                    Button("仅保存转写并归档") {
                        reviewFailurePrompt = nil
                        archivePractice()
                    }
                }
                Button("取消", role: .cancel) {
                    reviewFailurePrompt = nil
                }
            } message: { failure in
                Text(failure.message)
            }
        }
        .presentationSizing(.page)
    }

    // MARK: - Header (Dual-Mode Switch + Target Phrases / SRS Review Targets)

    private var topModeAndMissionHeader: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            HStack(spacing: DS.Spacing.sm) {
                Picker("实战模式", selection: Binding(
                    get: { mode },
                    set: { nextMode in
                        guard nextMode != mode else { return }
                        if voice.state.isRunning {
                            Task {
                                await voice.finishWithTranscript()
                                flushVoiceLines(ending: true)
                                mode = nextMode
                            }
                        } else {
                            speechCoach.stopSpeaking()
                            speechCoach.stopRecording()
                            mode = nextMode
                        }
                    }
                )) {
                    ForEach(CoachPracticeMode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                if mode == .turnBased {
                    Button {
                        slowPlayback.toggle()
                    } label: {
                        Text(slowPlayback ? String(localized: "0.75x 慢速") : String(localized: "1.0x 常速"))
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(slowPlayback ? theme.readableText : DS.Surface.inkSecondary)
                            .padding(.horizontal, 10)
                            .frame(minHeight: DS.TouchTarget.minimum)
                            .background(slowPlayback ? theme.softFill : DS.Surface.subtle, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            Toggle("AI 复盘", isOn: $includesAIReview)
                .font(.subheadline)
                .disabled(isReviewingOrArchiving || voice.state.isFinishing)
                .accessibilityIdentifier("practice.aiReview")

            if let lesson = store.activeLesson, isDailyLesson {
                Text(lesson.roleplayMission)
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .lineLimit(2)

                if !lesson.chunks.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(lesson.chunks) { chunk in
                                let used = lesson.activatedPhrases.contains { $0.caseInsensitiveCompare(chunk.phrase) == .orderedSame }
                                Button {
                                    speakText(chunk.phrase)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: used ? "checkmark.circle.fill" : "circle.dashed")
                                            .font(.caption2)
                                        Text(chunk.phrase)
                                            .font(.caption.weight(.semibold))
                                    }
                                    .foregroundStyle(used ? DS.AccentTheme.teal.readableText : .primary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(used ? DS.AccentTheme.teal.softFill : DS.Surface.card, in: Capsule())
                                    .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            } else if let session = freeSession, !session.targets.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(session.targets) { outcome in
                            Menu {
                                Button {
                                    speakText(outcome.expression)
                                } label: {
                                    Label("朗读表达", systemImage: "speaker.wave.2")
                                }
                                if outcome.recalled == nil {
                                    Button {
                                        store.rateReviewCard(cardID: outcome.id, recalled: true, inSessionID: session.id)
                                    } label: {
                                        Label("已自然用出 · 推迟复习", systemImage: "checkmark.circle")
                                    }
                                    Button {
                                        store.rateReviewCard(cardID: outcome.id, recalled: false, inSessionID: session.id)
                                    } label: {
                                        Label("还不够熟 · 继续保留", systemImage: "arrow.clockwise")
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: outcome.recalled == true ? "checkmark.circle.fill" : "sparkles")
                                        .font(.caption2)
                                    Text(outcome.expression)
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(outcome.recalled == true ? DS.AccentTheme.teal.readableText : theme.readableText)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(outcome.recalled == true ? DS.AccentTheme.teal.softFill : theme.softFill, in: Capsule())
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, DS.Spacing.lg)
        .padding(.vertical, DS.Spacing.sm)
        .background(DS.Surface.drawer)
    }

    // MARK: - Shared Turn Timeline

    private var turnsTimeline: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(sharedTurns) { turn in
                        if turn.speaker == .tutor {
                            tutorTurnCard(turn)
                                .id(turn.id)
                        } else {
                            learnerTurnCard(turn)
                                .id(turn.id)
                        }
                    }

                    if voice.state.isRunning {
                        let existingIDs = Set(sharedTurns.map(\.id))
                        let livePending = voice.transcript.lines.filter { !existingIDs.contains($0.id) && !$0.text.isEmpty }
                        ForEach(livePending) { pending in
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("\(pending.role == .user ? String(localized: "你") : String(localized: "外教"))：\(pending.text)")
                                    .font(.caption)
                                    .foregroundStyle(DS.Surface.inkSecondary)
                            }
                            .padding(8)
                            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                        }
                    }

                    if isSending || isReviewingOrArchiving {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(isReviewingOrArchiving
                                 ? String(localized: "外教正在批注地道改写与整理复盘卡片…")
                                 : String(localized: "外教正在构思回应与表达批注…"))
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                        .padding(.horizontal, 4)
                    }

                    Color.clear.frame(height: 6).id("STUDIO_BOTTOM")
                }
                .padding(DS.Spacing.lg)
            }
            .onChange(of: sharedTurns.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("STUDIO_BOTTOM", anchor: .bottom)
                }
            }
            .onChange(of: voice.transcript.lines.last?.text) { _, _ in
                proxy.scrollTo("STUDIO_BOTTOM", anchor: .bottom)
            }
        }
    }

    private func tutorTurnCard(_ turn: EnglishRoleplayTurn) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            HStack(spacing: 6) {
                FugueSealMark(character: "師", size: 18, theme: theme)
                Text("AI 外教")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DS.Surface.inkSecondary)
                if turn.interrupted == true {
                    DSBadge(text: "已打断", style: .neutral)
                }
                Spacer()
                Button {
                    speakText(turn.text)
                } label: {
                    Label("朗读", systemImage: "speaker.wave.2")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.readableText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(theme.softFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Text(turn.text)
                .font(.system(size: 16.5, design: .serif))
                .lineSpacing(4.5)
                .foregroundStyle(.primary)

            if let hint = turn.hintZh, !hint.isEmpty {
                Button {
                    withAnimation(.snappy(duration: 0.18)) { showHints.toggle() }
                } label: {
                    Text(showHints ? hint : String(localized: "显示中文提示"))
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, borderColor: DS.Surface.hairline, padding: DS.Spacing.md)
    }

    private func learnerTurnCard(_ turn: EnglishRoleplayTurn) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            HStack(alignment: .top, spacing: DS.Spacing.sm) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(theme.solidFill)
                    .frame(width: 2.5)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("你的表达")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(theme.readableText)
                        if !turn.usedTargetPhrases.isEmpty {
                            DSBadge(text: "命中目标表达", icon: "sparkles", style: .accent(.teal))
                        }
                    }
                    Text(turn.text)
                        .font(.system(size: 16, weight: .semibold, design: .serif))
                        .foregroundStyle(.primary)
                }
            }

            if (turn.grammarCorrection?.isEmpty == false) || (turn.nativeRecast?.isEmpty == false) {
                VStack(alignment: .leading, spacing: 5) {
                    if let corr = turn.grammarCorrection, !corr.isEmpty {
                        Label(corr, systemImage: "pencil.and.outline")
                            .font(.caption)
                            .foregroundStyle(DS.AccentTheme.amber.readableText)
                    }
                    if let recast = turn.nativeRecast, !recast.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Native 地道改写")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(DS.AccentTheme.teal.readableText)
                                Text(recast)
                                    .font(.system(size: 14.5, weight: .medium, design: .serif))
                                    .foregroundStyle(.primary)
                            }
                            Spacer()
                            Button {
                                speakText(recast)
                            } label: {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.caption)
                                    .foregroundStyle(DS.AccentTheme.teal.readableText)
                                    .frame(width: 36, height: 36)
                                    .background(DS.AccentTheme.teal.softFill, in: Circle())
                                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("朗读地道改写")
                        }
                    }
                }
                .padding(10)
                .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            }
        }
    }

    // MARK: - Bottom Deck (Realtime Console vs Turn-Based Composer)

    @ViewBuilder
    private var bottomDeck: some View {
        switch mode {
        case .realtime:
            realtimeDeck
        case .turnBased:
            turnBasedComposer
        }
    }

    @ViewBuilder
    private var realtimeDeck: some View {
        if voice.state.isRunning || callStartedOnce {
            RealtimeVoiceCallControlBar(
                voice: voice,
                providerName: activeProviderName,
                modelID: activeRealtimeModelID,
                endButtonTitle: voice.state.isRunning ? (includesAIReview ? String(localized: "挂断并批注") : String(localized: "挂断并保存转写")) : String(localized: "切换回合精练"),
                endButtonAccessibilityID: "practice.hangup",
                onResumeInterrupted: (!voice.state.isRunning && selectedRealtimeProvider != nil) ? {
                    if let provider = selectedRealtimeProvider {
                        startRealtimeCall(provider: provider)
                    }
                } : nil,
                onEndCall: {
                    if voice.state.isRunning {
                        finishPractice(archive: false)
                    } else {
                        mode = .turnBased
                    }
                }
            )
            .padding(.horizontal, DS.Spacing.md)
            .padding(.bottom, DS.Spacing.xs)
        } else if realtimeProviders.isEmpty {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                Text("未检测到支持实时音频的 OpenAI 或 Google Gemini 官方账号。你可以先切到「回合精练」用任意文本模型对话，或连接官方账号。")
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
                HStack(spacing: DS.Spacing.sm) {
                    Button {
                        mode = .turnBased
                    } label: {
                        Text("改用回合精练")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        showQuickKeySetup = true
                    } label: {
                        Text("连接语音账号")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(theme.solidForeground)
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(DS.Spacing.md)
            .dsFloatingIsland(cornerRadius: DS.Radius.island)
            .padding(.horizontal, DS.Spacing.md)
            .padding(.bottom, DS.Spacing.xs)
        } else {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                RealtimeModelDiscoveryPicker(providers: providers, selectedProviderID: $realtimeProviderID)
                if let provider = selectedRealtimeProvider {
                    let chosenModel = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
                    Button {
                        startRealtimeCall(provider: provider)
                    } label: {
                        Label("发起实时语音陪练", systemImage: "waveform.and.mic")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(theme.solidForeground)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(chosenModel.isEmpty)
                    .accessibilityIdentifier("practice.start")
                }
            }
            .padding(DS.Spacing.md)
            .dsFloatingIsland(cornerRadius: DS.Radius.island)
            .padding(.horizontal, DS.Spacing.md)
            .padding(.bottom, DS.Spacing.xs)
        }
    }

    private var turnBasedComposer: some View {
        VStack(spacing: 6) {
            if let err = speechCoach.speechError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(DS.StatusText.warning)
            }
            if pendingTurn != nil && !isSending {
                Button("重试上一轮回复") { sendTurnBasedUtterance() }
                    .buttonStyle(.bordered)
            }
            HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
                Button {
                    toggleTurnRecording()
                } label: {
                    Image(systemName: speechCoach.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(speechCoach.isRecording ? Color.red : theme.solidFill)
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                }
                .buttonStyle(.plain)
                .disabled(isSending || pendingTurn != nil)
                .accessibilityLabel(speechCoach.isRecording ? String(localized: "停止录音") : String(localized: "开口回答"))

                TextField("开口说或输入外语回答…", text: $draftInput, axis: .vertical)
                    .disabled(pendingTurn != nil)
                    .textInputAutocapitalization(.sentences)
                    .lineLimit(1...4)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))

                Button {
                    sendTurnBasedUtterance()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 31))
                        .foregroundStyle(canSendTurn ? theme.solidFill : Color.secondary.opacity(0.32))
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                }
                .buttonStyle(.plain)
                .disabled(!canSendTurn)
                .accessibilityLabel("发送回答")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .dsFloatingIsland(cornerRadius: DS.Radius.island)
            .padding(.horizontal, DS.Spacing.md)
            .padding(.bottom, DS.Spacing.xs)
        }
    }

    private var pendingTurn: EnglishRoleplayTurn? {
        sharedTurns.last.flatMap { $0.awaitingTutorReply == true ? $0 : nil }
    }

    private var canSendTurn: Bool {
        !isSending && pendingTurn == nil && !draftInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Actions & Coordinator Wiring

    private func speakText(_ text: String, automatic: Bool = false) {
        if automatic {
            speechCoach.speak(text, localeIdentifier: activeSpeechLocale, slow: slowPlayback)
            return
        }
        speechCoach.speakWithPreferences(
            text,
            localeIdentifier: activeSpeechLocale,
            slow: slowPlayback,
            providers: providers,
            gate: consent
        )
    }

    private func ensureTurnBasedOpeningGreetingIfNeeded() {
        guard mode == .turnBased, !isDailyLesson, let session = freeSession, session.turns.isEmpty else { return }
        let greeting = EnglishTutorLLMService.defaultOpeningGreeting(for: session.profile)
        store.ensureOpeningGreetingForFreeSession(sessionID: session.id, greeting: greeting)
    }

    private func toggleTurnRecording() {
        if speechCoach.isRecording {
            speechCoach.stopRecording()
            return
        }
        dictationPrefix = draftInput.trimmingCharacters(in: .whitespacesAndNewlines)
        speechCoach.startLanguageRecording(localeIdentifier: activeSpeechLocale) { transcript, _, _ in
            let spoken = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spoken.isEmpty else { return }
            if dictationPrefix.isEmpty {
                draftInput = spoken
            } else {
                draftInput = "\(dictationPrefix) \(spoken)"
            }
        }
    }

    private func buildRealtimeInstructionsAndHistory() -> (instructions: String, history: [RealtimeHistoryTurn], tapToTalk: Bool) {
        let allHistory: [RealtimeHistoryTurn] = sharedTurns
            .filter { $0.interrupted != true && !$0.text.isEmpty }
            .suffix(10)
            .map { RealtimeHistoryTurn(role: $0.speaker == .tutor ? .assistant : .user, text: $0.text) }

        if isDailyLesson, let lesson = store.activeLesson {
            // If the learner hasn't spoken yet, pass empty history so `LiveVoiceRuntime` triggers an initial greeting
            // triggers an immediate spoken opening instead of starting silent.
            let history = lesson.learnerTurnCount == 0 ? [] : allHistory
            let targetPhrases = lesson.chunks.map { "• \($0.phrase) (\($0.meaningZh))" }.joined(separator: "\n")
            let memorySummary = store.memory.promptContextSummary()
            let openingGuidance = lesson.learnerTurnCount == 0
                ? "Start the conversation warmly in character right away (inspired by: \"\(lesson.tutorGreeting)\") and invite the learner to respond."
                : "Continue the conversation naturally from the prior turns."
            let inst = """
            You are an engaging native English speaking coach (\(store.profile.accent.title)) conducting a live voice roleplay.
            Level: \(store.profile.level.promptDescriptor)
            Lesson Topic: \(lesson.title)
            Scenario: \(lesson.scenarioBrief)
            Learner Mission: \(lesson.roleplayMission)
            Today's 3 Target Expressions to naturally invite (do not lecture):
            \(targetPhrases)
            Learner Memory Context:
            \(memorySummary)
            Rules:
            - Speak naturally in 1-3 concise sentences per turn, ending with a conversational cue or question.
            - Keep the flow natural during the live call; detailed corrections will be reviewed afterward.
            - \(openingGuidance)
            """
            return (inst, history, false)
        } else if let session = freeSession {
            let targets = session.targets.map {
                PracticeTarget(conversationID: session.id, messageID: $0.id, expression: $0.expression)
            }
            let history = session.learnerTurnCount == 0 ? [] : allHistory
            let inst = session.profile.instructions(
                targets: targets,
                helpLanguage: Locale.preferredLanguages.first ?? "zh-Hans",
                recentDialogue: nil
            )
            return (inst, history, session.profile.tapToTalk)
        }
        return ("Be a helpful language conversation partner.", allHistory, false)
    }

    private func startRealtimeCall(provider: ProviderConfig) {
        let modelID = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
        guard !modelID.isEmpty, !voice.state.isRunning else { return }
        let voiceConnection = AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider)
        let microphone = LiveVoicePolicy.microphoneApproval(provider: provider, model: modelID, coaching: true)
        let voiceIsCurrent = {
            selectedRealtimeProvider?.id == provider.id && LiveVoicePolicy.supports(provider) &&
                RealtimeModelDiscoveryPicker.resolvedModelID(for: provider) == modelID &&
                AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider) == voiceConnection
        }
        let destination = includesAIReview ? reviewDestination : nil
        let reviewScope = destination?.entry(.practiceReview).scope
        let plannedReview = includesAIReview
        let dailyLesson = isDailyLesson
        let practiceStore = store
        CoachReviewDestination.authorizeCall(gate: consent, provider: provider, modelID: modelID,
                                             review: destination, includesJournal: dailyLesson,
                                             forceConfirmation: (activeMicrophoneScope.map { $0 != microphone.scope } ?? false)
                                                || (callStartedOnce && plannedReview && approvedReviewScope != reviewScope), isCurrent: {
            voiceIsCurrent() && plannedReview == includesAIReview &&
                (!plannedReview || reviewDestination?.entry(.practiceReview).scope == reviewScope)
        }) { [weak practiceStore] in
            approvedReviewScope = reviewScope
            speechCoach.stopSpeaking()
            speechCoach.stopRecording()
            SpeechService.shared.stopSpeaking()
            SpeechService.shared.stopDictationIfActive()

            activeProviderName = provider.name
            activeRealtimeModelID = modelID
            activeMicrophoneScope = microphone.scope
            realtimeBaselineSeconds = freeSession?.callSeconds ?? 0
            callStartedOnce = true
            voice.transcript.reset()

            let payload = buildRealtimeInstructionsAndHistory()
            let convID = ledgerSessionID
            let lang = activeLanguage

            voice.checkpoint = { [weak practiceStore] lines in
                guard let store = practiceStore else { return }
                if dailyLesson {
                    guard store.activeLesson?.id == convID else { return }
                    store.syncRealtimeLinesToActiveLesson(lines, ending: false)
                } else {
                    store.syncRealtimeLinesToFreeSession(sessionID: convID, lines: lines, ending: false)
                }
            }

            startCallTask?.cancel()
            startCallTask = Task {
                await voice.start(
                    provider: provider,
                    model: modelID,
                    approval: microphone,
                    practiceInstructions: payload.instructions,
                    practiceLanguage: lang,
                    practiceHistory: payload.history,
                    tapToTalk: payload.tapToTalk,
                    ledgerConversationID: convID,
                    isCurrent: voiceIsCurrent
                )
            }
        }
    }

    private func flushVoiceLines(ending: Bool) {
        guard !voice.transcript.lines.isEmpty else { return }
        let elapsed = voice.state.elapsedCallSeconds
        if isDailyLesson {
            store.syncRealtimeLinesToActiveLesson(voice.transcript.lines, ending: ending)
        } else if let session = freeSession {
            store.syncRealtimeLinesToFreeSession(
                sessionID: session.id,
                lines: voice.transcript.lines,
                addedCallSeconds: realtimeBaselineSeconds + elapsed,
                incomplete: voice.transcript.incompleteTranscript,
                tapToTalk: voice.state.speakerRequiresTapTurns ? nil : voice.state.usesTapTurns,
                ending: ending
            )
        }
    }

    private func sendTurnBasedUtterance() {
        if speechCoach.isRecording {
            speechCoach.stopRecording()
        }
        let sessionID = ledgerSessionID
        let retry = pendingTurn
        let utterance = retry?.text ?? draftInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !utterance.isEmpty else { return }
        guard let resolved = EnglishTutorLLMService.resolveTutorTarget(
            preferredID: store.profile.preferredTargetID,
            providers: providers
        ) else {
            errorMessage = EnglishTutorError.noReadyModel.localizedDescription
            return
        }
        let recipient = AppCompliance.recipient(
            provider: resolved.provider.name,
            model: resolved.target.modelDisplayName,
            baseURL: resolved.provider.baseURL
        )
        let validate = resolved.provider.transmissionCheck(for: resolved.target.modelID)

        consent.perform(recipients: [recipient], search: false, tools: false, isCurrent: { (try? validate()) != nil }) {
            guard ledgerSessionID == sessionID, !isSending else { return }
            let turn: EnglishRoleplayTurn
            do {
                try validate()
                turn = try store.beginTurnBasedReply(sessionID: sessionID, text: utterance)
            } catch {
                errorMessage = error.localizedDescription
                return
            }
            if retry == nil { draftInput = "" }
            isSending = true
            replyTask = Task { @MainActor in
                defer { isSending = false }
                do {
                    try Task.checkCancellation()
                    guard pendingTurn?.id == turn.id else { throw AppCompliance.RequestChanged() }
                    try validate()
                    let exchange: RoleplayExchangeResponse
                    if isDailyLesson, let lesson = store.activeLesson, lesson.id == sessionID {
                        exchange = try await EnglishTutorLLMService.replyInRoleplay(
                            lesson: lesson,
                            profile: store.profile,
                            memory: store.memory,
                            target: resolved.target,
                            provider: resolved.provider,
                            spec: resolved.spec,
                            context: modelContext
                        )
                    } else if let session = freeSession, session.id == sessionID {
                        exchange = try await EnglishTutorLLMService.replyInFreePractice(
                            session: session,
                            target: resolved.target,
                            provider: resolved.provider,
                            spec: resolved.spec,
                            context: modelContext
                        )
                    } else {
                        throw AppCompliance.RequestChanged()
                    }
                    try Task.checkCancellation()
                    try store.finishTurnBasedReply(sessionID: sessionID, turnID: turn.id, exchange: exchange)
                    speakText(exchange.tutorReply, automatic: true)
                    preferences.triggerLightHaptic()
                } catch is CancellationError {
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func annotateUnreviewedTurns(using destination: CoachReviewDestination, sessionID: UUID) async throws {
        let sceneName = isDailyLesson
            ? (store.activeLesson?.title ?? "Daily English")
            : (freeSession?.displayTitle ?? "Language Practice")
        let level = isDailyLesson ? store.profile.level : (freeSession?.profile.level ?? .b1)

        let batch = try await EnglishTutorLLMService.reviewRealtimeTurns(
            language: activeLanguage,
            level: level,
            sceneTitle: sceneName,
            turns: sharedTurns,
            destination: destination,
            context: modelContext,
            sessionID: sessionID
        )
        guard ledgerSessionID == sessionID else { return }
        if isDailyLesson {
            store.applyTurnAnnotationsToActiveLesson(batch.annotations)
            for card in batch.cards {
                store.upsertReviewCard(card, scheduleImmediately: false)
            }
        } else if let session = freeSession {
            store.applyReviewAndFinishFreeSession(
                sessionID: session.id,
                annotations: batch.annotations,
                newCards: batch.cards,
                summary: batch.summary,
                markCompleted: false
            )
        }
    }

    private func finishPractice(archive: Bool) {
        guard !isReviewingOrArchiving else { return }
        isReviewingOrArchiving = true
        let sessionID = ledgerSessionID
        finishTask = Task { @MainActor in
            if voice.state.isRunning {
                await voice.finishWithTranscript()
                flushVoiceLines(ending: true)
            }
            speechCoach.stopSpeaking()
            speechCoach.stopRecording()
            isReviewingOrArchiving = false
            guard !Task.isCancelled, ledgerSessionID == sessionID else { return }

            let annotate = !EnglishTutorLLMService.turnsAwaitingReview(in: sharedTurns).isEmpty
            let summarize = archive && isDailyLesson && store.activeLesson.map { $0.completedDrillCount > 0 || $0.learnerTurnCount > 0 } == true
            guard includesAIReview, annotate || summarize, let destination = reviewDestination else {
                if archive { archivePractice() }
                return
            }
            var entries: [AutomaticAIRecipientPlan.Entry] = []
            if annotate { entries.append(destination.entry(.practiceReview)) }
            if summarize { entries.append(destination.entry(.lessonJournal)) }
            let reviewScope = destination.entry(.practiceReview).scope
            consent.perform(recipients: [destination.recipient], automaticRecipients: entries.map(\.disclosure),
                            automaticScopes: Set(entries.map(\.scope)),
                            forceConfirmation: callStartedOnce && approvedReviewScope != reviewScope,
                            isCurrent: { ledgerSessionID == sessionID && includesAIReview && destination.isCurrent }) {
                approvedReviewScope = reviewScope
                isReviewingOrArchiving = true
                finishTask = Task { @MainActor in
                    defer { isReviewingOrArchiving = false }
                    do {
                        if annotate {
                            try await annotateUnreviewedTurns(using: destination, sessionID: sessionID)
                        }
                        guard !Task.isCancelled, archive, ledgerSessionID == sessionID else { return }
                        var summary: String?
                        var updatedNotes: String?
                        if summarize, let lesson = store.activeLesson {
                            let noteStamp = store.memory.tutorNotesUpdatedAt
                            let result = try await EnglishTutorLLMService.summarizeLessonForJournal(
                                lesson: lesson, profile: store.profile, memory: store.memory,
                                destination: destination, context: modelContext
                            )
                            summary = result.tutorSummary
                            if noteStamp == store.memory.tutorNotesUpdatedAt { updatedNotes = result.updatedTutorNotes }
                        }
                        guard !Task.isCancelled, ledgerSessionID == sessionID else { return }
                        archivePractice(summary: summary, updatedNotes: updatedNotes)
                    } catch is CancellationError {
                    } catch {
                        guard ledgerSessionID == sessionID else { return }
                        reviewFailurePrompt = ReviewFailureState(
                            message: error.localizedDescription,
                            archiveAfterReview: archive
                        )
                    }
                }
            }
        }
    }

    private func archivePractice(summary: String? = nil, updatedNotes: String? = nil) {
        do {
            if isDailyLesson, let lesson = store.activeLesson {
                try store.finalizeLessonToJournal(tutorSummary: summary ?? lesson.journalSummary, updatedTutorNotes: updatedNotes)
            } else if let session = freeSession {
                store.finishPausedFreeSession(sessionID: session.id)
            }
            dismiss()
            onFinishAndArchive()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func restoreIdleTimer() {
        if let oldIdleTimer {
            UIApplication.shared.isIdleTimerDisabled = oldIdleTimer
            self.oldIdleTimer = nil
        }
    }

    private func tearDownActiveAudio() {
        finishTask?.cancel()
        finishTask = nil
        consent.pending = nil
        isReviewingOrArchiving = false
        startCallTask?.cancel()
        startCallTask = nil
        if voice.state.isRunning {
            voice.stop()
        }
        flushVoiceLines(ending: true)
        restoreIdleTimer()
        speechCoach.stopSpeaking()
        speechCoach.stopRecording()
    }
}
