import AVFAudio
import FugueCore
import FugueLLM
import PDFKit
import PhotosUI
import SwiftData
import SwiftUI
import FuguePersistence

struct ConversationVoiceView<Timeline: View>: View {
    let chat: Conversation
    let omitMemory: Bool
    @ViewBuilder let timeline: (LiveVoiceRuntime) -> Timeline

    @Environment(AppEnvironment.self) private var injectedAppEnvironment: AppEnvironment?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var phase
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \PersonalMemory.createdAt) private var memories: [PersonalMemory]
    @AppStorage("chat.liveVoice.providerID") private var preferredID = ""
    @AppStorage("chat.liveVoice.tapToTalk") private var preferTapToTalk = false
    @AppStorage("chat.liveVoice.enableTools") private var enableInCallTools = true

    @State private var providerID: UUID?
    @State private var excluded = Set<UUID>()
    @State private var includeFriendMemory = false
    @State private var consent = AIConsentGate()
    @State private var voice: LiveVoiceRuntime
    @State private var writer: ConversationVoiceWriter?
    @State private var activeProviderID: UUID?
    @State private var activeProviderName = ""
    @State private var activeMicrophoneScope: String?
    @State private var activeModelID = ""
    @State private var saveError: String?
    @State private var memorySaveError: String?
    @State private var connectingAccount = false
    @State private var visible = false
    @State private var oldIdleTimer: Bool?
    @State private var startTask: Task<Void, Never>?
    @State private var showCameraPicker = false
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showBookPagePicker = false
    @State private var showPersonalMemory = false
    @State private var immersive = false
    @State private var showingReview = false
    @State private var proposedCallMemories: [String] = []

    init(chat: Conversation, omitMemory: Bool, voice: LiveVoiceRuntime = LiveVoiceRuntime(),
         writer: ConversationVoiceWriter? = nil, @ViewBuilder timeline: @escaping (LiveVoiceRuntime) -> Timeline) {
        self.chat = chat
        self.omitMemory = omitMemory
        self.timeline = timeline
        _voice = State(initialValue: voice)
        _writer = State(initialValue: writer)
    }

    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }

    private func preferenceKey(_ backend: RealtimeVoiceBackend) -> String {
        let subject = FriendMemorySubject.subjects(in: chat).first?.friendKey ?? chat.id.uuidString
        return LiveVoicePreferences.key(subject: subject, backend: backend)
    }

    private var accounts: [ProviderConfig] {
        providers.filter(LiveVoicePolicy.supports)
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

    private var boundVolumeIDs: [UUID] {
        LiveVoiceToolCoordinator.boundVolumeIDs(for: chat)
    }

    private var canProposeMemoryInCall: Bool {
        !omitMemory && chat.assistanceSettings.usePersonalMemory
    }

    private var hasShareablePDFBook: Bool {
        boundVolumeIDs.contains { BookPDFSourceStore.shared.hasOriginalPDF(for: $0) && (try? BookLibrary.find($0, in: context)) != nil }
    }

    private var shareablePDFBooks: [(id: UUID, title: String, pdfURL: URL)] {
        boundVolumeIDs.compactMap { id in
            guard BookPDFSourceStore.shared.hasOriginalPDF(for: id),
                  let book = try? BookLibrary.find(id, in: context) else {
                return nil
            }
            return (id: book.id, title: book.title, pdfURL: BookPDFSourceStore.shared.fileURL(for: book.id))
        }
    }

    private func snapshot(_ target: ResolvedModelTarget, now: Date, includeFriendMemory override: Bool? = nil) -> ConversationVoiceContext {
        ConversationVoiceContext(
            chat: chat,
            target: target,
            omitMemory: omitMemory,
            selectedIDs: selectedMemoryIDs,
            context: context,
            includeFriendMemory: override ?? includeFriendMemory,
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
                if writer != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Toggle(isOn: $immersive) { Text("沉浸通话", tableName: "VoiceMemory") }
                            Button {
                                Task {
                                    if voice.state.isRunning { await voice.finishWithTranscript() }
                                    saveAndReleaseAudio()
                                    if saveError == nil { showingReview = true }
                                }
                            } label: {
                                if voice.state.isRunning { Text("挂断并总结", tableName: "VoiceMemory") }
                                else { Text("通话总结", tableName: "VoiceMemory") }
                            }
                            .disabled(voice.state.isFinishing)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .accessibilityLabel(Text("通话选项", tableName: "VoiceMemory"))
                        }
                        .accessibilityIdentifier("chatLive.options")
                    }
                }
                if writer == nil || (!voice.state.isRunning && saveError != nil) {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                            .tint(.primary)
                    }
                }
            }
        }
        .sheet(isPresented: $showingReview) {
            LiveVoiceReview(chat: chat, lines: voice.transcript.lines,
                            connectedAt: voice.state.connectedAt, endedAt: voice.state.endedAt,
                            elapsed: voice.state.elapsedCallSeconds, allowMemory: canProposeMemoryInCall,
                            proposals: $proposedCallMemories, error: $memorySaveError,
                            saveMemory: saveProposedCallMemory)
        }
        .sheet(isPresented: $connectingAccount) {
            FirstModelSetupSheet { target in
                preferredID = target.providerID.uuidString
                providerID = target.providerID
                connectingAccount = false
            }
        }
        .sheet(isPresented: $showCameraPicker) {
            CameraPickerView { image in
                Task { await voice.sendImage(image) }
            }
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhotoItem, matching: .images)
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            selectedPhotoItem = nil
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    await voice.sendImage(image)
                }
            }
        }
        .sheet(isPresented: $showBookPagePicker) {
            LiveCallBookPDFPageSheet(books: shareablePDFBooks) { image, caption in
                Task { await voice.sendImage(image, caption: caption) }
            }
        }
        .sheet(isPresented: $showPersonalMemory) {
            NavigationStack {
                PersonalMemoryView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("完成") { showPersonalMemory = false }
                        }
                    }
            }
        }
        .aiConsentSheet(consent)
        .interactiveDismissDisabled(writer != nil && voice.state.isRunning)
        .onAppear {
            visible = true
            let allowed = allowedMemories
            let topic = PromptAssembler.bookQuestion(in: ConversationTree.activeMessages(in: chat))
            let suggested = PersonalMemory.suggested(allowed, allowedIDs: chat.assistanceSettings.scopedMemoryIDs, topic: topic)
            excluded = Set(allowed.map(\.id)).subtracting(suggested.map(\.id))
        }
        .onChange(of: accounts.map(\.id), initial: true) { _, ids in
            guard writer == nil, !ids.contains(where: { $0 == providerID }) else { return }
            providerID = [UUID(uuidString: preferredID), chat.primaryTarget?.providerID, ids.first]
                .compactMap { $0 }
                .first(where: ids.contains)
        }
        .onChange(of: voice.state.isRunning) { _, running in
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
                voice.pauseForInterruption()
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
                            Text("通话转写保存在这段对话里。挂断后可以继续打字，换语音模型也不用新建对话。")
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }
                }
                .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)

                if let saved = ConversationVoiceContext.lastSavedTranscript(in: chat) {
                    VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                        Text("上次已保存的通话转写", tableName: "VoiceMemory")
                            .font(.subheadline.weight(.semibold))
                        Text(verbatim: saved.content)
                            .font(.callout)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.card, padding: DS.Spacing.md)
                    .accessibilityIdentifier("chatLive.lastSavedTranscript")
                }

                if accounts.isEmpty {
                    VStack(alignment: .leading, spacing: DS.Spacing.md) {
                        Text("实时通话支持 OpenAI 官方（Responses API）与 Google Gemini 官方账号。")
                            .font(.subheadline)
                            .foregroundStyle(DS.Surface.inkSecondary)
                        primaryActionButton("连接实时语音账号", systemImage: "bolt.horizontal.circle.fill") {
                            connectingAccount = true
                        }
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

                        Divider().overlay(DS.Surface.hairline)
                        if let provider = selectedAccount, let backend = LiveVoicePolicy.backend(for: provider) {
                            LiveVoiceOptions(key: preferenceKey(backend), backend: backend)
                                .id(preferenceKey(backend))
                        }
                        memorySharingReview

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

                        if !omitMemory, let provider = selectedAccount {
                            let model = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
                            let target = provider.makeTarget(for: ModelSpec(id: model))
                            if let friendText = snapshot(target, now: .now, includeFriendMemory: true).friendMemoryText {
                                Divider().overlay(DS.Surface.hairline)
                                Toggle("本次发送好友记忆", isOn: $includeFriendMemory)
                                    .font(.caption.weight(.semibold))
                                    .accessibilityIdentifier("chatLive.friendMemoryToggle")
                                ScrollView {
                                    Text(verbatim: friendText)
                                        .font(.caption)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .frame(maxHeight: 120)
                                .accessibilityIdentifier("chatLive.friendMemoryPreview")
                            }
                        }

                        if !boundVolumeIDs.isEmpty || canProposeMemoryInCall {
                            Divider().overlay(DS.Surface.hairline)
                            Toggle(isOn: $enableInCallTools) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("通话中启用本地工具")
                                        .font(.caption.weight(.semibold))
                                    Text("允许模型在通话中检索绑定书籍（遵循防剧透进度）或提议记入个人记忆。")
                                        .font(.caption2)
                                        .foregroundStyle(DS.Surface.inkSecondary)
                                }
                            }
                            .tint(theme.solidFill)
                        }

                        if let provider = selectedAccount {
                            let chosenModel = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
                            primaryActionButton("开始实时通话", systemImage: "waveform.and.mic", minHeight: 48) {
                                start(provider, modelID: chosenModel)
                            }
                            .hoverEffect(.highlight)
                            .disabled(chosenModel.isEmpty)
                            .accessibilityIdentifier("chatLive.start")

                            Text("仅在前台传送麦克风声音与当前分支近期文字至 \(provider.name)（切后台自动落盘暂停；仅在你主动点击「发画面」时上传单帧图片）。")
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

    private var memorySharingReview: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            if let provider = selectedAccount {
                let model = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
                if !model.isEmpty {
                    let target = provider.makeTarget(for: ModelSpec(id: model))
                    let count = snapshot(target, now: .now).personalMemoryCount
                    if count > 0 {
                        Text("本次会向 \(provider.name) · \(model) 发送 \(count) 条个人记忆。", tableName: "VoiceMemory")
                    } else {
                        Text("本次通话不发送个人记忆。", tableName: "VoiceMemory")
                    }
                }
            }
            Button("管理个人长期记忆") { showPersonalMemory = true }
                .accessibilityIdentifier("chatLive.managePersonalMemory")
        }
        .font(.caption)
        .foregroundStyle(DS.Surface.inkSecondary)
        .accessibilityIdentifier("chatLive.memorySharingReview")
    }

    private var activeCallContent: some View {
        CallWorkspaceLayout {
            if immersive {
                LiveVoiceFocusView(voice: voice)
            } else {
                timeline(voice)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } controls: {
            VStack(spacing: DS.Spacing.xs) {
                if voice.transcript.incompleteTranscript {
                    Text("部分转写尚未完成，已排除在后续自动上下文之外。")
                        .font(.caption2)
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
                if let saveError {
                    Text(saveError)
                        .font(.caption2)
                        .foregroundStyle(DS.StatusText.error)
                }
                if let memorySaveError {
                    Text(memorySaveError)
                        .font(.caption2)
                        .foregroundStyle(DS.StatusText.error)
                }

                if let proposed = proposedCallMemories.first {
                    HStack(spacing: DS.Spacing.sm) {
                        Image(systemName: "brain.head.profile")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.readableText)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("模型提议保存记忆")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(DS.Surface.inkSecondary)
                            ScrollView {
                                Text(proposed)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .frame(maxHeight: 120)
                        }
                        Spacer(minLength: 0)
                        Button("记住") {
                            saveProposedCallMemory(proposed)
                        }
                        .font(.caption.weight(.bold))
                        .foregroundStyle(theme.solidForeground)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(theme.solidFill, in: Capsule())
                        .buttonStyle(.plain)

                        Button("忽略") {
                            memorySaveError = nil
                            proposedCallMemories.removeFirst()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .buttonStyle(.plain)
                    }
                    .padding(DS.Spacing.sm)
                    .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                            .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                    )
                    .frame(maxWidth: 760)
                    .padding(.horizontal, DS.Spacing.md)
                }

                RealtimeVoiceCallControlBar(
                    voice: voice,
                    providerName: activeProviderName,
                    modelID: activeModelID,
                    endButtonTitle: voice.state.isRunning
                        ? (immersive ? String(localized: "挂断", table: "VoiceMemory") : String(localized: "挂断并返回对话"))
                        : String(localized: "返回对话"),
                    endButtonAccessibilityID: "chatLive.end",
                    immersive: immersive,
                    onCaptureCamera: { showCameraPicker = true },
                    onPickPhoto: { showPhotoPicker = true },
                    onShareBookPage: hasShareablePDFBook ? { showBookPagePicker = true } : nil,
                    onResumeInterrupted: (!voice.state.isRunning && selectedAccount != nil) ? {
                        if let account = selectedAccount {
                            resumeInSameBranch(account)
                        }
                    } : nil,
                    onEndCall: {
                        Task {
                            guard !voice.state.isFinishing else { return }
                            if voice.state.isRunning {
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
        let microphone = LiveVoicePolicy.microphoneApproval(provider: provider, model: id, coaching: false)
        let connectionCheck = provider.transmissionCheck()
        let current = {
            visible && phase == .active && chat.modelContext != nil && !chat.isDeleted &&
            !chat.isGroupMode && !(injectedAppEnvironment ?? .shared).sessionStore.isGenerating(in: chat.id) &&
            accounts.contains(where: { $0.id == target.providerID }) && snapshot(target, now: now) == prepared &&
            microphone == LiveVoicePolicy.microphoneApproval(provider: provider, model: id, coaching: false) &&
            (try? connectionCheck()) != nil
        }
        let recipients = RealtimeModelDiscoveryPicker.consentRecipients(for: provider, modelID: id, isCoaching: false)
        consent.perform(recipients: recipients, automaticRecipients: [microphone.disclosure], automaticScopes: [microphone.scope],
                        forceConfirmation: activeMicrophoneScope.map { $0 != microphone.scope } ?? false, isCurrent: current) {
            guard current(), writer == nil else { return }
            preferredID = provider.id.uuidString
            activeProviderID = provider.id
            activeProviderName = provider.name
            memorySaveError = nil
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
            voice.transcript.reset()
            proposedCallMemories = []
            voice.checkpoint = { [transcript = voice.transcript] _ in try transcript.persistChanges(to: sink) }
            let boundIDs = boundVolumeIDs
            let chapterLimits = chat.readingChapterLimits
            let bookAuthorization: @MainActor @Sendable (String) -> Bool = { name in
                guard name == "search_documents" else { return true }
                return chat.modelContext != nil && !chat.isDeleted
                    && Set(LiveVoiceToolCoordinator.boundVolumeIDs(for: chat)) == Set(boundIDs)
                    && chat.readingChapterLimits == chapterLimits
                    && boundIDs.allSatisfy { (try? BookLibrary.find($0, in: context)) != nil }
            }
            voice.isToolResultAuthorized = bookAuthorization
            let tools = enableInCallTools
                ? LiveVoiceToolCoordinator.definitions(
                    hasBoundBooks: !boundIDs.isEmpty,
                    allowMemoryProposals: canProposeMemoryInCall
                )
                : []
            if tools.isEmpty {
                voice.toolHandler = nil
            } else {
                voice.toolHandler = { callID, name, argumentsJSON in
                    guard bookAuthorization(name) else {
                        return (String(localized: "检索绑定书籍"), #"{"error":"Book authorization changed."}"#)
                    }
                    return await LiveVoiceToolCoordinator.execute(
                        callID: callID,
                        name: name,
                        argumentsJSON: argumentsJSON,
                        boundVolumeIDs: boundIDs,
                        chapterLimits: chapterLimits,
                        context: context,
                        onProposeMemory: { fact in
                            if !proposedCallMemories.contains(fact), proposedCallMemories.count < 5 {
                                proposedCallMemories.append(fact)
                            }
                        }
                    )
                }
            }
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
                    tools: tools,
                    preferences: .load(preferenceKey(LiveVoicePolicy.backend(for: provider) ?? .openAI)),
                    ledgerConversationID: chat.id,
                    isCurrent: current
                )
            }
        }
    }

    private func resumeInSameBranch(_ provider: ProviderConfig) {
        saveAndReleaseAudio()
        guard saveError == nil else { return }
        let chosen = activeProviderID == provider.id && !activeModelID.isEmpty
            ? activeModelID
            : RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
        writer = nil
        voice.transcript.reset()
        start(provider, modelID: chosen)
    }

    private func saveAndReleaseAudio() {
        if let oldIdleTimer {
            UIApplication.shared.isIdleTimerDisabled = oldIdleTimer
            self.oldIdleTimer = nil
        }
        do {
            try writer?.save(voice.transcript.lines, ending: true)
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func saveProposedCallMemory(_ fact: String) {
        memorySaveError = nil
        guard canProposeMemoryInCall, PersistenceController.canCommitUserData(in: context) else {
            memorySaveError = String(localized: "当前无法保存到本机记忆。")
            return
        }
        let trimmed = String(fact.trimmingCharacters(in: .whitespacesAndNewlines).prefix(PersonalMemory.maximumCharacters))
        guard !trimmed.isEmpty else { return }
        do {
            // Keep the memory write separate from unsaved transcript changes.
            let transaction = ModelContext(context.container)
            let stored = try transaction.fetch(FetchDescriptor<PersonalMemory>())
            if !stored.contains(where: { $0.content.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                guard stored.count < PersonalMemory.maximumCount else {
                    memorySaveError = String(localized: "本机记忆已满，这条还没有保存。")
                    return
                }
                transaction.insert(PersonalMemory(content: trimmed))
                try transaction.save()
                context.processPendingChanges()
                CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
            }
            proposedCallMemories.removeAll { $0 == fact }
        } catch {
            memorySaveError = error.localizedDescription
        }
    }

    private func primaryActionButton(_ title: LocalizedStringKey, systemImage: String, minHeight: CGFloat = 46,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage).font(.subheadline.weight(.bold)).foregroundStyle(theme.solidForeground)
                .frame(maxWidth: .infinity, minHeight: minHeight)
                .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func stopImmediately() {
        startTask?.cancel()
        startTask = nil
        if voice.state.isRunning {
            voice.stop()
        }
        saveAndReleaseAudio()
    }
}

private struct LiveCallBookPDFPageSheet: View {
    let books: [(id: UUID, title: String, pdfURL: URL)]
    let onSendPage: (UIImage, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedBookIndex = 0
    @State private var pageIndex = 0
    @State private var pageCount = 1
    @State private var previewImage: UIImage?

    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }

    private var activeBook: (id: UUID, title: String, pdfURL: URL)? {
        guard books.indices.contains(selectedBookIndex) else { return books.first }
        return books[selectedBookIndex]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: DS.Spacing.md) {
                if books.count > 1 {
                    Picker("选择书籍", selection: $selectedBookIndex) {
                        ForEach(Array(books.enumerated()), id: \.offset) { idx, book in
                            Text(book.title).tag(idx)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, DS.Spacing.md)
                }

                Group {
                    if let previewImage {
                        Image(uiImage: previewImage)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                            )
                    } else {
                        ContentUnavailableView("无法预览此 PDF 页面", systemImage: "doc.questionmark")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, DS.Spacing.md)

                HStack(spacing: DS.Spacing.md) {
                    pageStepButton("chevron.left", disabled: pageIndex <= 0, step: -1)
                    Text("第 \(pageIndex + 1) / \(max(1, pageCount)) 页")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                    pageStepButton("chevron.right", disabled: pageIndex + 1 >= pageCount, step: 1)
                }

                Button {
                    guard let book = activeBook, let previewImage else { return }
                    let caption = String(localized: "这是《\(book.title)》第 \(pageIndex + 1) 页的画面，请结合当前讨论查看。")
                    onSendPage(previewImage, caption)
                    dismiss()
                } label: {
                    Label("发送这一页到通话", systemImage: "paperplane.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(theme.solidForeground)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(previewImage == nil)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.bottom, DS.Spacing.md)
            }
            .padding(.top, DS.Spacing.sm)
            .background(DS.Surface.grouped.ignoresSafeArea())
            .navigationTitle("发送书页画面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear { reloadBook(resetPage: true) }
            .onChange(of: selectedBookIndex) { _, _ in reloadBook(resetPage: true) }
            .onChange(of: pageIndex) { _, _ in reloadBook(resetPage: false) }
        }
    }

    private func pageStepButton(_ systemImage: String, disabled: Bool, step: Int) -> some View {
        Button { pageIndex += step } label: {
            Image(systemName: systemImage).frame(width: 44, height: 44).background(DS.Surface.subtle, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func reloadBook(resetPage: Bool) {
        guard let book = activeBook else {
            previewImage = nil
            pageCount = 0
            return
        }
        if let doc = PDFDocument(url: book.pdfURL) {
            pageCount = max(1, doc.pageCount)
            if resetPage || pageIndex >= pageCount {
                pageIndex = 0
            }
        }
        previewImage = BookPDFSourceStore.renderCroppedRegion(
            pdfURL: book.pdfURL,
            pageIndex: pageIndex,
            normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            scale: 1.5
        )
    }
}
