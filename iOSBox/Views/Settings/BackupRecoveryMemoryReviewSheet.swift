import Foundation
import SwiftData
import SwiftUI
import FuguePersistence

struct BackupRecoveryResult: Identifiable {
    let id = UUID()
    let summary: ImportSummary
    let newChatIDs: Set<UUID>

    var shouldOfferReview: Bool {
        summary.conversations > 0 || summary.memories > 0 || summary.memoryCollections > 0
    }

    var message: String {
        var lines = [summary.description]
        if summary.conversations > 0 {
            lines.append(String(localized: "本次新恢复的对话默认不使用个人记忆；如需使用，请逐个开启。", table: "BackupRecoveryMemory"))
        }
        if summary.memories > 0 || summary.memoryCollections > 0 {
            lines.append(String(localized: "恢复记忆不会立即发送给模型，也不会替你改变已有对话的记忆设置。", table: "BackupRecoveryMemory"))
        }
        return lines.joined(separator: "\n\n")
    }
}

struct BackupRecoveryMemoryReviewSheet: View {
    let result: BackupRecoveryResult
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink("管理个人长期记忆") { PersonalMemoryView() }
                } footer: {
                    Text("恢复记忆不会立即发送给模型，也不会替你改变已有对话的记忆设置。", tableName: "BackupRecoveryMemory")
                }
                let restored = conversations.filter { result.newChatIDs.contains($0.id) && !$0.isDeleted }
                if !restored.isEmpty {
                    Section {
                        ForEach(restored) { chat in
                            NavigationLink {
                                Form {
                                    ChatPersonalMemorySettingsSection(conversation: chat) { try context.save() }
                                }
                                .navigationTitle(chat.title)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: chat.title)
                                    Group {
                                        if chat.assistanceSettings.usePersonalMemory {
                                            Text("个人记忆已开启", tableName: "BackupRecoveryMemory")
                                        } else {
                                            Text("个人记忆已关闭", tableName: "BackupRecoveryMemory")
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("backup.memoryReview.chat." + chat.id.uuidString)
                        }
                    } header: {
                        Text("本次新恢复的对话", tableName: "BackupRecoveryMemory")
                    } footer: {
                        Text("本次新恢复的对话默认不使用个人记忆；如需使用，请逐个开启。", tableName: "BackupRecoveryMemory")
                    }
                }
            }
            .navigationTitle(Text("查看记忆设置", tableName: "BackupRecoveryMemory"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
