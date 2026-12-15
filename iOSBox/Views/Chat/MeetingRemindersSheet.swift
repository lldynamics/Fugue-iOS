import SwiftUI
import FugueExtensionShared

struct MeetingRemindersSheet: View {
    let reply: ChatMessage
    @State private var items: [MeetingActionItem]
    @State private var saved: Set<String> = []
    @State private var saving = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    private let source: ChatMessage?
    private let url: URL?
    private let fromStage: Bool

    init(reply: ChatMessage, stageActions: String? = nil) {
        self.reply = reply
        fromStage = stageActions != nil
        let source = stageActions == nil ? MeetingActionItem.source(for: reply) : reply
        self.source = source
        url = source.flatMap { message in message.conversation.map { SystemDeepLink.meetingURL(conversation: $0.id, message: message.id) } }
        _items = State(initialValue: stageActions.map(MeetingActionItem.stageItems) ?? MeetingActionItem.parse(reply.content))
    }

    var body: some View {
        NavigationStack {
            Form {
                if url == nil {
                    Text("会议原文已移除，无法创建带来源的提醒。")
                } else {
                    Section {
                        ForEach($items) { $item in
                            if saved.contains(item.id) {
                                VStack(alignment: .leading) {
                                    Text(verbatim: item.title)
                                    Label("已存入提醒事项", systemImage: "checkmark.circle.fill")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            } else {
                                MeetingReminderRow(item: $item)
                            }
                        }
                        Button {
                            items.append(.init(id: UUID().uuidString, title: "", selected: true))
                        } label: { Label("手动添加待办", systemImage: "plus") }
                    } footer: {
                        if fromStage { Text("只保存勾选的事项。提醒中的链接会打开这份总结最后一条来源消息。") }
                        else { Text("只保存勾选的事项。提醒中的链接会打开这次会议的原文。") }
                    }
                }
                if let error { Text(verbatim: error).foregroundStyle(DS.StatusText.error) }
            }
            .navigationTitle(fromStage ? String(localized: "下一步") : String(localized: "会议待办"))
            .navigationBarTitleDisplayMode(.inline)
            .disabled(saving)
            .interactiveDismissDisabled(saving)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("存入提醒事项") { save() }
                        .disabled(saving || url == nil || !items.contains(where: \.selected) ||
                                  items.contains { $0.selected && $0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                        .accessibilityIdentifier("meetingReminders.save")
                }
            }
            .onAppear {
                if let url { saved = Set(items.filter { MeetingReminderStore.shared.contains($0, source: url) }.map(\.id)) }
            }
        }
    }

    private func save() {
        guard !saving, let url else { return }
        saving = true
        error = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await MeetingReminderStore.shared.save(items, source: url) {
                    guard let source, !source.isDeleted, !reply.isDeleted, let chat = reply.conversation,
                          !chat.isDeleted, source.conversation?.id == chat.id else { return false }
                    return SystemDeepLink.meetingURL(conversation: chat.id, message: source.id) == url
                }
                for index in items.indices where items[index].selected {
                    saved.insert(items[index].id)
                    items[index].selected = false
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct MeetingReminderRow: View {
    @Binding var item: MeetingActionItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { item.selected.toggle() } label: {
                Label(item.title.isEmpty ? String(localized: "新待办") : item.title,
                      systemImage: item.selected ? "checkmark.circle.fill" : "circle")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(item.selected ? .isSelected : [])
            if item.selected {
                TextField("事项名称", text: $item.title, axis: .vertical)
                Toggle("设置截止日期", isOn: Binding(
                    get: { item.due != nil },
                    set: { item.due = $0 ? .now : nil; if !$0 { item.includesTime = false } }
                ))
                if let due = item.due {
                    Toggle("指定时间", isOn: $item.includesTime)
                    DatePicker("截止日期", selection: Binding(get: { item.due ?? due }, set: { item.due = $0 }),
                               displayedComponents: item.includesTime ? [.date, .hourAndMinute] : [.date])
                        .accessibilityIdentifier("meetingReminders.due")
                }
            } else if let due = item.due {
                Text(due, format: .dateTime.year().month().day()).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
