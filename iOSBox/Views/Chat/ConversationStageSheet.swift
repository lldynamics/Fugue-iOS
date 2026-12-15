import SwiftData
import SwiftUI
import FugueCore
import FuguePersistence

struct ConversationStageSheet: View {
    let conversation: Conversation
    let markedID: UUID?
    let selection: String?
    let onJump: (UUID) -> Void
    let onOpen: (Conversation) -> Void

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var providers: [ProviderConfig]
    @State private var history: [ConversationStage] = []
    @State private var topicIDs: [UUID] = []
    @State private var current: ConversationStage?
    @State private var snapshot: StageSnapshot?
    @State private var notes = ConversationStage.Notes()
    @State private var suggestion: ConversationStage.Notes?
    @State private var consent = AIConsentGate()
    @State private var task: Task<Void, Never>?
    @State private var error: String?
    @State private var confirmDiscard = false
    @State private var confirmDelete = false
    @State private var showReminders = false

    private var edited: Bool { notes.trimmed != (current?.notes ?? .init()) }
    private var hasMissingSources: Bool {
        guard let current else { return false }
        return (snapshot?.entries.count ?? 0) != current.sourceIDs.count
    }
    private var needsReview: Bool {
        guard let current, let snapshot, !hasMissingSources else { return false }
        return current.sourceVersion != snapshot.version
    }
    private var canSave: Bool { !hasMissingSources && notes.trimmed != .init() && !notes.isTooLong && snapshot?.entries.isEmpty == false }
    private var model: TaskModel? {
        guard let target = conversation.primaryTarget,
              let provider = providers.first(where: { $0.id == target.providerID && $0.isReadyForChat }),
              let spec = provider.enabledModels.first(where: { $0.id == target.modelID }) else { return nil }
        return TaskModel(provider: provider, spec: spec)
    }

    var body: some View {
        NavigationStack {
            Form {
                if !history.isEmpty { historyMenu }
                if let current, hasMissingSources {
                    Section {
                        Label("部分来源消息已不在当前话题，以下总结仅可查看或删除。", systemImage: "info.circle")
                            .font(.callout)
                            .foregroundStyle(DS.Surface.inkSecondary)
                        Text(verbatim: current.notes.text).textSelection(.enabled)
                    }
                    if let snapshot, !snapshot.entries.isEmpty {
                        sources(snapshot)
                    }
                    Button("删除这份总结", role: .destructive) { confirmDelete = true }
                        .disabled(task != nil)
                } else if let snapshot, !snapshot.entries.isEmpty {
                    if current == nil && markedID == nil && topicIDs.count > 24 { messageRange }
                    if needsReview {
                        Label("来源消息已更改。请核对现有总结，确认后保存。", systemImage: "exclamationmark.triangle")
                            .font(.callout)
                    }
                    generation(snapshot)
                    editor
                    sources(snapshot)
                    if current != nil {
                        Button("删除这份总结", role: .destructive) { confirmDelete = true }
                            .disabled(task != nil)
                    }
                } else if snapshot != nil {
                    Text("当前话题暂无可整理的正文。已移出上下文的消息不会参与总结。")
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("阶段总结")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { if edited { confirmDiscard = true } else { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { if save() != nil { dismiss() } }
                        .disabled(!canSave || (!edited && !needsReview) || task != nil)
                        .accessibilityIdentifier("stage.save")
                }
            }
        }
        .onAppear { if snapshot == nil { load() } }
        .onDisappear { task?.cancel() }
        .interactiveDismissDisabled(edited || task != nil)
        .aiConsentSheet(consent)
        .confirmationDialog("放弃对总结的修改？", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除这份总结？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let current, hasMissingSources {
                    do {
                        _ = try ConversationStage.delete(current, in: conversation, context: context)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                } else if save(deleting: true) != nil {
                    dismiss()
                }
            }
            Button("取消", role: .cancel) {}
        }
        .alert("操作失败", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(verbatim: error ?? "") }
        .sheet(isPresented: $showReminders) {
            if let id = snapshot?.entries.last?.id, let source = conversation.messages.first(where: { $0.id == id }) {
                MeetingRemindersSheet(reply: source, stageActions: notes.nextSteps)
            }
        }
    }

    private var historyMenu: some View {
        Section {
            Menu {
                Button("新建阶段总结") { select(nil) }
                ForEach(history) { record in
                    Button(title(record)) { select(record) }
                }
            } label: {
                Label(current.map(title) ?? String(localized: "新建阶段总结"), systemImage: "clock.arrow.circlepath")
                    .lineLimit(2)
            }
            .disabled(edited || task != nil)
            .accessibilityIdentifier("stage.history")
        }
    }

    private func title(_ record: ConversationStage) -> String {
        let date = Date(timeIntervalSince1970: record.editedAt).formatted(date: .abbreviated, time: .shortened)
        let preview = [record.notes.conclusions, record.notes.openQuestions, record.notes.nextSteps].first { !$0.isEmpty } ?? ""
        return date + " · " + String(preview.prefix(36))
    }

    private var messageRange: some View {
        let ranges = stride(from: topicIDs.count, to: 0, by: -24).map { max(0, $0 - 24)..<$0 }
        let active = ranges.first { topicIDs[$0.upperBound - 1] == snapshot?.entries.last?.id }
        return Menu {
            ForEach(ranges, id: \.lowerBound) { range in
                Button("第 \(range.lowerBound + 1)–\(range.upperBound) 条") {
                    snapshot = .capture(conversation, ids: Array(topicIDs[range]))
                    suggestion = nil
                }
            }
        } label: {
            if let active {
                Label("第 \(active.lowerBound + 1)–\(active.upperBound) 条", systemImage: "text.line.first.and.arrowtriangle.forward")
            } else {
                Text("来源消息（\(snapshot?.entries.count ?? 0)）")
            }
        }
        .disabled(edited || task != nil)
        .accessibilityIdentifier("stage.range")
    }

    @ViewBuilder
    private func generation(_ source: StageSnapshot) -> some View {
        Section {
            if task != nil {
                HStack {
                    ProgressView("正在整理…")
                    Spacer()
                    Button("停止") { task?.cancel() }
                }
            } else {
                Button("在本机摘取最近一轮") { suggestion = source.excerptDraft }
                    .accessibilityIdentifier("stage.extract")
                if let model {
                    Button("发送给 \(model.recipient) 整理") { generate(source, with: model) }
                        .accessibilityIdentifier("stage.generate")
                }
            }
        } footer: {
            Text("仅整理下方列出的当前话题正文，最多 24 条，每条取前 1,000 字。使用模型可能产生费用。")
        }
        if let suggestion {
            Section {
                Text(verbatim: suggestion.text).textSelection(.enabled)
                Button("用此初稿替换编辑内容") {
                    notes = suggestion
                    self.suggestion = nil
                }
                .accessibilityIdentifier("stage.accept")
                Button("取消") { self.suggestion = nil }
            } header: {
                Text("请核对初稿")
            }
        }
    }

    @ViewBuilder
    private var editor: some View {
        Section {
            TextField("已确认结论", text: $notes.conclusions, axis: .vertical)
                .accessibilityIdentifier("stage.conclusions")
            TextField("待解决", text: $notes.openQuestions, axis: .vertical)
                .accessibilityIdentifier("stage.questions")
            TextField("下一步", text: $notes.nextSteps, axis: .vertical)
                .accessibilityIdentifier("stage.nextSteps")
            if notes.isTooLong { Text("每项最多可写 4,000 个字符。").foregroundStyle(DS.StatusText.error) }
        } header: {
            Text("编辑总结")
        } footer: {
            Text("总结保存在当前对话中，不会自动发送。下一步可每行填写一项。")
        }
        Section {
            Button {
                guard let record = save() else { return }
                do { onOpen(try record.newDraft(from: conversation, in: context)) }
                catch { self.error = error.localizedDescription }
            } label: {
                Label(edited ? String(localized: "保存并新建对话草稿") : String(localized: "用总结新建对话草稿"),
                      systemImage: "square.and.pencil")
            }
            .disabled(!canSave || task != nil || needsReview)
            .accessibilityIdentifier("stage.draft")
            if !notes.trimmed.nextSteps.isEmpty {
                Button("选择下一步待办") {
                    guard let snapshot, snapshot.isCurrent(in: conversation) else {
                        error = AppCompliance.RequestChanged().localizedDescription
                        return
                    }
                    showReminders = true
                }
                .disabled(!canSave || task != nil || needsReview)
                .accessibilityIdentifier("stage.reminders")
            }
        }
    }

    private func sources(_ source: StageSnapshot) -> some View {
        DisclosureGroup("来源消息（\(source.entries.count)）") {
            if edited { Text("保存修改后可跳转到原消息。").font(.footnote) }
            ForEach(source.entries) { entry in
                Button {
                    guard source.isCurrent(in: conversation) else {
                        error = AppCompliance.RequestChanged().localizedDescription
                        return
                    }
                    onJump(entry.id)
                } label: {
                    Label {
                        Text(verbatim: entry.text).font(.callout).foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: entry.isQuestion ? "person" : "bubble.left")
                    }
                }
                .disabled(edited || task != nil)
                .accessibilityIdentifier("stage.source")
            }
        }
        .accessibilityIdentifier("stage.sources")
    }

    private func load() {
        let eligible = StageSnapshot.eligible(in: conversation)
        topicIDs = eligible.map(\.id)
        let ids = Set(topicIDs)
        history = (conversation.assistanceSettings.stageSummaries ?? []).filter {
            $0.notes != .init() && !$0.sourceIDs.isEmpty
        }
        if let markedID {
            snapshot = .capture(conversation, ids: [markedID])
            if let reply = eligible.first(where: { $0.id == markedID && $0.role == .assistant }) {
                let text = selection?.isEmpty == false ? (selection ?? reply.content) : reply.content
                notes.conclusions = text.count > 4_000 ? String(text.prefix(3_999)) + "…" : text
            }
        } else {
            // An existing summary may cover an earlier stage. Never make its source
            // window look like the latest exchange when more messages have arrived.
            select(history.first(where: { $0.sourceIDs.last == topicIDs.last && ids.isSuperset(of: $0.sourceIDs) }))
        }
    }

    private func select(_ record: ConversationStage?) {
        current = record
        notes = record?.notes ?? .init()
        snapshot = .capture(conversation, ids: record?.sourceIDs)
        suggestion = nil
    }

    private func save(deleting: Bool = false) -> ConversationStage? {
        guard let snapshot else { return nil }
        do {
            let saved = try ConversationStage.save(notes, replacing: current, snapshot: snapshot,
                                                   in: conversation, context: context, deleting: deleting)
            current = saved
            history = ConversationStage.merged(history, [saved]) ?? []
            return saved
        } catch { self.error = error.localizedDescription; return nil }
    }

    private func generate(_ source: StageSnapshot, with target: TaskModel) {
        consent.perform(recipients: [target.recipient], forceConfirmation: true, isCurrent: {
            source.isCurrent(in: conversation) && source == snapshot && model?.id == target.id &&
                (try? target.recipientCheck()) != nil
        }) {
            suggestion = nil
            task = Task {
                defer { task = nil }
                do {
                    let result = try await source.generate(for: conversation, using: target)
                    if !Task.isCancelled { suggestion = result }
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        }
    }
}
