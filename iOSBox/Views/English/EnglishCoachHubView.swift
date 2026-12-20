import SwiftData
import SwiftUI
import FugueCore
import FuguePersistence

/// Unified Language & Personal English Acquisition Hub ("语习私教"):
/// Four cohesive pillars — Daily English Micro-Lessons, 8-Language Free Practice, Cross-Provider SRS & Memory, and Study Journal.
struct EnglishCoachHubView: View {
    enum CoachTab: String, CaseIterable, Identifiable {
        case today
        case freePractice
        case memory
        case journal

        var id: String { rawValue }

        var title: String {
            switch self {
            case .today: return String(localized: "今日英语")
            case .freePractice: return String(localized: "自由陪练")
            case .memory: return String(localized: "复习与记忆")
            case .journal: return String(localized: "学习日志")
            }
        }
    }

    var onClose: (() -> Void)? = nil
    var journalOnly = false
    var embeddedInSplitWorkspace = false
    var hostedInLearningNavigation = false
    var initialTab: CoachTab = .today
    var initialFreeSessionID: UUID? = nil
    var onOpenConversation: ((Conversation) -> Void)? = nil

    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @Environment(AppEnvironment.self) private var injectedEnvironment: AppEnvironment?
    private var services: AppEnvironment { injectedEnvironment ?? .shared }
    private var store: CoachRuntime { services.coach }
    private var speechCoach: CoachSpeechRuntime { services.coachSpeech }
    private var preferences: AppPreferences { services.preferences }
    @State private var consent = AIConsentGate()

    @State private var selectedTab: CoachTab
    @State private var onboardingDraft = EnglishLearnerProfile()
    @State private var activeStudioTarget: CoachStudioTarget?
    @State private var showProfileEditor = false
    @State private var showQuickKeySetup = false
    @State private var showCustomTopicAlert = false
    @State private var customTopicDraft = ""
    @State private var showTutorNotesEditor = false
    @State private var tutorNotesDraft = ""
    @State private var showAddWeakWordAlert = false
    @State private var newWeakWordDraft = ""

    @State private var isGeneratingLesson = false
    @State private var coachingDrillID: UUID?
    @State private var isArchivingLesson = false
    @State private var archiveOptionsLesson: EnglishDailyLesson?
    @State private var toastMessage: String?
    @State private var errorMessage: String?

    init(
        onClose: (() -> Void)? = nil,
        journalOnly: Bool = false,
        embeddedInSplitWorkspace: Bool = false,
        hostedInLearningNavigation: Bool = false,
        initialTab: CoachTab = .today,
        initialFreeSessionID: UUID? = nil,
        onOpenConversation: ((Conversation) -> Void)? = nil
    ) {
        self.onClose = onClose
        self.journalOnly = journalOnly
        self.embeddedInSplitWorkspace = embeddedInSplitWorkspace
        self.hostedInLearningNavigation = hostedInLearningNavigation
        self.initialTab = initialTab
        self.initialFreeSessionID = initialFreeSessionID
        self.onOpenConversation = onOpenConversation
        _selectedTab = State(initialValue: initialTab)
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var resolvedModelTuple: (target: ResolvedModelTarget, provider: ProviderConfig, spec: ModelSpec)? {
        CoachTutorClient.resolveTutorTarget(
            preferredID: store.profile.preferredTargetID,
            providers: providers
        )
    }

    private var allReadyTargets: [ResolvedModelTarget] {
        ProviderConfig.readyTargets(in: providers)
    }

    var body: some View {
        if journalOnly, let failure = store.loadFailure {
            recoveryView(failure).navigationTitle("学习日志")
        } else if journalOnly {
            ScrollView {
                CoachStudyJournalView(
                    providers: providers,
                    consent: consent,
                    showKPIHeader: false,
                    onExportedConversation: onOpenConversation,
                    onToast: showToast
                )
                .frame(maxWidth: 1120)
                .padding(DS.Spacing.lg)
                .frame(maxWidth: .infinity)
            }
            .background(DS.Surface.grouped)
            .navigationTitle("学习日志")
            .aiConsentSheet(consent)
            .onDisappear { speechCoach.stopSpeaking() }
        } else if embeddedInSplitWorkspace {
            coachBodyContent
        } else if hostedInLearningNavigation {
            standaloneCoachContent
        } else {
            NavigationStack { standaloneCoachContent }
        }
    }

    private var standaloneCoachContent: some View {
        coachBodyContent
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onClose {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成") {
                            speechCoach.stopSpeaking()
                            speechCoach.stopRecording()
                            onClose()
                        }
                        .tint(.primary)
                    }
                }

                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        FugueSealMark(character: "語", size: 22, theme: theme)
                        Text("语习私教")
                            .font(.system(.headline, design: .serif).weight(.bold))
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    toolbarModelMenu
                }
            }
    }

    private func recoveryView(_ failure: Error) -> some View {
        EnglishCoachRecoveryView(store: store, failure: failure)
    }

    private var coachBodyContent: some View {
        coachMainLayout
            .background(DS.Surface.grouped.ignoresSafeArea())
            .overlay(alignment: .bottom) {
                if let toastMessage {
                    Text(toastMessage)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.solidForeground)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(theme.solidFill, in: Capsule())
                        .shadow(color: Color.black.opacity(0.18), radius: 10, x: 0, y: 4)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .aiConsentSheet(consent)
            .confirmationDialog("归档本课", isPresented: Binding(
                get: { archiveOptionsLesson != nil }, set: { if !$0 { archiveOptionsLesson = nil } }
            ), presenting: archiveOptionsLesson) { lesson in
                Button("生成 AI 总结并归档") { requestJournalSummary(for: lesson) }
                Button("仅保存到学习日志") {
                    guard store.activeLesson?.id == lesson.id else { return }
                    archiveLesson(summary: lesson.journalSummary, updatedNotes: nil)
                }
                Button("取消", role: .cancel) {}
            }
            .sheet(isPresented: $showQuickKeySetup) {
                QuickKeySetupSheet()
            }
            .sheet(item: $activeStudioTarget) { target in
                CoachRoleplayStudioView(target: target, providers: providers) {
                    DS.Motion.withAccessibleAnimation(.snappy) {
                        selectedTab = .journal
                    }
                    showToast(String(localized: "本次实战已归档至学习日志"))
                }
            }
            .sheet(isPresented: $showProfileEditor) {
                learnerProfileEditorSheet
            }
            .sheet(isPresented: $showTutorNotesEditor) {
                tutorNotesEditorSheet
            }
            .alert("指定今日想练的场景", isPresented: $showCustomTopicAlert) {
                TextField("例如：向外国同事解释线上 Bug 原因、机场改签航班…", text: $customTopicDraft)
                Button("取消", role: .cancel) { customTopicDraft = "" }
                Button("立即备课") {
                    let directive = customTopicDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    customTopicDraft = ""
                    generateTodayLesson(customDirective: directive.isEmpty ? nil : directive)
                }
            } message: {
                Text("AI 外教会结合你的学情记忆，围绕该主题定制表达与跟读句。")
            }
            .alert("手动添加跟读练习词", isPresented: $showAddWeakWordAlert) {
                TextField("输入英文单词，如 schedule / rural", text: $newWeakWordDraft)
                    .textInputAutocapitalization(.never)
                Button("取消", role: .cancel) { newWeakWordDraft = "" }
                Button("添加") {
                    let word = newWeakWordDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    newWeakWordDraft = ""
                    if !word.isEmpty {
                        store.recordWeakWord(word)
                        store.save()
                    }
                }
            }
            .alert(
                "私教提示",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                if resolvedModelTuple == nil {
                    Button("秒配模型 Key") {
                        errorMessage = nil
                        showQuickKeySetup = true
                    }
                }
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear {
                onboardingDraft = store.profile
                store.absorbLegacyVoicePracticeIfNeeded(in: modelContext)
                if let resumeID = initialFreeSessionID, let existing = store.freeSession(id: resumeID) {
                    selectedTab = .freePractice
                    activeStudioTarget = .freePractice(sessionID: existing.id, initialMode: existing.lastMode)
                }
            }
            .onDisappear {
                speechCoach.stopSpeaking()
                speechCoach.stopRecording()
            }
    }

    @ViewBuilder
    private var coachMainLayout: some View {
        if let failure = store.loadFailure {
            recoveryView(failure)
        } else if !store.hasCompletedOnboarding && selectedTab == .today && initialFreeSessionID == nil {
            onboardingScrollContent
        } else {
            VStack(spacing: 0) {
                coachStorageWarningBanner
                coachTabHeaderBar
                Divider().overlay(DS.Surface.hairline)
                ScrollView {
                    coachTabContent
                        .frame(maxWidth: 1120)
                        .padding(DS.Spacing.lg)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    @ViewBuilder
    private var coachStorageWarningBanner: some View {
        if let storageErr = store.storageError, !storageErr.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(DS.StatusText.warning)
                Text("进度保存失败：\(storageErr)")
                    .font(.caption)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Button("重试保存") { store.save() }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.xs)
            .background(DS.StatusText.warning.opacity(0.14))
        }
    }

    private var coachTabHeaderBar: some View {
        HStack(spacing: DS.Spacing.sm) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    Picker("语习栏目", selection: $selectedTab) {
                        ForEach(CoachTab.allCases) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    .pickerStyle(.menu)
                } else {
                    Picker("语习栏目", selection: $selectedTab) {
                        ForEach(CoachTab.allCases) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: horizontalSizeClass == .regular ? 520 : nil)
                }
            }

            if horizontalSizeClass == .regular {
                Spacer(minLength: DS.Spacing.sm)
            }

            if embeddedInSplitWorkspace {
                toolbarModelMenu
            }
        }
        .frame(maxWidth: 1120)
        .padding(.horizontal, DS.Spacing.lg)
        .padding(.vertical, DS.Spacing.sm)
        .frame(maxWidth: .infinity)
        .background(DS.Surface.drawer)
    }

    @ViewBuilder
    private var coachTabContent: some View {
        switch selectedTab {
        case .today:
            EnglishTodayLessonView(
                providers: providers,
                consent: consent,
                isGeneratingLesson: isGeneratingLesson,
                coachingDrillID: coachingDrillID,
                isArchivingLesson: isArchivingLesson,
                hasReadyModel: resolvedModelTuple != nil,
                onGenerateLesson: { generateTodayLesson(customDirective: $0) },
                onLoadSample: { loadSampleLesson() },
                onResumeLesson: { lesson in
                    do { try store.setActiveLesson(lesson) }
                    catch { errorMessage = error.localizedDescription }
                },
                onShowCustomTopic: { showCustomTopicAlert = true },
                onShowQuickKeySetup: { showQuickKeySetup = true },
                onEvaluateDrill: { id, summary in
                    store.recordShadowingEvaluation(drillID: id, evaluation: summary)
                },
                onRequestDrillCoach: { requestShadowingCoach(for: $0) },
                onOpenStudio: { mode in
                    activeStudioTarget = .dailyEnglishLesson(initialMode: mode)
                },
                onArchiveLesson: { archiveCurrentLessonDirectly($0) },
                onToast: showToast
            )

        case .freePractice:
            FreeLanguagePracticeView(providers: providers) { sessionID, mode in
                activeStudioTarget = .freePractice(sessionID: sessionID, initialMode: mode)
            }

        case .memory:
            CoachReviewAndMemoryView(
                providers: providers,
                consent: consent,
                onEditProfile: {
                    onboardingDraft = store.profile
                    showProfileEditor = true
                },
                onEditTutorNotes: {
                    tutorNotesDraft = store.memory.tutorNotes
                    showTutorNotesEditor = true
                },
                onAddWeakWord: { showAddWeakWordAlert = true }
            )

        case .journal:
            CoachStudyJournalView(
                providers: providers,
                consent: consent,
                showKPIHeader: true,
                onStartTodayLesson: { selectedTab = .today },
                onExportedConversation: { chat in
                    onOpenConversation?(chat)
                    onClose?()
                },
                onToast: showToast
            )
        }
    }

    // MARK: - Toolbar Model & Profile Menu

    @ViewBuilder
    private var toolbarModelMenu: some View {
        Menu {
            if allReadyTargets.isEmpty {
                Button {
                    showQuickKeySetup = true
                } label: {
                    Label("剪贴板秒配模型 Key", systemImage: "bolt.fill")
                }
            } else {
                Section("私教驱动模型") {
                    Button {
                        store.profile.preferredTargetID = nil
                    } label: {
                        HStack {
                            Text("跟随全局默认模型")
                            if store.profile.preferredTargetID == nil {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    ForEach(allReadyTargets, id: \.id) { target in
                        Button {
                            store.profile.preferredTargetID = target.id
                        } label: {
                            HStack {
                                Text("\(target.modelDisplayName) · \(target.providerName)")
                                if store.profile.preferredTargetID == target.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }

            Divider()

            Button {
                onboardingDraft = store.profile
                showProfileEditor = true
            } label: {
                Label("调整水平、口音与目标", systemImage: "slider.horizontal.3")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: resolvedModelTuple == nil ? "bolt.trianglebadge.exclamationmark" : "cpu")
                    .font(.caption.weight(.semibold))
                Text(resolvedModelTuple?.target.modelDisplayName ?? String(localized: "配模型"))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(resolvedModelTuple == nil ? theme.readableText : .primary)
            .padding(.horizontal, 10)
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("选择外教模型与偏好")
    }

    // MARK: - First-Launch Onboarding & Profile Form

    private var profileOptionsLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize || differentiateWithoutColor
            ? AnyLayout(VStackLayout(spacing: DS.Spacing.xs))
            : AnyLayout(HStackLayout(spacing: DS.Spacing.xs))
    }

    private var onboardingScrollContent: some View {
        EnglishCoachOnboardingView(
            onboardingDraft: $onboardingDraft, preferences: preferences, store: store,
            profileOptionsLayout: profileOptionsLayout, hasModel: resolvedModelTuple != nil,
            startLesson: {
                if resolvedModelTuple != nil {
                    generateTodayLesson()
                } else if loadSampleLesson() {
                    showToast(String(localized: "已为你加载首节互动体验微课"))
                }
            },
            startSample: { loadSampleLesson() },
            startPractice: { selectedTab = .freePractice }
        )
    }

    private var learnerProfileEditorSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                    EnglishLearnerProfileFields(draft: $onboardingDraft, preferences: preferences, profileOptionsLayout: profileOptionsLayout)
                }
                .padding(DS.Spacing.lg)
            }
            .background(DS.Surface.grouped)
            .navigationTitle("学习目标与口音偏好")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showProfileEditor = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.completeOnboarding(with: onboardingDraft)
                        showProfileEditor = false
                        showToast(String(localized: "学情偏好已更新"))
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private var tutorNotesEditorSheet: some View {
        NavigationStack {
            Form {
                Section("外教备课长期参考备注") {
                    TextField(
                        "例如：请多安排产品设计评审话题，重点纠正我的冠词 a/the 与过去完成时…",
                        text: $tutorNotesDraft,
                        axis: .vertical
                    )
                    .lineLimit(4...10)
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("编辑学情画像")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showTutorNotesEditor = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.updateTutorNotes(tutorNotesDraft)
                        showTutorNotesEditor = false
                        showToast(String(localized: "学情画像备注已保存"))
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    // MARK: - LLM Actions

    @discardableResult
    private func loadSampleLesson() -> Bool {
        let loaded = store.loadSampleStarterLesson()
        if !loaded { errorMessage = store.storageError }
        return loaded
    }

    private func performConsentedTutorTask(
        setBusy: @escaping @MainActor (Bool) -> Void,
        work: @escaping @MainActor ((target: ResolvedModelTarget, provider: ProviderConfig, spec: ModelSpec)) async throws -> Void
    ) {
        guard let resolved = resolvedModelTuple else {
            errorMessage = CoachTutorError.noReadyModel.localizedDescription
            return
        }
        let recipient = AppCompliance.recipient(
            provider: resolved.provider.name,
            model: resolved.target.modelDisplayName,
            baseURL: resolved.provider.baseURL
        )
        let validate = resolved.provider.transmissionCheck(for: resolved.target.modelID)
        consent.perform(recipients: [recipient], search: false, tools: false, isCurrent: { (try? validate()) != nil }) {
            setBusy(true)
            Task { @MainActor in
                defer { setBusy(false) }
                do {
                    try validate()
                    try await work(resolved)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func generateTodayLesson(customDirective: String? = nil) {
        performConsentedTutorTask(setBusy: { isGeneratingLesson = $0 }) { resolved in
            let lesson = try await CoachTutorClient.generateDailyLesson(
                profile: store.profile,
                memory: store.memory,
                dayNumber: store.nextDayNumber,
                recentTopics: store.recentTopicTitles,
                recentPractice: store.nextLessonPracticeContext,
                customDirective: customDirective,
                target: resolved.target,
                provider: resolved.provider,
                spec: resolved.spec,
                context: modelContext
            )
            try store.setActiveLesson(lesson)
            preferences.triggerLightHaptic()
        }
    }

    private func requestShadowingCoach(for drill: EnglishShadowingDrill) {
        let spoken = drill.lastSpokenTranscript ?? ""
        let missed = (drill.lastEvaluationTokens ?? []).filter { $0.state == .missed }.map(\.expectedWord)
        let fuzzy = (drill.lastEvaluationTokens ?? []).filter { $0.state == .fuzzy }.map(\.expectedWord)
        performConsentedTutorTask(setBusy: { coachingDrillID = $0 ? drill.id : nil }) { resolved in
            let coaching = try await CoachTutorClient.coachShadowingAttempt(
                drill: drill,
                spokenTranscript: spoken,
                missedWords: missed,
                fuzzyWords: fuzzy,
                accent: store.profile.accent,
                target: resolved.target,
                provider: resolved.provider,
                spec: resolved.spec,
                context: modelContext
            )
            store.setShadowingCoachFeedback(drillID: drill.id, feedback: coaching)
        }
    }

    private func archiveCurrentLessonDirectly(_ lesson: EnglishDailyLesson) {
        guard (lesson.completedDrillCount > 0 || lesson.learnerTurnCount > 0),
              resolvedModelTuple != nil else {
            archiveLesson(summary: lesson.journalSummary, updatedNotes: nil)
            return
        }
        archiveOptionsLesson = lesson
    }

    private func requestJournalSummary(for lesson: EnglishDailyLesson) {
        guard let destination = CoachReviewDestination(resolving: { resolvedModelTuple }) else {
            errorMessage = CoachTutorError.noReadyModel.localizedDescription
            return
        }
        let entry = destination.entry(.lessonJournal)
        consent.perform(recipients: [destination.recipient], automaticRecipients: [entry.disclosure],
                        automaticScopes: [entry.scope], isCurrent: {
            store.activeLesson?.id == lesson.id && destination.isCurrent
        }) {
            isArchivingLesson = true
            Task { @MainActor in
                defer { isArchivingLesson = false }
                guard let currentLesson = store.activeLesson, currentLesson.id == lesson.id else { return }
                let noteVersion = store.memory.tutorNotesUpdatedAt
                do {
                    let result = try await CoachTutorClient.summarizeLessonForJournal(
                        lesson: currentLesson, profile: store.profile, memory: store.memory,
                        destination: destination, context: modelContext
                    )
                    guard !Task.isCancelled, store.activeLesson?.id == lesson.id else { return }
                    let updatedNotes = noteVersion == store.memory.tutorNotesUpdatedAt ? result.updatedTutorNotes : nil
                    archiveLesson(summary: result.tutorSummary, updatedNotes: updatedNotes)
                } catch is CancellationError {
                } catch {
                    errorMessage = String(localized: "生成 AI 日志总结失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func archiveLesson(summary: String, updatedNotes: String?) {
        do {
            try store.finalizeLessonToJournal(tutorSummary: summary, updatedTutorNotes: updatedNotes)
            DS.Motion.withAccessibleAnimation(.snappy) { selectedTab = .journal }
            showToast(String(localized: "已归档至学习日志"))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func showToast(_ text: String) {
        DS.Motion.withAccessibleAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            toastMessage = text
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            if toastMessage == text {
                DS.Motion.withAccessibleAnimation(.easeOut(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }
}
