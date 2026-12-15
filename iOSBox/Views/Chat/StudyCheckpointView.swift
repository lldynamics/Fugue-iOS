import SwiftData
import SwiftUI
import FuguePersistence

struct StudyHomeButton: View {
    private enum Destination {
        case goal
        case conversation(Conversation)
    }

    let conversation: Conversation?
    var onOpenConversation: ((Conversation) -> Void)? = nil
    let action: () -> Void
    @State private var opensHub = false
    @State private var pending: Destination?

    init(conversation: Conversation?, onOpenConversation: ((Conversation) -> Void)? = nil,
         action: @escaping () -> Void) {
        self.conversation = conversation
        self.onOpenConversation = onOpenConversation
        self.action = action
    }

    private var englishProgress: String? {
        guard AppPreferences.shared.showsEnglishCoach else { return nil }
        let coach = CoachRuntime.shared
        if let lesson = coach.activeLesson, !lesson.isCompleted { return lesson.title }
        return coach.resumableFreeSession?.displayTitle
    }

    var hasProgress: Bool { conversation?.assistanceSettings.studyCheckpoint != nil || englishProgress != nil }

    var body: some View {
        Button { opensHub = true } label: {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: "book.pages").foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    if hasProgress {
                        Text("继续学习", tableName: "ContinueLearning").font(.headline)
                    } else {
                        Text("开始学习", tableName: "ContinueLearning").font(.subheadline.weight(.medium))
                    }
                    if let checkpoint = conversation?.assistanceSettings.studyCheckpoint, checkpoint.activity == .active {
                        Text(verbatim: checkpoint.goal).font(.subheadline).lineLimit(2)
                        if !checkpoint.stickingPoint.isEmpty {
                            Text("上次卡在「\(checkpoint.stickingPoint)」").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        if checkpoint.dueCount() > 0 {
                            Text("待复习 \(checkpoint.dueCount())").font(.caption).foregroundStyle(.tint)
                        }
                    } else if let englishProgress {
                        Text(verbatim: englishProgress).font(.subheadline).lineLimit(2)
                    } else if let checkpoint = conversation?.assistanceSettings.studyCheckpoint {
                        Text(verbatim: checkpoint.activity.label + " · " + checkpoint.goal)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    } else {
                        Text("设定一个学习目标").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("study.home")
        .sheet(isPresented: $opensHub, onDismiss: openPendingDestination) {
            ContinueLearningHub(onClose: { opensHub = false }, onStudyGoal: {
                pending = .goal
                opensHub = false
            }, onOpenConversation: { chat in
                pending = .conversation(chat)
                opensHub = false
            })
            .presentationSizing(.page)
        }
    }

    private func openPendingDestination() {
        let destination = pending
        pending = nil
        switch destination {
        case .goal: action()
        case .conversation(let chat): onOpenConversation?(chat)
        case nil: break
        }
    }
}

struct StudyCheckpointEditor: View {
    private enum Field: Hashable { case goal, material, stickingPoint, nextQuestion }

    @FocusState private var activeField: Field?
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @State private var entry: StudyCheckpoint
    @State private var error: String?
    @State private var consent = AIConsentGate()
    @State private var questionRequest: QuestionRequest?
    @State private var suggestion: String?
    let chat: Conversation
    let original: StudyCheckpoint?
    let lastAttempt: String?
    let save: (StudyCheckpoint) throws -> Void

    private struct QuestionRequest: Identifiable {
        let id = UUID()
        let source: StudyQuestionGenerator
        let input: StudyCheckpoint
    }

    init(chat: Conversation, original: StudyCheckpoint?, lastAttempt: String? = nil, initial: StudyCheckpoint? = nil,
         save: @escaping (StudyCheckpoint) throws -> Void) {
        _entry = State(initialValue: original ?? initial ?? StudyCheckpoint())
        self.chat = chat
        self.original = original
        self.lastAttempt = lastAttempt
        self.save = save
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("学习目标") {
                    TextField("你想独立做到什么？", text: $entry.goal, axis: .vertical)
                        .focused($activeField, equals: .goal)
                        .accessibilityIdentifier("study.goal")
                }
                if entry.material != nil {
                    Section {
                        TextField("练习材料", text: Binding(
                            get: { entry.material ?? "" }, set: { entry.material = $0 }
                        ), axis: .vertical)
                        .lineLimit(2...5)
                        .focused($activeField, equals: .material)
                        .accessibilityIdentifier("study.material")
                    } footer: {
                        Text("出题和练习对话会用到这段材料。清空即可移除。")
                    }
                }
                Section("上次卡住的地方") {
                    TextField("哪一步还需要提示？", text: $entry.stickingPoint, axis: .vertical)
                        .focused($activeField, equals: .stickingPoint)
                        .accessibilityIdentifier("study.stickingPoint")
                    if let lastAttempt, !lastAttempt.isEmpty {
                        Button("用我刚才的回答填写", action: { entry.stickingPoint = lastAttempt })
                            .accessibilityIdentifier("study.useAttempt")
                    }
                }
                Section("下次练习（可选）") {
                    TextField("留一道下次想练的题", text: $entry.nextQuestion, axis: .vertical)
                        .focused($activeField, equals: .nextQuestion)
                        .accessibilityIdentifier("study.nextQuestion")
                    if questionRequest != nil {
                        ProgressView("正在出题…")
                    } else {
                        Button(suggestion == nil ? String(localized: "帮我出一道题") : String(localized: "换一道题"),
                               action: requestQuestion)
                            .disabled(entry.normalized.goal.isEmpty || entry.isTooLong)
                            .accessibilityIdentifier("study.generateQuestion")
                    }
                    if let suggestion {
                        Text(verbatim: suggestion)
                            .accessibilityIdentifier("study.suggestion")
                        Button("用这道题") {
                            entry.nextQuestion = suggestion
                            self.suggestion = nil
                        }
                        .accessibilityIdentifier("study.useSuggestion")
                    }
                }
                if entry.isTooLong { Text("每项最多可写 2,000 个字符。").foregroundStyle(.secondary) }
                if let error { Text(verbatim: error).foregroundStyle(DS.StatusText.error) }
            }
            .navigationTitle(original == nil ? String(localized: "接着学") : String(localized: "学习进度"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if activeField != nil {
                        Button("完成", systemImage: "keyboard.chevron.compact.down") { activeField = nil }
                            .labelStyle(.iconOnly)
                            .accessibilityIdentifier("study.finishEditing")
                    }
                }
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(original == nil ? String(localized: "开始练习") : String(localized: "保存")) {
                        do { try save(entry); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                    .disabled(entry.normalized.goal.isEmpty || entry.isTooLong)
                    .accessibilityIdentifier("study.save")
                }
            }
        }
        .aiConsentSheet(consent)
        .task(id: questionRequest?.id) { [questionRequest] in
            if let questionRequest { await generateQuestion(questionRequest) }
        }
        .onChange(of: entry) {
            questionRequest = nil
            suggestion = nil
            error = nil
        }
    }

    private func requestQuestion() {
        // Free the space below the last field for the question preview or the setup hint.
        activeField = nil
        guard let source = StudyQuestionGenerator.available(for: chat, providers: providers) else {
            error = String(localized: "请先在对话中选择可用模型，也可以自己填写练习题。")
            return
        }
        let current = entry.normalized
        var input = current
        if let suggestion { input.nextQuestion = suggestion }
        let request = QuestionRequest(source: source, input: input)
        error = nil
        if case .chatModel(let model) = source {
            consent.perform(recipients: [model.recipient], isCurrent: {
                !chat.isDeleted && chat.assistanceSettings.studyCheckpoint == original && entry.normalized == current &&
                chat.primaryTarget?.providerID == model.provider.id && chat.primaryTarget?.modelID == model.spec.id &&
                (try? model.recipientCheck()) != nil
            }) { questionRequest = request }
        } else {
            questionRequest = request
        }
    }

    private func generateQuestion(_ request: QuestionRequest) async {
        guard !Task.isCancelled, questionRequest?.id == request.id else { return }
        defer { if questionRequest?.id == request.id { questionRequest = nil } }
        do {
            let question = try await request.source.question(for: request.input, conversationID: chat.id)
            guard !Task.isCancelled, questionRequest?.id == request.id else { return }
            suggestion = question
        } catch {
            if !Task.isCancelled, questionRequest?.id == request.id { self.error = error.localizedDescription }
        }
    }
}

struct StudyPracticeHeader: View {
    @Environment(\.modelContext) private var context
    @State private var editing: StudyCheckpoint?
    @State private var reviewing = false
    @ScaledMetric(relativeTo: .callout) private var questionHeight: CGFloat = 84
    let chat: Conversation
    let checkpoint: StudyCheckpoint
    let lastAttempt: () -> String?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
            HStack(spacing: DS.Spacing.sm) {
                Button { reviewing = true } label: {
                    if checkpoint.activity != .active {
                        Label("恢复学习", systemImage: "play.circle")
                    } else if checkpoint.dueCount() > 0 {
                        Label("待复习 \(checkpoint.dueCount())", systemImage: "clock")
                    } else {
                        Label("练习与复习", systemImage: "checklist")
                    }
                }
                .font(.subheadline)
                .frame(minHeight: DS.TouchTarget.minimum)
                .accessibilityIdentifier("study.review")
                Spacer()
                Button { editing = checkpoint } label: {
                    Label("记录卡点", systemImage: "pencil").font(.subheadline)
                        .frame(minHeight: DS.TouchTarget.minimum)
                }
                .accessibilityIdentifier("study.edit")
            }
            ViewThatFits(in: .vertical) {
                exerciseText.fixedSize(horizontal: false, vertical: true)
                ScrollView { exerciseText }.scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxHeight: questionHeight, alignment: .topLeading)
        }
        .padding(.horizontal, DS.Spacing.lg)
        .padding(.bottom, DS.Spacing.sm)
        .sheet(item: $editing) { original in
            StudyCheckpointEditor(chat: chat, original: original, lastAttempt: lastAttempt()) { updated in
                try updated.save(to: chat, replacing: original, in: context)
            }
        }
        .sheet(isPresented: $reviewing) {
            StudyReviewSheet(chat: chat)
        }
    }

    private var exerciseText: some View {
        Text(verbatim: checkpoint.activity == .active ? checkpoint.exercise : checkpoint.activity.label + " · " + checkpoint.goal)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("study.exercise")
    }
}

#Preview {
    let example: Conversation = {
        let chat = Conversation()
        chat.assistanceSettings.studyCheckpoint = .init(goal: "解释机会成本", stickingPoint: "比较两个方案")
        return chat
    }()
    VStack {
        StudyHomeButton(conversation: nil) {}
        Divider()
        StudyHomeButton(conversation: example) {}
    }
    .padding()
}
