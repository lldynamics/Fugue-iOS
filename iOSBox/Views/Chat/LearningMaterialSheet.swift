import SwiftData
import SwiftUI
import FuguePersistence

/// Only user-selected text crosses this boundary. The label identifies the source in the preview,
/// and is never added to a model request, a study checkpoint or an English review card.
struct LearningMaterial: Identifiable {
    let id = UUID()
    let text: String
    let sourceTitle: String
    let wasTruncated: Bool
    let origin: QuoteOrigin?

    init(text: String, sourceTitle: String, origin: QuoteOrigin? = nil) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = String(clean.prefix(StudyCheckpoint.maximumFieldLength))
        self.sourceTitle = sourceTitle
        wasTruncated = !clean.dropFirst(StudyCheckpoint.maximumFieldLength).isEmpty
        self.origin = origin
    }

    static func studyPlan(for text: String) -> StudyCheckpoint {
        let excerpt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let topic = String(excerpt.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(32))
        return StudyCheckpoint(
            goal: String(localized: "解释「\(topic)」"),
            nextQuestion: String(localized: "试着合上原文，用自己的话概括核心观点，再举一个例子。"),
            material: excerpt
        )
    }

    enum EnglishTask {
        case explain, rephrase

        var question: String {
            switch self {
            case .explain: String(localized: "请讲解这句英文的含义、句型和适用场景，再举一个新例子。")
            case .rephrase: String(localized: "请保留原意，把这句英文改写为日常口语和正式书面语各一种，并说明语气差别。")
            }
        }
    }

    @MainActor
    func makeDraft(_ task: EnglishTask, editedText: String, in context: ModelContext,
                   store: ChatDraftStore = .shared) throws -> Conversation {
        let sentence = editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sentence.isEmpty, sentence.count <= CoachRuntime.materialLimit else { throw CocoaError(.coderInvalidValue) }
        guard PersistenceController.canCommitUserData(in: context) else { throw CocoaError(.fileWriteNoPermission) }
        let chat = Conversation()
        chat.assistanceSettings.usePersonalMemory = false
        chat.assistanceSettings.scopedMemoryIDs = []
        do {
            try store.save(ChatDraft(text: task.question, quotedText: sentence,
                                     quoteOrigin: sentence == text ? origin : nil), for: chat.id)
            try context.transaction { context.insert(chat); try context.save() }
        } catch {
            try? store.remove(chat.id)
            throw error
        }
        CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
        return chat
    }
}

struct LearningMaterialButton: View {
    let text: String
    let sourceTitle: String
    var origin: QuoteOrigin? = nil
    @State private var material: LearningMaterial?

    var body: some View {
        Button {
            material = LearningMaterial(text: text, sourceTitle: sourceTitle, origin: origin)
        } label: {
            Label("用这段练习", systemImage: "book.pages")
                .frame(minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(text.isEmpty)
        .accessibilityIdentifier("study.material.open")
        .sheet(item: $material) { LearningMaterialSheet(material: $0) }
    }
}

struct LearningMaterialSheet: View {
    let material: LearningMaterial
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @State private var preferences = AppPreferences.shared
    @State private var coach = CoachRuntime.shared
    @State private var text: String
    @State private var scene = String(localized: "和同事聊起最近的工作")
    @State private var goalDraft: Conversation?
    @State private var shadowing: EnglishShadowingDrill?
    @State private var studio: CoachStudioTarget?
    @State private var createdGoal: Conversation?
    @State private var addedToReview = false
    @State private var error: String?

    init(material: LearningMaterial) {
        self.material = material
        _text = State(initialValue: material.text)
    }

    private var cleaned: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var englishAvailable: Bool { !cleaned.isEmpty && cleaned.count <= CoachRuntime.materialLimit }
    private var validScene: Bool {
        let trimmed = scene.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 240
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if !material.sourceTitle.isEmpty {
                        Text(verbatim: material.sourceTitle).font(.caption).foregroundStyle(DS.Surface.inkSecondary).lineLimit(2)
                    }
                    TextField("练习材料", text: $text, axis: .vertical)
                        .lineLimit(2...7)
                        .accessibilityIdentifier("study.material.text")
                } footer: {
                    if material.wasTruncated {
                        Text("已载入前 2,000 个字符，可编辑后练习。")
                    }
                    if cleaned.count > StudyCheckpoint.maximumFieldLength {
                        Text("每项最多可写 2,000 个字符。")
                    }
                }

                Section("学习目标") {
                    CollectActions(text: cleaned)
                    if let createdGoal, !createdGoal.isDeleted {
                        Label("已保存「\(createdGoal.title)」，可从首页的“继续学习”打开。", systemImage: "checkmark.circle")
                            .accessibilityIdentifier("study.material.saved")
                        Button("接着学") { open(createdGoal) }
                            .accessibilityIdentifier("study.material.resume")
                    } else {
                        Button {
                            let chat = preferences.newChat(providers: providers)
                            chat.assistanceSettings.usePersonalMemory = false
                            chat.assistanceSettings.scopedMemoryIDs = []
                            goalDraft = chat
                        } label: {
                            Label("新建目标并编辑练习题", systemImage: "square.and.pencil")
                        }
                        .accessibilityIdentifier("study.material.goal")
                        .disabled(cleaned.isEmpty || cleaned.count > StudyCheckpoint.maximumFieldLength)
                    }
                }

                Section {
                    if preferences.showsEnglishCoach {
                        englishActions
                    } else {
                        Button { preferences.moduleEnglishCoachEnabled = true } label: {
                            Label { Text("启用英语练习", tableName: "ContinueLearning") } icon: { Image(systemName: "waveform.and.mic") }
                        }
                        .accessibilityIdentifier("study.material.enableEnglish")
                    }
                } header: {
                    Text("实用英语", tableName: "ContinueLearning")
                } footer: {
                    if preferences.showsEnglishCoach {
                        Text("选一句不超过 200 个字符的英文。加入复习后，之后的英语陪练可能使用这句话。")
                    }
                }
                if preferences.showsEnglishCoach && englishAvailable {
                    Section {
                        TextField("练习场景", text: $scene, axis: .vertical).lineLimit(1...3)
                        Button {
                            addToReview(startRoleplay: true)
                        } label: {
                            Label("加入复习并情景练习", systemImage: "person.2")
                        }
                        .accessibilityIdentifier("study.material.roleplay")
                        .disabled(!validScene || coach.loadFailure != nil)
                    } footer: {
                        if !validScene { Text("请填写不超过 240 个字符的场景。") }
                        Text("进入后先在本机准备练习。发送回答或开始通话时，模型会收到练习句和场景。")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("用这段练习")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .sheet(item: $goalDraft) { draft in
                StudyCheckpointEditor(chat: draft, original: nil, initial: LearningMaterial.studyPlan(for: cleaned)) { entry in
                    createdGoal = try entry.start(in: context) { draft }
                }
            }
            .sheet(item: $shadowing) { drill in
                MaterialShadowingSheet(drill: drill, accent: coach.profile.accent)
            }
            .sheet(item: $studio) { target in
                CoachRoleplayStudioView(target: target, providers: providers) {}
            }
            .onChange(of: text) {
                addedToReview = false
                createdGoal = nil
            }
            .alert("操作提示", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(verbatim: error ?? "") }
        }
    }

    @ViewBuilder
    private var englishActions: some View {
        Button {
            shadowing = EnglishShadowingDrill(sentence: cleaned, translationZh: "", focusTip: "")
        } label: {
            Label("跟读这句话", systemImage: "waveform.and.mic")
        }
        .disabled(!englishAvailable)
        .accessibilityIdentifier("study.material.shadow")
        Menu {
            Button("讲解这句话") { openDraft(.explain) }
            Button("改写得更地道") { openDraft(.rephrase) }
        } label: {
            Label("新建讲解或改写草稿", systemImage: "text.bubble")
        }
        .disabled(!englishAvailable)
        .accessibilityIdentifier("study.material.englishDraft")
        if let failure = coach.loadFailure {
            Text(verbatim: failure.localizedDescription).foregroundStyle(DS.StatusText.error)
            Button("重试") { coach.reload() }
        } else if addedToReview {
            Label("已加入英语复习", systemImage: "checkmark.circle")
                .accessibilityIdentifier("study.material.reviewed")
        } else {
            Button {
                addToReview(startRoleplay: false)
            } label: {
                Label("加入英语复习", systemImage: "rectangle.stack.badge.plus")
            }
            .disabled(!englishAvailable)
            .accessibilityIdentifier("study.material.review")
        }
    }

    private func openDraft(_ task: LearningMaterial.EnglishTask) {
        do {
            open(try material.makeDraft(task, editedText: cleaned, in: context))
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func open(_ chat: Conversation) {
        dismiss()
        SystemEntryRouter.shared.routeSpotlight(conversationID: chat.id, messageID: nil)
    }

    private func addToReview(startRoleplay: Bool) {
        do {
            let session = try coach.practiceEnglishMaterial(cleaned, scene: startRoleplay ? scene : nil)
            addedToReview = true
            if let session { studio = .freePractice(sessionID: session.id, initialMode: .turnBased) }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A standalone drill does not replace today's lesson or write unrelated words into its progress.
private struct MaterialShadowingSheet: View {
    @State var drill: EnglishShadowingDrill
    let accent: EnglishAccentPreference
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                EnglishShadowingSectionView(
                    drills: [drill], accent: accent, coachingDrillID: nil,
                    onEvaluateDrill: { id, evaluation in
                        guard id == drill.id else { return }
                        drill.bestScore = max(drill.bestScore ?? 0, evaluation.score)
                        drill.lastScore = evaluation.score
                        drill.lastSpokenTranscript = evaluation.spokenTranscript
                        drill.lastEvaluationTokens = evaluation.tokens
                        drill.lastAttemptAt = Date()
                    },
                    onRequestAICoach: nil
                )
                .padding()
            }
            .navigationTitle("跟读这句话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}
