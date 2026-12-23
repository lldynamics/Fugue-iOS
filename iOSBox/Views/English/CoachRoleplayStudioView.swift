import FugueCore
import FugueLLM
import SwiftData
import SwiftUI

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

    @State private var controller: CoachRoleplayController

    init(
        target: CoachStudioTarget,
        providers: [ProviderConfig],
        onFinishAndArchive: @escaping () -> Void
    ) {
        self.target = target
        self.providers = providers
        self.onFinishAndArchive = onFinishAndArchive
        _controller = State(initialValue: CoachRoleplayController(
            target: target,
            providers: providers,
            onFinishAndArchive: onFinishAndArchive
        ))
    }

    private var providerSyncKey: [String] {
        providers.map { "\($0.id.uuidString):\($0.enabledModels.count):\($0.baseURL):\($0.name)" }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                topModeAndMissionHeader
                    .frame(maxWidth: 880)
                    .frame(maxWidth: .infinity)
                Divider().overlay(DS.Surface.hairline)
                if controller.mode == .realtime {
                    CallWorkspaceLayout {
                        turnsTimeline
                            .frame(maxWidth: 880)
                            .frame(maxWidth: .infinity)
                    } controls: {
                        bottomDeck
                            .frame(maxWidth: 880)
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    turnsTimeline.frame(maxWidth: 880).frame(maxWidth: .infinity)
                    bottomDeck.frame(maxWidth: 880).frame(maxWidth: .infinity)
                }
            }
            .background(DS.Surface.canvas.ignoresSafeArea())
            .navigationTitle(controller.isDailyLesson ? String(localized: "情景实战与纠偏") : (controller.freeSession?.displayTitle ?? String(localized: "自由陪练")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("暂存退出") {
                        controller.cancelAndDismiss { dismiss() }
                    }
                    .tint(.primary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        controller.finishPractice(archive: true, in: modelContext) { dismiss() }
                    } label: {
                        if controller.isReviewingOrArchiving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(controller.isDailyLesson ? String(localized: "结课记日志") : (controller.includesAIReview ? String(localized: "结束并复盘") : String(localized: "完成")))
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(controller.isSending || controller.isReviewingOrArchiving || controller.voice.state.isFinishing)
                    .accessibilityIdentifier("practice.finish")
                }
            }
            .aiConsentSheet(controller.consent)
            .sheet(isPresented: $controller.showQuickKeySetup) {
                QuickKeySetupSheet()
            }
            .alert("操作提示", isPresented: isPresent(\.errorMessage)) {
                Button("好", role: .cancel) { controller.errorMessage = nil }
            } message: {
                Text(controller.errorMessage ?? "")
            }
            .onAppear {
                controller.providers = providers
                controller.handleAppear()
            }
            .onChange(of: providerSyncKey) { _, _ in
                controller.providers = providers
            }
            .onChange(of: controller.mode) { _, nextMode in
                controller.handleModeChange(to: nextMode)
            }
            .onChange(of: controller.voice.state.isRunning) { _, running in
                controller.handleVoiceRunningChange(running)
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background {
                    controller.tearDownActiveAudio()
                }
            }
            .onDisappear {
                controller.handleDisappear()
            }
            .alert("AI 复盘未完成", isPresented: isPresent(\.reviewFailurePrompt), presenting: controller.reviewFailurePrompt) { failure in
                Button("重试复盘") {
                    controller.reviewFailurePrompt = nil
                    controller.finishPractice(archive: failure.archiveAfterReview, in: modelContext) { dismiss() }
                }
                if failure.archiveAfterReview {
                    Button("仅保存转写并归档") {
                        controller.reviewFailurePrompt = nil
                        controller.archivePractice { dismiss() }
                    }
                }
                Button("取消", role: .cancel) {
                    controller.reviewFailurePrompt = nil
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
                    get: { controller.mode },
                    set: { controller.switchMode(to: $0) }
                )) {
                    ForEach(CoachPracticeMode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                if controller.mode == .turnBased {
                    Button {
                        controller.slowPlayback.toggle()
                    } label: {
                        Text(controller.slowPlayback ? String(localized: "0.75x 慢速") : String(localized: "1.0x 常速"))
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(controller.slowPlayback ? controller.theme.readableText : DS.Surface.inkSecondary)
                            .padding(.horizontal, 10)
                            .frame(minHeight: DS.TouchTarget.minimum)
                            .background(controller.slowPlayback ? controller.theme.softFill : DS.Surface.subtle, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            Toggle("AI 复盘", isOn: $controller.includesAIReview)
                .font(.subheadline)
                .disabled(controller.isReviewingOrArchiving || controller.voice.state.isFinishing)
                .accessibilityIdentifier("practice.aiReview")

            if let lesson = controller.coach.activeLesson, controller.isDailyLesson {
                Text(lesson.roleplayMission)
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .lineLimit(2)

                if controller.usesBeginnerVoiceLesson {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(controller.beginnerVoiceLines) { chunk in
                            Text(verbatim: "\(chunk.phrase) · \(chunk.meaningZh)")
                                .font(.footnote)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityIdentifier("practice.beginnerBilingualLines")
                } else if !lesson.chunks.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(lesson.chunks) { chunk in
                                let used = lesson.activatedPhrases.contains { $0.caseInsensitiveCompare(chunk.phrase) == .orderedSame }
                                Button { controller.speakText(chunk.phrase) } label: {
                                    phraseChip(icon: used ? "checkmark.circle.fill" : "circle.dashed", text: chunk.phrase,
                                               foreground: used ? DS.AccentTheme.teal.readableText : .primary,
                                               fill: used ? DS.AccentTheme.teal.softFill : DS.Surface.card, bordered: true)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            } else if let session = controller.freeSession, !session.targets.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(session.targets) { outcome in
                            Menu {
                                Button {
                                    controller.speakText(outcome.expression)
                                } label: {
                                    Label("朗读表达", systemImage: "speaker.wave.2")
                                }
                                if outcome.recalled == nil {
                                    Button {
                                        controller.coach.rateReviewCard(cardID: outcome.id, recalled: true, inSessionID: session.id)
                                    } label: {
                                        Label("已自然用出 · 推迟复习", systemImage: "checkmark.circle")
                                    }
                                    Button {
                                        controller.coach.rateReviewCard(cardID: outcome.id, recalled: false, inSessionID: session.id)
                                    } label: {
                                        Label("还不够熟 · 继续保留", systemImage: "arrow.clockwise")
                                    }
                                }
                            } label: {
                                phraseChip(
                                    icon: outcome.recalled == true ? "checkmark.circle.fill" : "sparkles",
                                    text: outcome.expression,
                                    foreground: outcome.recalled == true ? DS.AccentTheme.teal.readableText : controller.theme.readableText,
                                    fill: outcome.recalled == true ? DS.AccentTheme.teal.softFill : controller.theme.softFill
                                )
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
                    ForEach(controller.sharedTurns) { turn in
                        if turn.speaker == .tutor {
                            tutorTurnCard(turn)
                                .id(turn.id)
                        } else {
                            learnerTurnCard(turn)
                                .id(turn.id)
                        }
                    }

                    if controller.voice.state.isRunning {
                        let existingIDs = Set(controller.sharedTurns.map(\.id))
                        let livePending = controller.voice.transcript.lines.filter { !existingIDs.contains($0.id) && !$0.text.isEmpty }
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

                    if controller.isSending || controller.isReviewingOrArchiving {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(controller.isReviewingOrArchiving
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
            .onChange(of: controller.sharedTurns.count) { _, _ in
                DS.Motion.withAccessibleAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("STUDIO_BOTTOM", anchor: .bottom)
                }
            }
            .onChange(of: controller.voice.transcript.lines.last?.text) { _, _ in
                proxy.scrollTo("STUDIO_BOTTOM", anchor: .bottom)
            }
        }
    }

    private func tutorTurnCard(_ turn: EnglishRoleplayTurn) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            HStack(spacing: 6) {
                FugueSealMark(character: "師", size: 18, theme: controller.theme)
                Text("AI 外教")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DS.Surface.inkSecondary)
                if turn.interrupted == true {
                    DSBadge(text: "已打断", style: .neutral)
                }
                Spacer()
                Button {
                    controller.speakText(turn.text)
                } label: {
                    Label("朗读", systemImage: "speaker.wave.2")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(controller.theme.readableText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(controller.theme.softFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Text(turn.text)
                .font(.system(.body, design: .serif))
                .lineSpacing(4.5)
                .foregroundStyle(.primary)

            if let hint = turn.hintZh, !hint.isEmpty {
                Button {
                    DS.Motion.withAccessibleAnimation(.snappy(duration: 0.18)) { controller.showHints.toggle() }
                } label: {
                    Text(controller.showHints ? hint : String(localized: "显示中文提示"))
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
                    .fill(controller.theme.solidFill)
                    .frame(width: 2.5)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("你的表达")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(controller.theme.readableText)
                        if !turn.usedTargetPhrases.isEmpty {
                            DSBadge(text: "命中目标表达", icon: "sparkles", style: .accent(.teal))
                        }
                    }
                    Text(turn.text)
                        .font(.system(.body, design: .serif, weight: .semibold))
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
                                    .font(.system(.subheadline, design: .serif, weight: .medium))
                                    .foregroundStyle(.primary)
                            }
                            Spacer()
                            Button {
                                controller.speakText(recast)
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
        switch controller.mode {
        case .realtime:
            realtimeDeck
        case .turnBased:
            turnBasedComposer
        }
    }

    @ViewBuilder
    private var realtimeDeck: some View {
        if controller.voice.state.isRunning || controller.callStartedOnce {
            RealtimeVoiceCallControlBar(
                voice: controller.voice,
                providerName: controller.activeProviderName,
                modelID: controller.activeRealtimeModelID,
                endButtonTitle: controller.voice.state.isRunning ? (controller.includesAIReview ? String(localized: "挂断并批注") : String(localized: "挂断并保存转写")) : String(localized: "切换回合精练"),
                endButtonAccessibilityID: "practice.hangup",
                onResumeInterrupted: (!controller.voice.state.isRunning && controller.selectedRealtimeProvider != nil) ? {
                    if let provider = controller.selectedRealtimeProvider {
                        controller.startRealtimeCall(provider: provider)
                    }
                } : nil,
                onEndCall: {
                    if controller.voice.state.isRunning {
                        controller.finishPractice(archive: false, in: modelContext) { dismiss() }
                    } else {
                        controller.mode = .turnBased
                    }
                }
            )
            .padding(.horizontal, DS.Spacing.md)
            .padding(.bottom, DS.Spacing.xs)
        } else if controller.realtimeProviders.isEmpty {
            floatingDeckCard {
                Text("未检测到支持实时音频的 OpenAI 或 Google Gemini 官方账号。你可以先切到「回合精练」用任意文本模型对话，或连接官方账号。")
                    .font(.caption).foregroundStyle(DS.Surface.inkSecondary)
                HStack(spacing: DS.Spacing.sm) {
                    deckCTAButton(foreground: .primary, fill: DS.Surface.subtle) { controller.mode = .turnBased } label: { Text("改用回合精练") }
                    deckCTAButton(foreground: controller.theme.solidForeground, fill: controller.theme.solidFill) { controller.showQuickKeySetup = true } label: { Text("连接语音账号") }
                }
            }
        } else {
            floatingDeckCard {
                if !controller.hasRequiredBeginnerVoiceLines {
                    Text("先生成带中英文的课程，再开始实时陪练。")
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
                RealtimeModelDiscoveryPicker(providers: controller.providers, selectedProviderID: $controller.realtimeProviderID)
                if let provider = controller.selectedRealtimeProvider {
                    if let backend = LiveVoicePolicy.backend(for: provider) {
                        LiveVoiceOptions(key: LiveVoicePreferences.key(subject: "practice", backend: backend), backend: backend)
                            .id(backend)
                    }
                    let chosenModel = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
                    deckCTAButton(font: .subheadline.weight(.bold), foreground: controller.theme.solidForeground, fill: controller.theme.solidFill, minHeight: 46) {
                        controller.startRealtimeCall(provider: provider)
                    } label: { Label("发起实时语音陪练", systemImage: "waveform.and.mic") }
                        .disabled(chosenModel.isEmpty || !controller.hasRequiredBeginnerVoiceLines)
                        .accessibilityIdentifier("practice.start")
                }
            }
        }
    }

    @ViewBuilder private var pendingReplyActions: some View {
        Button("重试上一轮回复") { controller.sendTurnBasedUtterance(in: modelContext) }
        Button("编辑重发") { controller.resolvePendingTurn(edit: true) }
        Button("放弃", role: .destructive) { controller.resolvePendingTurn(edit: false) }
    }

    private var turnBasedComposer: some View {
        VStack(spacing: 6) {
            if let err = controller.speech.speechError {
                Text(err).font(.caption2).foregroundStyle(DS.StatusText.warning)
            }
            if controller.pendingTurn != nil && !controller.isSending {
                ViewThatFits(in: .horizontal) {
                    HStack { pendingReplyActions }
                    VStack { pendingReplyActions }
                }
                .buttonStyle(.bordered)
            }
            HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
                composerCircleButton(
                    systemImage: controller.speech.isRecording ? "stop.circle.fill" : "mic.circle.fill", size: 32,
                    tint: controller.speech.isRecording ? Color.red : controller.theme.solidFill,
                    disabled: controller.isSending || controller.pendingTurn != nil,
                    accessibilityLabel: controller.speech.isRecording ? String(localized: "停止录音") : String(localized: "开口回答")
                ) { controller.toggleTurnRecording() }

                TextField("开口说或输入外语回答…", text: $controller.draftInput, axis: .vertical)
                    .disabled(controller.pendingTurn != nil)
                    .textInputAutocapitalization(.sentences).lineLimit(1...4)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))

                composerCircleButton(
                    systemImage: "arrow.up.circle.fill", size: 31,
                    tint: controller.canSendTurn ? controller.theme.solidFill : Color.secondary.opacity(0.32),
                    disabled: !controller.canSendTurn, accessibilityLabel: String(localized: "发送回答")
                ) { controller.sendTurnBasedUtterance(in: modelContext) }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .dsFloatingIsland(cornerRadius: DS.Radius.island)
            .padding(.horizontal, DS.Spacing.md).padding(.bottom, DS.Spacing.xs)
        }
    }

    private func isPresent<T>(_ keyPath: ReferenceWritableKeyPath<CoachRoleplayController, T?>) -> Binding<Bool> {
        Binding(get: { controller[keyPath: keyPath] != nil }, set: { if !$0 { controller[keyPath: keyPath] = nil } })
    }

    private func phraseChip(icon: String, text: String, foreground: Color, fill: Color, bordered: Bool = false) -> some View {
        HStack(spacing: 4) { Image(systemName: icon).font(.caption2); Text(text).font(.caption.weight(.semibold)) }
            .foregroundStyle(foreground).padding(.horizontal, 10).padding(.vertical, 5).background(fill, in: Capsule())
            .overlay { if bordered { Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1) } }
    }

    private func deckCTAButton<Label: View>(font: Font = .caption.weight(.bold), foreground: Color, fill: Color, minHeight: CGFloat = DS.TouchTarget.minimum,
                                            action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            label().font(font).foregroundStyle(foreground).frame(maxWidth: .infinity, minHeight: minHeight)
                .background(fill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
        }.buttonStyle(.plain)
    }

    private func floatingDeckCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm, content: content)
            .padding(DS.Spacing.md).dsFloatingIsland(cornerRadius: DS.Radius.island)
            .padding(.horizontal, DS.Spacing.md).padding(.bottom, DS.Spacing.xs)
    }

    private func composerCircleButton(systemImage: String, size: CGFloat, tint: Color, disabled: Bool, accessibilityLabel: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage).font(.system(size: size)).foregroundStyle(tint)
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
        }.buttonStyle(.plain).disabled(disabled).accessibilityLabel(accessibilityLabel)
    }
}
