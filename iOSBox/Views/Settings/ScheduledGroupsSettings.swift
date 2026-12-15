import AppIntents
import SwiftData
import SwiftUI
import FugueCore
import FugueLLM
import FuguePersistence

struct ScheduledGroupsSettings: View {
    @Environment(\.modelContext) private var providerContext
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    var destinationConversationID: UUID? = nil
    var destinationTitle: String = ""
    @State private var store: ModelContainer?
    @State private var error: String?
    var body: some View {
        Group {
            if let store {
                ScheduledGroupsList(providers: providers, providerContext: providerContext,
                                    destinationConversationID: destinationConversationID, destinationTitle: destinationTitle)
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
    let providerContext: ModelContext
    @Environment(\.modelContext) private var context
    @Query(sort: \ScheduledTaskGroup.name) private var groups: [ScheduledTaskGroup]
    let destinationConversationID: UUID?
    let destinationTitle: String
    @State private var creating = false
    private var visibleGroups: [ScheduledTaskGroup] {
        guard let destinationConversationID else { return groups }
        return groups.filter { $0.destinationConversationID == destinationConversationID }
    }
    var body: some View {
        List {
            Section {
                ForEach(visibleGroups) { group in
                    NavigationLink {
                        ScheduledGroupDetail(group: group, providers: providers, providerContext: providerContext)
                            .modelContext(context)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(group.name)
                            if !group.enabled { Text("已暂停", tableName: "TaskGroups").font(.caption) }
                            if let run = group.runs.max(by: { $0.date < $1.date }) {
                                Text(run.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("还没有运行记录", tableName: "TaskGroups")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Button { creating = true } label: { Label(String(localized: "创建任务组", table: "TaskGroups"), systemImage: "plus") }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("在「快捷指令」中创建指定时间的个人自动化，选择「运行任务组」和要运行的组，设为立即运行并允许锁定时运行。重启设备后需先解锁一次。", tableName: "TaskGroups")
                    if destinationConversationID != nil {
                        Text("运行结果回到原对话。核实实时信息需启用支持的服务商联网并收到来源。")
                    }
                }
            }
            ShortcutsLink()
        }
        .sheet(isPresented: $creating) {
            ScheduledGroupEditor(group: nil, providers: providers,
                                 destinationConversationID: destinationConversationID, destinationTitle: destinationTitle)
        }
    }
}

private struct ScheduledGroupDetail: View {
    let group: ScheduledTaskGroup
    let providers: [ProviderConfig]
    let providerContext: ModelContext
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var deleting = false
    @State private var resuming = false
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
                            } catch is CancellationError {
                                // An interrupted run is shown in the run history.
                            } catch let known as ScheduledGroupError {
                                self.error = known.localizedDescription
                            } catch {
                                self.error = ScheduledFailureReason.unknown.localizedMessage
                            }
                        }
                    }.disabled(active)
                    Button(String(localized: "暂停自动运行", table: "TaskGroups")) {
                        group.pause()
                        do { try context.save() } catch { context.rollback(); self.error = error.localizedDescription }
                    }
                } else {
                    Text("已暂停", tableName: "TaskGroups").foregroundStyle(.secondary)
                    Button(String(localized: "恢复自动运行", table: "TaskStatus")) { resuming = true }
                        .disabled(active)
                }
            }
            Section {
                if group.enabled {
                    Text("下次运行时间由快捷指令管理，夜奔无法读取。", tableName: "TaskStatus")
                    Text("关机时不会运行，锁屏执行取决于系统。", tableName: "TaskStatus")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("已暂停", tableName: "TaskGroups")
                }
            } header: { Text("下次运行", tableName: "TaskStatus") }
            Section {
                if group.runs.isEmpty { Text("还没有运行记录", tableName: "TaskGroups").foregroundStyle(.secondary) }
                ForEach(group.runs.sorted { $0.date > $1.date }) { run in
                    NavigationLink {
                        List {
                            ForEach(run.steps.sorted { $0.position < $1.position }) { step in
                                Section(step.title) {
                                    Text(stateLabel(step, run: run))
                                    if step.state == .failed {
                                        Text((ScheduledFailureReason(rawValue: step.output) ?? .unknown).localizedMessage)
                                    } else if step.state == .succeeded && !step.output.isEmpty {
                                        Text(verbatim: step.output).textSelection(.enabled)
                                    }
                                }
                            }
                        }.navigationTitle(Text("运行记录", tableName: "TaskGroups"))
                    } label: {
                        VStack(alignment: .leading) {
                            Text(run.date.formatted(date: .abbreviated, time: .standard))
                            Text(runStatus(run)).font(.caption).foregroundStyle(.secondary)
                            Text(String(localized: "已生成结果 \(run.steps.filter { $0.state == .succeeded }.count)/\(run.steps.count)", table: "TaskStatus"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Text("运行记录", tableName: "TaskGroups") }
            Button(String(localized: "删除任务组及记录", table: "TaskGroups"), role: .destructive) { deleting = true }
                .disabled(active)
        }
        .navigationTitle(group.name)
        .sheet(isPresented: $editing) { ScheduledGroupEditor(group: group, providers: providers) }
        .confirmationDialog(Text("删除任务组及记录", tableName: "TaskGroups"), isPresented: $deleting) {
            Button("删除", role: .destructive) {
                context.delete(group)
                do { try context.save(); dismiss() } catch { context.rollback(); self.error = error.localizedDescription }
            }
        }
        .confirmationDialog(Text("恢复自动运行", tableName: "TaskStatus"), isPresented: $resuming) {
            Button(String(localized: "恢复自动运行", table: "TaskStatus")) {
                do {
                    try ShortcutService.requireUnlocked()
                    try group.resume()
                    try context.save()
                } catch {
                    context.rollback()
                    self.error = error.localizedDescription
                }
            }
        }
        .taskGroupError($error)
    }

    private func runStatus(_ run: ScheduledGroupRun) -> String {
        if active && run.revision == group.revision && !run.finished {
            return String(localized: "正在运行", table: "TaskGroups")
        }
        if run.steps.contains(where: { $0.deliveryState == .missing }) {
            return String(localized: "有结果未写入：原对话已不存在", table: "TaskStatus")
        }
        if run.steps.contains(where: { $0.deliveryState == .pending }) {
            return pendingWritebackLabel(run)
        }
        if run.steps.contains(where: { $0.state == .failed }) {
            return String(localized: "有步骤失败", table: "TaskStatus")
        }
        if !run.finished || run.steps.contains(where: { $0.state != .succeeded }) {
            return String(localized: "运行未完成", table: "TaskStatus")
        }
        if group.destinationConversationID != nil && run.steps.contains(where: { $0.deliveryState == nil }) {
            return String(localized: "已生成，旧记录未保存写回状态", table: "TaskStatus")
        }
        return String(localized: "步骤已完成", table: "TaskStatus")
    }

    private func pendingWritebackLabel(_ run: ScheduledGroupRun) -> String {
        if run.revision != group.revision {
            return String(localized: "任务设置已更改，结果已保留，不会自动写回", table: "TaskStatus")
        }
        if !group.enabled {
            return String(localized: "任务已暂停，结果已保留，恢复后可重试写回", table: "TaskStatus")
        }
        return String(localized: "已生成，等待写回原对话", table: "TaskStatus")
    }

    private func stateLabel(_ step: ScheduledStepResult, run: ScheduledGroupRun) -> String {
        switch step.state {
        case .succeeded:
            switch step.deliveryState {
            case .written: String(localized: "已写回原对话", table: "TaskStatus")
            case .pending: pendingWritebackLabel(run)
            case .missing: String(localized: "有结果未写入：原对话已不存在", table: "TaskStatus")
            case nil where group.destinationConversationID != nil:
                String(localized: "已生成，旧记录未保存写回状态", table: "TaskStatus")
            default: String(localized: "已完成")
            }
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
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var prompts: [ScheduledPrompt]
    @State private var approval: Approval?
    @State private var error: String?
    let originalRevision: UUID?
    let destinationConversationID: UUID?

    private var disclosure: String {
        if destinationConversationID != nil {
            return String(localized: "仅向选定的模型发送你填写的任务文字，不发送对话、附件或个人记忆。可单独允许服务商联网，可能额外计费。结果写回原对话；定时运行需在「快捷指令」中创建自动化。")
        }
        return String(localized: "允许快捷指令在锁屏时将这些任务的指令和文本发给各自选定的模型。结果仅在夜奔中查看。", table: "TaskGroups")
    }

    struct Approval: Identifiable {
        let id = UUID()
        let recipients: String
        let prompts: [ScheduledPrompt]
        let consentRevision: String
    }

    init(group: ScheduledTaskGroup?, providers: [ProviderConfig],
         destinationConversationID: UUID? = nil, destinationTitle: String = "") {
        self.group = group
        self.providers = providers
        originalRevision = group?.revision
        self.destinationConversationID = group?.destinationConversationID ?? destinationConversationID
        _name = State(initialValue: group?.name ?? destinationTitle)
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
                        if destinationConversationID != nil {
                            let eligible = TaskModel.options(providers).contains {
                                $0.id == prompt.modelID && ScheduledNativeSearch.isEligible($0.provider)
                            }
                            Toggle("允许此任务使用服务商联网", isOn: Binding(
                                get: { prompt.nativeSearch == true },
                                set: { prompt.nativeSearch = $0 ? true : nil }
                            ))
                            .disabled(!eligible && prompt.nativeSearch != true)
                            .accessibilityIdentifier("scheduled.prompt.nativeSearch")
                            if !eligible {
                                Text("联网仅支持直连 OpenAI Responses API 的 API 密钥账号；不使用订阅或中转。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        if !providers.contains(where: \.isReadyForChat) {
                            Text("请先在服务商设置中启用可用模型。", tableName: "TaskGroups")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Button("删除", role: .destructive) { prompts.removeAll { $0.id == prompt.id } }
                    }
                }
                Section {
                    Button {
                        prompts.append(ScheduledPrompt())
                    } label: { Label(String(localized: "添加 AI 任务", table: "TaskGroups"), systemImage: "plus") }
                } footer: {
                    Text(verbatim: disclosure)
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
                AIDataConsentSheet(targetSummary: grant.recipients,
                    includesWebSearch: grant.prompts.contains { $0.nativeSearch == true }, includesTools: false,
                    automaticRecipients: [disclosure],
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
            approved[index].destinationConversationID = destinationConversationID
            let nativeSearch = approved[index].nativeSearch == true
            guard !nativeSearch || (destinationConversationID != nil && ScheduledNativeSearch.isEligible(model.provider)) else {
                throw AppCompliance.RequestChanged()
            }
            let suffix = nativeSearch ? " · " + String(localized: "服务商联网") : ""
            labels.append(approved[index].title + " → " + model.recipient + suffix)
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
            let approvalChanged: Bool
            if let group {
                approvalChanged = try group.applyApprovedEdit(name: name, prompts: grant.prompts, consentRevision: grant.consentRevision)
            } else {
                context.insert(try ScheduledTaskGroup(name: name, prompts: grant.prompts, consentRevision: grant.consentRevision))
                approvalChanged = true
            }
            do { try context.save() } catch { context.rollback(); throw error }
            if approvalChanged { AppCompliance.setAcceptedAIDisclosure(true) }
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
