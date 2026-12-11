import SwiftData
import SwiftUI

/// One entry point for learning. General goals stay in conversation storage; English keeps its own lessons and reviews.
struct ContinueLearningHub: View {
    private enum Page: Hashable {
        case english(UUID?)
    }

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @State private var preferences = AppPreferences.shared
    @State private var coach = CoachRuntime.shared
    @State private var path: [Page]
    @State private var goalDraft: Conversation?
    @State private var savedGoalChat: Conversation?
    @State private var errorMessage: String?

    let onClose: () -> Void
    let onStudyGoal: (() -> Void)?
    let onOpenConversation: (Conversation) -> Void

    init(
        openEnglish: Bool = false, sessionID: UUID? = nil,
        onClose: @escaping () -> Void,
        onStudyGoal: (() -> Void)? = nil,
        onOpenConversation: @escaping (Conversation) -> Void
    ) {
        self.onClose = onClose
        self.onStudyGoal = onStudyGoal
        self.onOpenConversation = onOpenConversation
        _path = State(initialValue: openEnglish ? [.english(sessionID)] : [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section("学习目标") {
                    Button(action: openGoal) {
                        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                            Label {
                                Text("接着学")
                            } icon: { Image(systemName: "book.pages") }
                            if let checkpoint {
                                Text(verbatim: checkpoint.goal).font(.subheadline)
                                if !checkpoint.stickingPoint.isEmpty {
                                    Text("上次卡在「\(checkpoint.stickingPoint)」")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            } else {
                                Text("设定一个学习目标").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("study.hub.goal")
                }

                Section {
                    if preferences.showsEnglishCoach {
                        NavigationLink(value: Page.english(nil)) {
                            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                                Label("今日英语", systemImage: "waveform.and.mic")
                                if let lesson = coach.activeLesson, !lesson.isCompleted {
                                    Text(verbatim: lesson.title).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityIdentifier("study.hub.english")
                        if let paused = coach.resumableFreeSession {
                            NavigationLink(value: Page.english(paused.id)) {
                                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                                    Label("继续上次练习", systemImage: "play.circle")
                                    Text(verbatim: paused.displayTitle).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("study.hub.resumeEnglish")
                        }
                    } else {
                        Button {
                            preferences.moduleEnglishCoachEnabled = true
                            path.append(.english(nil))
                        } label: {
                            Label {
                                Text("启用英语练习", tableName: "ContinueLearning")
                            } icon: { Image(systemName: "waveform.and.mic") }
                        }
                        .accessibilityIdentifier("study.hub.enableEnglish")
                        DisabledCoachJournalLink()
                    }
                } header: {
                    Text("实用英语", tableName: "ContinueLearning")
                }
            }
            .navigationTitle(Text("继续学习", tableName: "ContinueLearning"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成", action: onClose) }
            }
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .english(let sessionID):
                    EnglishCoachHubView(
                        onClose: onClose, hostedInLearningNavigation: true,
                        initialTab: sessionID == nil ? .today : .freePractice,
                        initialFreeSessionID: sessionID, onOpenConversation: onOpenConversation
                    )
                }
            }
            .sheet(item: $goalDraft, onDismiss: {
                if let created = savedGoalChat {
                    savedGoalChat = nil
                    onOpenConversation(created)
                }
            }) { draft in
                StudyCheckpointEditor(chat: draft, original: nil) { entry in
                    savedGoalChat = try entry.start(in: modelContext) { draft }
                }
            }
            .alert("学习目标", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) { Button("好", role: .cancel) {} } message: { Text(errorMessage ?? "") }
        }
    }

    private var checkpoint: StudyCheckpoint? {
        conversations.first { $0.modeRaw == "study" && !$0.isDeleted }?.assistanceSettings.studyCheckpoint
    }

    private func openGoal() {
        if let onStudyGoal { onStudyGoal(); return }
        do {
            if let saved = try StudyCheckpoint.active(in: modelContext) {
                onOpenConversation(saved)
            } else {
                goalDraft = preferences.newChat(providers: providers)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
