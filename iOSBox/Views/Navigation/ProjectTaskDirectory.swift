import SwiftUI

struct ProjectTaskDirectory: View {
    let groups: [ChatProject.Group]
    let open: (ProjectLocation) -> Void
    @Environment(\.calendar) private var calendar
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var today = Date.now
    @State private var showArchived = false
    @State private var showCompleted = false

    private struct Row: Identifiable {
        struct Key: Hashable { let project: UUID; let task: UUID }
        let project: ChatProject
        let task: ProjectTask
        var id: Key { Key(project: project.id, task: task.id) }
    }

    private var rows: [Row] {
        groups.filter { showArchived || $0.project.archived != true }
            .flatMap { group in (group.project.tasks ?? []).map { Row(project: group.project, task: $0) } }
            .sorted { ($0.task.due ?? .distantFuture) < ($1.task.due ?? .distantFuture) }
    }

    var body: some View {
        let entries = rows
        let tasks = entries.filter { !$0.task.completed }
        let start = calendar.startOfDay(for: today)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: start) ?? .distantFuture
        Section {
            if groups.contains(where: { $0.project.archived == true }) {
                Toggle("显示已归档项目", isOn: $showArchived)
            }
            Toggle("显示已完成", isOn: $showCompleted)
        }
        if tasks.isEmpty {
            ContentUnavailableView("没有待处理的项目任务", systemImage: "checkmark.circle",
                                   description: Text("在项目里添加待办，或将阶段总结中的下一步转为待办。"))
        }
        section("已逾期", tasks.filter { ($0.task.due ?? .distantFuture) < start })
        section("今天", tasks.filter { ($0.task.due ?? .distantPast) >= start && ($0.task.due ?? .distantFuture) < tomorrow })
        section("稍后", tasks.filter { ($0.task.due ?? .distantPast) >= tomorrow })
        section("无截止日期", tasks.filter { $0.task.due == nil })
        if showCompleted { section("已完成", entries.filter(\.task.completed)) }
        Section {
            ForEach(groups.filter { showArchived || $0.project.archived != true }) { group in
                Button { open(.init(projectID: group.id)) } label: {
                    Label { Text(verbatim: group.project.name) } icon: { Image(systemName: "folder") }
                }
            }
        } header: { Text("我的项目") }
        .onReceive(NotificationCenter.default.workspaceDateChanges) { _ in today = .now }
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, _ entries: [Row]) -> some View {
        if !entries.isEmpty {
            Section(title) {
                ForEach(entries) { row in
                    Button { open(.init(projectID: row.project.id, taskID: row.task.id)) } label: {
                        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                            Text(verbatim: row.task.title).foregroundStyle(.primary).strikethrough(row.task.completed)
                            let layout = typeSize.isAccessibilitySize
                                ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xxs))
                                : AnyLayout(HStackLayout())
                            layout {
                                Text(verbatim: row.project.name)
                                if let due = row.task.due { Text(due, style: .date) }
                            }.font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("project.directory.task")
                }
            }
        }
    }
}
