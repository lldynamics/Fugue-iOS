import SwiftUI
import SwiftData
import FuguePersistence

struct PersonalMemoryView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \PersonalMemory.createdAt) private var memories: [PersonalMemory]
    @State private var preferences = AppPreferences.shared
    @State private var editor: MemoryDraft?
    @State private var pendingDeletion: PersonalMemory?
    @State private var error: String?

    var body: some View {
        List {
            Section {
                Toggle("从聊天自动保存记忆", isOn: $preferences.automaticPersonalMemory)
            } footer: {
                Text("每轮聊天结束后，从你新发送的文字中提炼偏好、习惯和长期目标。使用本机或所选辅助模型，模型请求可能产生费用。发送前可选「本次不使用记忆」跳过。")
            }
            Section {
                ForEach(memories) { memory in
                    HStack {
                        Button {
                            editor = MemoryDraft(id: memory.id, text: memory.content)
                        } label: {
                            Text(memory.content).foregroundStyle(.primary).multilineTextAlignment(.leading)
                        }
                        Spacer()
                        Toggle("启用记忆", isOn: Binding(get: { memory.isEnabled }, set: {
                            let old = memory.isEnabled
                            let previousEdit = memory.updatedTimestamp
                            memory.setEnabled($0)
                            do {
                                try context.save()
                                CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
                            } catch {
                                memory.isEnabled = old
                                memory.updatedTimestamp = previousEdit
                                self.error = error.localizedDescription
                            }
                        }))
                        .labelsHidden()
                        .accessibilityLabel(String(localized: "启用记忆") + ": " + memory.content)
                        Menu {
                            Button("编辑") { editor = MemoryDraft(id: memory.id, text: memory.content) }
                            Button("删除", role: .destructive) { pendingDeletion = memory }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .frame(minWidth: 32, minHeight: 44)
                        }
                        .accessibilityLabel(Text("记忆操作", tableName: "VoiceMemory"))
                    }
                    .swipeActions(allowsFullSwipe: false) {
                        Button("删除", role: .destructive) { pendingDeletion = memory }
                        Button("编辑") {
                            editor = MemoryDraft(id: memory.id, text: memory.content)
                        }
                    }
                }
                Button { editor = MemoryDraft() } label: { Label("添加记忆", systemImage: "plus") }
                    .disabled(memories.count >= PersonalMemory.maximumCount)
            } header: { Text("个人长期记忆") } footer: {
                Text("手动添加上限为 \(PersonalMemory.maximumCount) 条，每条 \(PersonalMemory.maximumCharacters) 字。同步和恢复可以保留更多记忆。开启会话记忆后，每次请求最多使用 \(PersonalMemory.maximumCount) 条，发送给所选模型及备用服务商。可在发送前临时关闭。")
            }
            Section {
                Text("记忆保存在本机，并随完整备份导出。删除记忆不会清除服务商已收到的内容，也不会改写历史回答。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(DS.StatusText.error) }
        }
        .navigationTitle("个人长期记忆")
        .sheet(item: $editor) { draft in MemoryEditorSheet(draft: draft) }
        .confirmationDialog(
            Text("删除这条个人记忆？", tableName: "VoiceMemory"),
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
            presenting: pendingDeletion
        ) { memory in
            Button("删除", role: .destructive) {
                pendingDeletion = nil
                remove(memory)
            }
            Button("取消", role: .cancel) { pendingDeletion = nil }
        } message: { memory in
            Text(verbatim: memory.content)
        }
    }

    private func remove(_ memory: PersonalMemory) {
        do {
            try context.save()
            let transaction = ModelContext(context.container)
            let id = memory.id
            if let item = try transaction.fetch(FetchDescriptor<PersonalMemory>(predicate: #Predicate { $0.id == id })).first {
                try PendingMemoryDeletion.delete(item, in: transaction)
                CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
                context.processPendingChanges()
                if context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
                    try MemoryCollectionStore.shared.removeMemories([id])
                } else {
                    do { try PendingSyncDeletions.flush(in: context.container, to: .shared) }
                    catch { self.error = String(localized: "记忆已删除。同步删除记录时会重试。") + "\n" + error.localizedDescription }
                }
            }
        } catch { self.error = error.localizedDescription }
    }
}

private struct MemoryDraft: Identifiable {
    var id = UUID()
    var text = ""
}

private struct MemoryEditorSheet: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    let draft: MemoryDraft
    @State private var text: String
    @State private var error: String?

    init(draft: MemoryDraft) {
        self.draft = draft
        _text = State(initialValue: draft.text)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("记忆内容") {
                    TextField("例如：我使用 Swift，偏好简体中文回答。", text: $text, axis: .vertical).lineLimit(5...12)
                    Text("\(text.count) / \(PersonalMemory.maximumCharacters)")
                        .font(.caption)
                        .foregroundStyle(text.count > PersonalMemory.maximumCharacters ? .red : .secondary)
                }
                if let error { Text(error).foregroundStyle(DS.StatusText.error) }
            }
            .navigationTitle("编辑记忆")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > PersonalMemory.maximumCharacters)
                }
            }
        }
    }

    private func save() {
        do {
            try context.save()
            let transaction = ModelContext(context.container)
            let items = try transaction.fetch(FetchDescriptor<PersonalMemory>())
            if let item = items.first(where: { $0.id == draft.id }) {
                item.content = text.trimmingCharacters(in: .whitespacesAndNewlines)
                item.updatedTimestamp = Date().timeIntervalSince1970
            }
            else {
                guard items.count < PersonalMemory.maximumCount else { return }
                transaction.insert(PersonalMemory(id: draft.id, content: text.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            try transaction.save()
            context.processPendingChanges()
            CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
