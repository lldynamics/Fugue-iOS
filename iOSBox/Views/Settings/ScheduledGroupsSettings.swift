import AppIntents
import SwiftData
import SwiftUI

struct ScheduledGroupsSettings: View {
    @Environment(\.modelContext) private var providerContext
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \AssistantPreset.sortOrder) private var presets: [AssistantPreset]
    @State private var store: ModelContainer?
    @State private var error: String?
    var body: some View {
        Group {
            if let store {
                ScheduledGroupsList(providers: providers, presets: presets, providerContext: providerContext)
                    .modelContext(store.mainContext)
            } else if let error {
                ContentUnavailableView {
                    Text(error)
                } actions: { Button("重试", action: load) }
            } else { ProgressView() }
        }
        .navigationTitle(Text("AI 任务组", tableName: "TaskGroups"))
        .task { load() }
    }
    private func load() {
        do { store = try ScheduledGroupStorage.container(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

private struct ScheduledGroupsList: View {
    let providers: [ProviderConfig]
    let presets: [AssistantPreset]
    let providerContext: ModelContext
    @Environment(\.modelContext) private var context
    @Query(sort: \ScheduledTaskGroup.name) private var groups: [ScheduledTaskGroup]
    @State private var creating = false
    var body: some View {
        List {
            Section {
                ForEach(groups) { group in
                    NavigationLink {
                        ScheduledGroupDetail(group: group, providers: providers, presets: presets, providerContext: providerContext)
                            .modelContext(context)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(group.name)
                            if !group.enabled { Text("已暂停", tableName: "TaskGroups").font(.caption) }
                        }
                    }
                }
                Button { creating = true } label: { Label(String(localized: "创建任务组", table: "TaskGroups"), systemImage: "plus") }
            } footer: {
                Text("在「快捷指令」中创建指定时间的个人自动化，选择「运行任务组」和要运行的组，设为立即运行并允许锁定时运行。重启设备后需先解锁一次。", tableName: "TaskGroups")
            }
            ShortcutsLink()
        }
        .sheet(isPresented: $creating) { ScheduledGroupEditor(group: nil, providers: providers, presets: presets) }
    }
}

private struct ScheduledGroupDetail: View {
    let group: ScheduledTaskGroup
    let providers: [ProviderConfig]
    let presets: [AssistantPreset]
    let providerContext: ModelContext
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var deleting = false
    @State private var error: String?
    private var active: Bool { ScheduledGroupRunner.shared.active.contains(group.id) }

    var body: some View {
        List {
            Section {
                Button("编辑", action: { editing = true })
                if group.enabled {
                    Button(String(localized: "立即运行", table: "TaskGroups")) {
                        Task {
                            do {
                                try await ScheduledGroupRunner.shared.run(group, in: context, providerContext: providerContext)
                            } catch { self.error = error.localizedDescription }
                        }
                    }.disabled(active)
                    Button(String(localized: "暂停自动运行", table: "TaskGroups")) {
                        group.enabled = false
                        group.revision = UUID()
                        do { try context.save() } catch { context.rollback(); self.error = error.localizedDescription }
                    }
                } else {
                    Text("已暂停", tableName: "TaskGroups").foregroundStyle(.secondary)
                }
            }
            Section {
                if group.runs.isEmpty { Text("还没有运行记录", tableName: "TaskGroups").foregroundStyle(.secondary) }
                ForEach(group.runs.sorted { $0.date > $1.date }) { run in
                    NavigationLink {
                        List {
                            ForEach(run.steps.sorted { $0.position < $1.position }) { step in
                                Section(step.title) {
                                    Text(stateLabel(step, run: run))
                                    if !step.output.isEmpty { Text(verbatim: step.output).textSelection(.enabled) }
                                }
                            }
                        }.navigationTitle(Text("运行记录", tableName: "TaskGroups"))
                    } label: {
                        VStack(alignment: .leading) {
                            Text(run.date.formatted(date: .abbreviated, time: .standard))
                            Text(String(localized: "已完成 \(run.steps.filter { $0.state == .succeeded }.count)/\(run.steps.count)", table: "TaskGroups"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Text("运行记录", tableName: "TaskGroups") }
            Button(String(localized: "删除任务组及记录", table: "TaskGroups"), role: .destructive) { deleting = true }
                .disabled(active)
        }
        .navigationTitle(group.name)
        .sheet(isPresented: $editing) { ScheduledGroupEditor(group: group, providers: providers, presets: presets) }
        .confirmationDialog(Text("删除任务组及记录", tableName: "TaskGroups"), isPresented: $deleting) {
            Button("删除", role: .destructive) {
                context.delete(group)
                do { try context.save(); dismiss() } catch { context.rollback(); self.error = error.localizedDescription }
            }
        }
        .taskGroupError($error)
    }

    private func stateLabel(_ step: ScheduledStepResult, run: ScheduledGroupRun) -> String {
        switch step.state {
        case .succeeded: String(localized: "已完成")
        case .failed: String(localized: "失败")
        case .pending:
            run.revision == group.revision ? String(localized: "等待执行", table: "TaskGroups") : String(localized: "已暂停", table: "TaskGroups")
        case .running where active && run.revision == group.revision: String(localized: "正在运行", table: "TaskGroups")
        case .running, .interrupted: String(localized: "运行中断，未自动重发", table: "TaskGroups")
        }
    }
}

private struct ScheduledGroupEditor: View {
    let group: ScheduledTaskGroup?
    let providers: [ProviderConfig]
    let presets: [AssistantPreset]
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var prompts: [ScheduledPrompt]
    @State private var approval: Approval?
    @State private var error: String?
    let originalRevision: UUID?

    struct Approval: Identifiable {
        let id = UUID()
        let recipients: String
        let prompts: [ScheduledPrompt]
        let consentRevision: String
    }

    init(group: ScheduledTaskGroup?, providers: [ProviderConfig], presets: [AssistantPreset]) {
        self.group = group
        self.providers = providers
        self.presets = presets
        originalRevision = group?.revision
        _name = State(initialValue: group?.name ?? "")
        _prompts = State(initialValue: group.flatMap { try? $0.prompts() } ?? [ScheduledPrompt()])
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField(String(localized: "任务组名称", table: "TaskGroups"), text: $name)
                ForEach($prompts) { $prompt in
                    Section {
                        TextField(String(localized: "任务名称", table: "TaskGroups"), text: $prompt.title)
                        if !prompt.instruction.isEmpty {
                            TextField(String(localized: "助手指令", table: "TaskGroups"), text: $prompt.instruction, axis: .vertical)
                        }
                        TextField(String(localized: "发送给模型的文本", table: "TaskGroups"), text: $prompt.input, axis: .vertical)
                            .lineLimit(2...10)
                            .accessibilityIdentifier("scheduled.prompt.input")
                        Picker("模型", selection: $prompt.modelID) {
                            Text("选择模型").tag("")
                            ForEach(TaskModel.options(providers)) { model in
                                Text(verbatim: model.recipient).tag(model.id)
                            }
                        }.accessibilityIdentifier("scheduled.prompt.model")
                        if !providers.contains(where: \.isReadyForChat) {
                            Text("请先在服务商设置中启用可用模型。", tableName: "TaskGroups")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Button("删除", role: .destructive) { prompts.removeAll { $0.id == prompt.id } }
                    }
                }
                Section {
                    Menu {
                        Button(String(localized: "自定义任务", table: "TaskGroups")) { prompts.append(ScheduledPrompt()) }
                        ForEach(presets) { preset in
                            Button(preset.name) {
                                var prompt = ScheduledPrompt()
                                prompt.title = preset.name
                                prompt.instruction = preset.systemPrompt
                                if prompts.count == 1 && prompts[0].title.isEmpty && prompts[0].input.isEmpty {
                                    prompts[0] = prompt
                                } else { prompts.append(prompt) }
                            }
                        }
                    } label: { Label(String(localized: "添加 AI 任务", table: "TaskGroups"), systemImage: "plus") }
                } footer: {
                    Text("允许快捷指令在锁屏时将这些任务的指令和文本发给各自选定的模型。结果仅在夜奔中查看。", tableName: "TaskGroups")
                }
            }
            .navigationTitle(Text("AI 任务组", tableName: "TaskGroups"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "授权并保存", table: "TaskGroups"), action: review)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || prompts.isEmpty || !prompts.allSatisfy(\.isComplete))
                }
            }
            .sheet(item: $approval) { grant in
                AIDataConsentSheet(targetSummary: grant.recipients, includesWebSearch: false, includesTools: false,
                    automaticRecipients: [String(localized: "允许快捷指令在锁屏时将这些任务的指令和文本发给各自选定的模型。结果仅在夜奔中查看。", table: "TaskGroups")],
                    confirmationTitle: String(localized: "确认授权任务组", table: "TaskGroups")) {
                    save(grant)
                }
            }
            .taskGroupError($error)
        }
    }

    private func prepare() throws -> Approval {
        let models = TaskModel.options(providers)
        var approved = prompts
        var labels = [String]()
        for index in approved.indices {
            guard let model = models.first(where: { $0.id == approved[index].modelID }) else { throw LLMError.unavailableModel }
            approved[index].recipientFingerprint = AutomaticAIRecipientPlan.Entry.connectionIdentity(for: model.provider)
            labels.append(approved[index].title + " → " + model.recipient)
        }
        return Approval(recipients: labels.joined(separator: "\n"), prompts: approved, consentRevision: AppCompliance.consentRevision())
    }

    private func review() {
        do { approval = try prepare() } catch { self.error = error.localizedDescription }
    }

    private func save(_ grant: Approval) {
        do {
            try ShortcutService.requireUnlocked()
            let current = try prepare()
            guard group?.revision == originalRevision, group?.isDeleted != true,
                  group == nil || group?.modelContext === context,
                  current.prompts == grant.prompts, current.consentRevision == grant.consentRevision else {
                throw AppCompliance.RequestChanged()
            }
            if let group {
                group.promptsData = try JSONEncoder().encode(grant.prompts)
                group.revision = UUID()
                group.consentRevision = grant.consentRevision
                group.enabled = true
                group.name = name
            } else {
                context.insert(try ScheduledTaskGroup(name: name, prompts: grant.prompts, consentRevision: grant.consentRevision))
            }
            do { try context.save() } catch { context.rollback(); throw error }
            AppCompliance.setAcceptedAIDisclosure(true)
            approval = nil
            dismiss()
        } catch { approval = nil; self.error = error.localizedDescription }
    }
}

private extension View {
    func taskGroupError(_ error: Binding<String?>) -> some View {
        alert(Text("AI 任务组", tableName: "TaskGroups"), isPresented: Binding(get: { error.wrappedValue != nil },
            set: { if !$0 { error.wrappedValue = nil } })) { Button("好") {} } message: { Text(error.wrappedValue ?? "") }
    }
}
