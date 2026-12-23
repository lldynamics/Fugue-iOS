import AVFAudio
import FugueCore
import FugueLLM
import PDFKit
import PhotosUI
import SwiftData
import SwiftUI
import FuguePersistence

extension LiveVoiceRuntime {
    func sendPickedPhoto(generation: UUID, load: () async throws -> ImportedPhoto?) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && state.phase == .active(generation: generation) && !state.isFinishing
        }
        guard isCurrent() else { return }
        do {
            let photo = try await load()
            guard isCurrent() else { return }
            guard let data = photo?.attachment.hydratedData(from: .shared, maximumBytes: AttachmentProcessor.maximumFileBytes),
                  let image = UIImage(data: data) else { throw AttachmentError.unreadableImage }
            await sendImage(image)
        } catch {
            if isCurrent() { state.status = AttachmentError.unreadableImage.localizedDescription }
        }
    }
}

struct VoiceMemorySelection {
    private(set) var ids = Set<UUID>()
    private var initialized = false

    mutating func suggestOnce(_ suggested: Set<UUID>) {
        guard !initialized else { return }
        ids = suggested
        initialized = true
    }

    mutating func restrict(to allowed: [UUID]) { ids.formIntersection(allowed) }
    mutating func set(_ id: UUID, selected: Bool) {
        if selected { ids.insert(id) } else { ids.remove(id) }
    }
}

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
    @State private var memorySelection = VoiceMemorySelection()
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

    private var appEnvironment: AppEnvironment { injectedAppEnvironment ?? .shared }
    private var theme: DS.AccentTheme { appEnvironment.preferences.accentTheme }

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
        memorySelection.ids.intersection(allowedMemories.map(\.id))
    }

    private var boundVolumeIDs: [UUID] {
        LiveVoiceToolCoordinator.boundVolumeIDs(for: chat)
    }

    private var canProposeMemoryInCall: Bool {
        !omitMemory && chat.assistanceSettings.usePersonalMemory
    }

    @State private var availablePDFs: [(id: UUID, title: String, pdfURL: URL)] = []
    private var shareablePDFBooks: [(id: UUID, title: String, pdfURL: URL)] {
        let authorized = Set(boundVolumeIDs)
        return availablePDFs.filter { authorized.contains($0.id) }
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
            guard let generation = voice.state.phase.generation, voice.state.isReadyForSpeech else { return }
            Task {
                await voice.sendPickedPhoto(generation: generation) {
                    try await newItem.loadTransferable(type: ImportedPhoto.self)
                }
            }
        }
        .task(id: boundVolumeIDs) {
            let books = await LiveCallBookPDFPageSheet.loadPDFs(boundVolumeIDs, in: context.container)
            if !Task.isCancelled { availablePDFs = books }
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
            memorySelection.suggestOnce(Set(suggested.map(\.id)))
        }
        .onChange(of: allowedMemories.map(\.id)) { _, ids in
            memorySelection.restrict(to: ids)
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
        let review = selectedAccount.map { provider in
            let model = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
            return snapshot(provider.makeTarget(for: ModelSpec(id: model)), now: .now, includeFriendMemory: true)
        }
        return ScrollView {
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
                    if let provider = selectedAccount {
                        let chosenModel = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
                        let memCount = review?.personalMemoryCount ?? 0
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: DS.Spacing.xs) {
                                DSBadge(
                                    text: chosenModel.isEmpty ? provider.name : "\(provider.name) · \(chosenModel)",
                                    icon: "waveform",
                                    style: .accent(theme)
                                )
                                DSBadge(
                                    text: preferTapToTalk ? String(localized: "点按发言") : String(localized: "自动插话"),
                                    icon: preferTapToTalk ? "hand.tap" : "mic",
                                    style: .neutral
                                )
                                if memCount > 0 {
                                    DSBadge(
                                        text: String(localized: "记忆 \(memCount) 条"),
                                        icon: "brain.head.profile",
                                        style: .neutral
                                    )
                                }
                            }
                        }
                        .accessibilityIdentifier("chatLive.quickSummary")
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
                        memorySharingReview(count: review?.personalMemoryCount ?? 0)

                        if !allowedMemories.isEmpty {
                            Divider().overlay(DS.Surface.hairline)
                            DisclosureGroup("本次携带的个人记忆（\(selectedMemoryIDs.count)/\(allowedMemories.count)）") {
                                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                                    ForEach(allowedMemories) { memory in
                                        Toggle(
                                            memory.content,
                                            isOn: Binding(
                                                get: { memorySelection.ids.contains(memory.id) },
                                                set: { on in
                                                    memorySelection.set(memory.id, selected: on)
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

                        if !omitMemory {
                            if let friendText = review?.friendMemoryText {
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
                    }
                    .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
                }
            }
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
            .padding(DS.Spacing.lg)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let provider = selectedAccount {
                let chosenModel = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    primaryActionButton("开始实时通话", systemImage: "waveform.and.mic", minHeight: 48) {
                        start(provider, modelID: chosenModel)
                    }
                    .hoverEffect(.highlight)
                    .disabled(chosenModel.isEmpty)
                    .accessibilityIdentifier("chatLive.start")

                    Text("仅在前台传送麦克风声音与当前分支近期文字至 \(provider.name)（切后台自动落盘暂停；仅在你主动点击「发画面」时上传单帧图片）。")
                        .font(.caption2)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, DS.Spacing.lg)
                .padding(.top, DS.Spacing.sm)
                .padding(.bottom, DS.Spacing.sm)
                .background(DS.Surface.card.ignoresSafeArea(edges: .bottom))
                .overlay(alignment: .top) { Divider().accessibilityHidden(true) }
            }
        }
    }

    private func memorySharingReview(count: Int) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            if let provider = selectedAccount {
                let model = RealtimeModelDiscoveryPicker.resolvedModelID(for: provider)
                if !model.isEmpty {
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
                    onShareBookPage: !shareablePDFBooks.isEmpty ? { showBookPagePicker = true } : nil,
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
            !chat.isGroupMode && !appEnvironment.sessionStore.isGenerating(in: chat.id) &&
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
            appEnvironment.speech.stopSpeaking()
            appEnvironment.speech.stopDictationIfActive()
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
                appEnvironment.sync.markWorkspaceChanged(in: context)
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
