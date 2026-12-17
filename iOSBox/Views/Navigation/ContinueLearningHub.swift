import SwiftData
import SwiftUI
import FuguePersistence

/// One entry point for learning. General goals stay in conversation storage; English keeps its own lessons and reviews.
struct ContinueLearningHub: View {
    private enum Page: Hashable {
        case english(UUID?)
    }

    @Environment(\.modelContext) private var modelContext
    @Query(filter: #Predicate<Conversation> { $0.modeRaw == "study" }, sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @State private var preferences = AppPreferences.shared
    @State private var coach = CoachRuntime.shared
    @State private var path: [Page]
    @State private var goalDraft: Conversation?
    @State private var savedGoalChat: Conversation?
    @State private var reviewing: Conversation?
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
                goals
                NavigationLink {
                    DailyReview()
                } label: { Label("今日复习与错题本", systemImage: "checklist") }
                .accessibilityIdentifier("study.daily")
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
            .sheet(item: $reviewing) { StudyReviewSheet(chat: $0) }
            .alert("学习目标", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) { Button("好", role: .cancel) {} } message: { Text(errorMessage ?? "") }
        }
    }

    @ViewBuilder
    private var goals: some View {
        let groups = Dictionary(grouping: conversations.filter { !$0.isDeleted }) { $0.assistanceSettings.studyCheckpoint?.activity }
        let active = groups[.active] ?? []
        Section("学习目标") {
            if active.isEmpty {
                Button {
                    if let onStudyGoal { onStudyGoal() }
                    else { goalDraft = preferences.newChat(providers: providers) }
                } label: {
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Label { Text("开始学习", tableName: "ContinueLearning") } icon: { Image(systemName: "book.pages") }
                        Text("设定一个学习目标").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("study.hub.goal")
            } else {
                ForEach(active) { chat in
                    goalRow(chat, primary: chat.id == active.first?.id)
                }
                Button {
                    goalDraft = preferences.newChat(providers: providers)
                } label: { Label("新建学习目标", systemImage: "plus") }
                .accessibilityIdentifier("study.hub.add")
            }
        }
        ForEach(StudyCheckpoint.Status.allCases.filter { $0 != .active }, id: \.self) { state in
            if let inactive = groups[state] {
                DisclosureGroup {
                    ForEach(inactive) { chat in goalRow(chat, primary: false) }
                } label: {
                    Label(state.label, systemImage: state.icon)
                    Spacer()
                    Text(verbatim: inactive.count.formatted()).foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("study.hub.\(state.rawValue)")
            }
        }
    }

    @ViewBuilder
    private func goalRow(_ chat: Conversation, primary: Bool) -> some View {
        if let checkpoint = chat.assistanceSettings.studyCheckpoint {
            let due = checkpoint.dueCount()
            HStack {
                Button { onOpenConversation(chat) } label: {
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Text(verbatim: checkpoint.goal).font(.headline).lineLimit(2)
                        if !checkpoint.stickingPoint.isEmpty {
                            Text("上次卡在「\(checkpoint.stickingPoint)」")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        if due > 0 {
                            Label("待复习 \(due)", systemImage: "clock").font(.caption)
                        }
                        if ChatDraftStore.shared.draftDates[chat.id] != nil {
                            Label("待续草稿", systemImage: "pencil").font(.caption)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(primary ? "study.hub.goal" : "study.hub.goal.\(chat.id)")
                Menu {
                    Button { reviewing = chat } label: { Label("练习与复习", systemImage: "checklist") }
                    ForEach(StudyCheckpoint.Status.allCases.filter { $0 != checkpoint.activity }, id: \.self) { next in
                        Button {
                            var updated = checkpoint
                            updated.status = next
                            do { try updated.save(to: chat, replacing: checkpoint, in: modelContext) }
                            catch { errorMessage = error.localizedDescription }
                        } label: { Label(next.action, systemImage: next.icon) }
                        .accessibilityIdentifier("study.state.\(next.rawValue)")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("管理目标「\(checkpoint.goal)」")
                .accessibilityIdentifier("study.hub.manage.\(chat.id)")
            }
        }
    }
}
