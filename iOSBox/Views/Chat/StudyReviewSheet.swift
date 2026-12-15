import SwiftData
import SwiftUI

extension StudyCheckpoint.Status {
    var label: String {
        switch self {
        case .active: String(localized: "进行中")
        case .paused: String(localized: "已暂停")
        case .completed: String(localized: "已完成")
        case .archived: String(localized: "已归档")
        }
    }

    var action: String {
        switch self {
        case .active: String(localized: "恢复学习")
        case .paused: String(localized: "暂停学习")
        case .completed: String(localized: "标记为已完成")
        case .archived: String(localized: "归档目标")
        }
    }

    var icon: String {
        switch self {
        case .active: "play.circle"
        case .paused: "pause.circle"
        case .completed: "checkmark.circle"
        case .archived: "archivebox"
        }
    }
}

private extension StudyReview.Result {
    var label: String {
        switch self {
        case .independent: String(localized: "独立完成")
        case .withHint: String(localized: "需要提示")
        case .missed: String(localized: "答错了，明天再练")
        }
    }
}

/// Reviewing an earlier exercise must never replace the question or unsent answer in the main chat.
struct StudyReviewSheet: View {
    let chat: Conversation
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var undoRestore: (before: StudyCheckpoint, after: StudyCheckpoint)?

    var body: some View {
        NavigationStack {
            List {
                if !chat.isDeleted, let checkpoint = chat.assistanceSettings.studyCheckpoint {
                    Section {
                        Text(verbatim: checkpoint.goal).font(.headline)
                        if checkpoint.activity != .active {
                            Label(checkpoint.activity.label, systemImage: checkpoint.activity.icon)
                            Button("恢复学习") {
                                var next = checkpoint
                                next.status = .active
                                save(next, replacing: checkpoint)
                            }
                        } else {
                            Text("待复习 \(checkpoint.dueCount())").foregroundStyle(DS.Surface.inkSecondary)
                        }
                        if let undo = undoRestore, undo.after == checkpoint {
                            Button {
                                save(undo.before, replacing: checkpoint, recordUndo: false)
                                undoRestore = nil
                            } label: {
                                Label("撤销本次记录", systemImage: "arrow.uturn.backward")
                                    .frame(minHeight: DS.TouchTarget.minimum)
                            }
                        }
                    } footer: {
                        Text("先试着回答，再记录结果。独立完成后按 1、3、7、14、30 天复习，需要提示或答错时明天再练。")
                    }
                    Section("本次练习") {
                        let currentCard = checkpoint.currentExerciseReview()
                        card(currentCard, displayQuestion: checkpoint.exercise, recordKey: checkpoint.exerciseKey, checkpoint: checkpoint)
                    }
                    let currentKey = checkpoint.exerciseKey
                    let currentPrompt = checkpoint.exercise
                    let previous = checkpoint.orderedReviews.filter {
                        $0.mergeKey != currentKey && !($0.stableKey == nil && $0.question == currentPrompt)
                    }
                    if !previous.isEmpty {
                        Section("其他练习") {
                            ForEach(previous) { item in
                                card(item, displayQuestion: item.question, recordKey: item.stableKey, checkpoint: checkpoint)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("找不到学习目标", systemImage: "book.closed")
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("练习与复习")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .alert("学习目标", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(verbatim: error ?? "") }
        }
    }

    private func card(_ card: StudyReview, displayQuestion: String, recordKey: String?, checkpoint: StudyCheckpoint) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text(verbatim: displayQuestion).textSelection(.enabled)
            if !card.attempts.isEmpty {
                Text("独立完成 \(card.count(.independent)) 次 · 需要提示 \(card.count(.withHint)) 次 · 答错 \(card.count(.missed)) 次")
                    .font(.caption).foregroundStyle(DS.Surface.inkSecondary)
                if checkpoint.activity == .active {
                    if card.due <= .now {
                        Label("今天复习", systemImage: "clock").font(.subheadline)
                    } else {
                        Text("下次复习 \(card.due.formatted(date: .abbreviated, time: .omitted))")
                            .font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                    }
                }
            }
            if checkpoint.activity == .active {
                Menu {
                    ForEach(StudyReview.Result.allCases, id: \.self) { result in
                        Button(result.label) {
                            var next = checkpoint
                            next.record(result, for: displayQuestion, key: recordKey)
                            save(next, replacing: checkpoint, recordUndo: true)
                        }
                        .accessibilityIdentifier("study.grade.\(result.rawValue)")
                    }
                } label: {
                    Label("记录本次结果", systemImage: "checklist")
                        .frame(minHeight: DS.TouchTarget.minimum)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("study.grade")
            }
        }.padding(.vertical, DS.Spacing.xs)
    }

    private func save(_ entry: StudyCheckpoint, replacing checkpoint: StudyCheckpoint, recordUndo: Bool = false) {
        do {
            try entry.save(to: chat, replacing: checkpoint, in: context)
            if recordUndo, let saved = chat.assistanceSettings.studyCheckpoint {
                undoRestore = (before: checkpoint, after: saved)
            }
        } catch { self.error = error.localizedDescription }
    }
}
