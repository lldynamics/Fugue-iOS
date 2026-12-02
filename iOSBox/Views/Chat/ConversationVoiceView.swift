import AVFAudio
import FugueCore
import FugueLLM
import SwiftData
import SwiftUI

struct ConversationVoiceView<Timeline: View>: View {
    let chat: Conversation
    let omitMemory: Bool
    @ViewBuilder let timeline: (LiveVoiceSession) -> Timeline

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var phase
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \PersonalMemory.createdAt) private var memories: [PersonalMemory]
    @AppStorage("chat.liveVoice.providerID") private var preferredID = ""
    @AppStorage("chat.liveVoice.tapToTalk") private var preferTapToTalk = false

    @State private var providerID: UUID?
    @State private var excluded = Set<UUID>()
    @State private var consent = AIConsentGate()
    @State private var voice = LiveVoiceSession()
    @State private var writer: ConversationVoiceWriter?
    @State private var activeProviderName = ""
    @State private var activeMicrophoneScope: String?
    @State private var activeModelID = ""
    @State private var saveError: String?
    @State private var connectingAccount = false
    @State private var visible = false
    @State private var oldIdleTimer: Bool?
    @State private var startTask: Task<Void, Never>?

    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }

    private var accounts: [ProviderConfig] {
        providers.filter(LiveVoiceSession.supports)
    }

    private var selectedAccount: ProviderConfig? {
        accounts.first(where: { $0.id == providerID }) ?? accounts.first
    }

    private var allowedMemories: [PersonalMemory] {
        guard !omitMemory, chat.assistanceSettings.usePersonalMemory else { return [] }
        let scope = chat.assistanceSettings.scopedMemoryIDs
        return memories.filter { $0.isEnabled && (scope?.contains($0.id) ?? true) }
    }

    private var selectedMemoryIDs: Set<UUID> {
        Set(allowedMemories.map(\.id)).subtracting(excluded)
    }

    private func snapshot(_ target: ResolvedModelTarget, now: Date) -> ConversationVoiceContext {
        ConversationVoiceContext(
            chat: chat,
            target: target,
            omitMemory: omitMemory,
            selectedIDs: selectedMemoryIDs,
            context: context,
            now: now
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                if writer == nil {
                    setupScrollContent
                } else {
                    activeCallContent
                }
            }
            .background(DS.Surface.grouped.ignoresSafeArea())
            .navigationTitle("实时通话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        FugueSealMark(character: "音", size: 22, theme: theme)
                        Text("实时通话")
                            .font(.system(.headline, design: .serif).weight(.bold))
                    }
                }
                if writer == nil || (!voice.running && saveError != nil) {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                            .tint(.primary)
                    }
                }
            }
        }
        .sheet(isPresented: $connectingAccount) {
            FirstModelSetupSheet { target in
                preferredID = target.providerID.uuidString
                providerID = target.providerID
                connectingAccount = false
            }
        }
        .aiConsentSheet(consent)
        .interactiveDismissDisabled(writer != nil && voice.running)
        .onAppear {
            visible = true
            let allowed = allowedMemories
            let topic = ChatEngine.shared.bookQuestion(in: ConversationTree.activeMessages(in: chat))
            let suggested = PersonalMemory.suggested(allowed, allowedIDs: chat.assistanceSettings.scopedMemoryIDs, topic: topic)
            excluded = Set(allowed.map(\.id)).subtracting(suggested.map(\.id))
        }
        .onChange(of: accounts.map(\.id), initial: true) { _, ids in
            guard writer == nil, !ids.contains(where: { $0 == providerID }) else { return }
            providerID = [UUID(uuidString: preferredID), chat.primaryTarget?.providerID, ids.first]
                .compactMap { $0 }
                .first(where: ids.contains)
        }
        .onChange(of: voice.running) { _, running in
            if running {
                oldIdleTimer = UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled = true
            } else {
                saveAndReleaseAudio()
            }
        }
        .onChange(of: phase) { _, newPhase in
            if newPhase == .background {
                stopImmediately()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            if (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue {
                stopImmediately()
            }
        }
        .onDisappear {
            visible = false
            stopImmediately()
        }
    }

    private var setupScrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                    HStack(spacing: 10) {
                        FugueSealMark(character: "呼", size: 28, theme: theme)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(chat.title)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("沿用当前分支近期上下文与人设，挂断后自动将双端转写续入对话树。")
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }
                }
                .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)

                if accounts.isEmpty {
                    VStack(alignment: .leading, spacing: DS.Spacing.md) {
                        Text("实时通话支持 OpenAI 官方（Responses API）与 Google Gemini 官方账号。")
                            .font(.subheadline)
                            .foregroundStyle(DS.Surface.inkSecondary)
                        Button {
                            connectingAccount = true
                        } label: {
                            Label("连接实时语音账号", systemImage: "bolt.horizontal.circle.fill")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(theme.solidForeground)
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }
                    .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
                } else {
                    VStack(alignment: .leading, spacing: DS.Spacing.md) {
                        RealtimeModelDiscoveryPicker(providers: providers, selectedProviderID: $providerID)

                        Divider().overlay(DS.Surface.hairline)

                        HStack {
                            Text("默认发言方式")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DS.Surface.inkSecondary)
                            Spacer()
                            Picker("默认发言方式", selection: $preferTapToTalk) {
                                Text("自动插话").tag(false)
                                Text("点按发言").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .frame(maxWidth: 200)
                        }

                        if !allowedMemories.isEmpty {
                            Divider().overlay(DS.Surface.hairline)
                            DisclosureGroup("本次携带的个人记忆（\(selectedMemoryIDs.count)/\(allowedMemories.count)）") {
                                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                                    ForEach(allowedMemories) { memory in
                                        Toggle(
                                            memory.content,
                                            isOn: Binding(
                                                get: { !excluded.contains(memory.id) },
                                                set: { on in
                                                    if on { excluded.remove(memory.id) }
                                                    else { excluded.insert(memory.id) }
                                                }
                                            )
                                        )
                                        .font(.caption)
                                    }
                                }
                                .padding(.top, DS.Spacing.xs)
                            }
                            .font(.caption.weight(.semibold))
                        }

                        if let provider = selectedAccount {
                            let chosenModel = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
                            Button {
                                start(provider, modelID: chosenModel)
                            } label: {
                                Label("开始实时通话", systemImage: "waveform.and.mic")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(theme.solidForeground)
                                    .frame(maxWidth: .infinity, minHeight: 48)
                                    .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                            .disabled(chosenModel.isEmpty)
                            .accessibilityIdentifier("chatLive.start")

                            Text("仅在前台传送麦克风声音与当前分支近期文字至 \(provider.name)（切后台自动落盘暂停，附件原件不会随通话上传）。")
                                .font(.caption2)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }
                    .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
                }
            }
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
            .padding(DS.Spacing.lg)
        }
    }

    private var activeCallContent: some View {
        VStack(spacing: 0) {
            timeline(voice)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: DS.Spacing.xs) {
                if voice.incompleteTranscript {
                    Text("部分转写尚未完成，已排除在后续自动上下文之外。")
                        .font(.caption2)
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
                if let saveError {
                    Text(saveError)
                        .font(.caption2)
                        .foregroundStyle(DS.StatusText.error)
                }

                RealtimeVoiceCallControlBar(
                    voice: voice,
                    providerName: activeProviderName,
                    modelID: activeModelID,
                    endButtonTitle: voice.running ? String(localized: "结束通话") : String(localized: "返回对话"),
                    endButtonAccessibilityID: "chatLive.end",
                    onResumeInterrupted: (!voice.running && selectedAccount != nil) ? {
                        if let account = selectedAccount {
                            resumeInSameBranch(account)
                        }
                    } : nil,
                    onEndCall: {
                        Task {
                            guard !voice.isFinishing else { return }
                            if voice.running {
                                await voice.finishWithTranscript()
                            }
                            saveAndReleaseAudio()
                            if saveError == nil {
                                dismiss()
                            }
                        }
                    }
                )
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.bottom, DS.Spacing.xs)
            }
        }
    }

    private func start(_ provider: ProviderConfig, modelID: String) {
        let id = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        let target = provider.makeTarget(for: ModelSpec(id: id))
        let now = Date()
        let prepared = snapshot(target, now: now)
        let microphone = LiveVoiceSession.microphoneApproval(provider: provider, model: id, coaching: false)
        let current = {
            visible && phase == .active && chat.modelContext != nil && !chat.isDeleted &&
            !chat.isArenaMode && !chat.isGroupMode && !ChatEngine.shared.isGenerating(in: chat.id) &&
            accounts.contains(where: { $0.id == target.providerID }) && snapshot(target, now: now) == prepared &&
            microphone == LiveVoiceSession.microphoneApproval(provider: provider, model: id, coaching: false)
        }
        let recipients = RealtimeModelDiscoveryPicker.consentRecipients(for: provider, modelID: id, isCoaching: false)
        consent.perform(recipients: recipients, automaticRecipients: [microphone.disclosure], automaticScopes: [microphone.scope],
                        forceConfirmation: activeMicrophoneScope.map { $0 != microphone.scope } ?? false, isCurrent: current) {
            guard current(), writer == nil else { return }
            preferredID = provider.id.uuidString
            activeProviderName = provider.name
            activeMicrophoneScope = microphone.scope
            activeModelID = id
            let sink = ConversationVoiceWriter(
                chat: chat,
                target: target,
                context: context,
                selectedMemoryIDs: selectedMemoryIDs,
                omitMemory: omitMemory
            )
            writer = sink
            voice.lines = []
            voice.checkpoint = { lines in try sink.save(lines) }
            SpeechService.shared.stopSpeaking()
            SpeechService.shared.stopDictationIfActive()
            startTask?.cancel()
            startTask = Task {
                guard visible, phase == .active, writer === sink else { return }
                await voice.start(
                    provider: provider,
                    model: id,
                    approval: microphone,
                    tapToTalk: preferTapToTalk,
                    chatContext: prepared,
                    ledgerConversationID: chat.id,
                    isCurrent: current
                )
            }
        }
    }

    private func resumeInSameBranch(_ provider: ProviderConfig) {
        saveAndReleaseAudio()
        guard saveError == nil else { return }
        let chosen = activeModelID.isEmpty ? RealtimeModelDiscoveryPicker.resolvedModelID(for: provider) : activeModelID
        writer = nil
        voice.lines = []
        start(provider, modelID: chosen)
    }

    private func saveAndReleaseAudio() {
        if let oldIdleTimer {
            UIApplication.shared.isIdleTimerDisabled = oldIdleTimer
            self.oldIdleTimer = nil
        }
        do {
            try writer?.save(voice.lines, ending: true)
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func stopImmediately() {
        startTask?.cancel()
        startTask = nil
        if voice.running {
            voice.stop()
        }
        saveAndReleaseAudio()
    }
}
