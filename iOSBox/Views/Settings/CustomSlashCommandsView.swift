import SwiftUI

struct CustomSlashCommandsView: View {
    var onClose: (() -> Void)? = nil

    @State private var store = CustomSlashCommandStore.shared
    @State private var editingCommand: SlashPromptCommand?
    @State private var showingNewEditor = false

    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }

    var body: some View {
        List {
            Section {
                if store.commands.isEmpty {
                    ContentUnavailableView {
                        Label("还没有自定义斜杠指令", systemImage: "command")
                    } description: {
                        Text("在输入栏输入 / 即可快速调出常用提问模板，支持 {{date}}、{{model}} 等变量。")
                    } actions: {
                        Button("新建指令") { showingNewEditor = true }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("slashCommands.addEmpty")
                    }
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(store.commands) { cmd in
                        Button {
                            editingCommand = cmd
                        } label: {
                            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                                HStack(spacing: DS.Spacing.xs) {
                                    Text(verbatim: cmd.command)
                                        .font(.subheadline.monospaced().weight(.semibold))
                                        .foregroundStyle(theme.readableText)
                                    Text(verbatim: cmd.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                Text(verbatim: cmd.subtitle.isEmpty ? cmd.templatePrefix : cmd.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(DS.Surface.inkSecondary)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(DS.Surface.card)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                store.delete(id: cmd.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            } header: {
                Text("我的斜杠指令（\(store.commands.count)/\(CustomSlashCommandStore.maximumCount)）")
            } footer: {
                Text("输入栏键入 / 时，自定义指令会优先显示在内置指令上方。同名指令将覆盖内置模板。")
            }

            Section("内置指令预览") {
                ForEach(SlashPromptCommand.builtIns.prefix(6)) { cmd in
                    HStack(spacing: DS.Spacing.sm) {
                        Text(verbatim: cmd.command)
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(DS.Surface.inkSecondary)
                            .frame(minWidth: 84, alignment: .leading)
                        Text(verbatim: cmd.title)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                    }
                    .listRowBackground(DS.Surface.card)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle("自定义斜杠指令")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成", action: onClose)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingNewEditor = true
                } label: {
                    Label("新建指令", systemImage: "plus")
                }
                .disabled(store.commands.count >= CustomSlashCommandStore.maximumCount)
                .accessibilityIdentifier("slashCommands.add")
            }
        }
        .sheet(isPresented: $showingNewEditor) {
            CustomSlashCommandEditorSheet(existing: nil)
        }
        .sheet(item: $editingCommand) { cmd in
            CustomSlashCommandEditorSheet(existing: cmd)
        }
    }
}

private struct CustomSlashCommandEditorSheet: View {
    let existing: SlashPromptCommand?

    @Environment(\.dismiss) private var dismiss
    @State private var store = CustomSlashCommandStore.shared
    @State private var commandText: String
    @State private var titleText: String
    @State private var subtitleText: String
    @State private var templateText: String

    init(existing: SlashPromptCommand?) {
        self.existing = existing
        _commandText = State(initialValue: existing?.command ?? "/")
        _titleText = State(initialValue: existing?.title ?? "")
        _subtitleText = State(initialValue: existing?.subtitle ?? "")
        _templateText = State(initialValue: existing?.templatePrefix ?? "")
    }

    private var normalizedCommand: String? {
        guard let slug = SlashPromptCommand.normalizedCommand(commandText), slug != "/clear",
              !store.hasConflict(slug, excluding: existing?.id) else { return nil }
        return slug
    }

    private var canSave: Bool {
        normalizedCommand != nil
            && !titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !templateText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("指令触发词（如 /review-cn）", text: $commandText)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("slashCommandEditor.command")
                    TextField("指令名称（如 技术方案评审）", text: $titleText)
                        .accessibilityIdentifier("slashCommandEditor.title")
                    TextField("简短说明（可选）", text: $subtitleText)
                } header: {
                    Text("基本信息")
                } footer: {
                    if !commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && normalizedCommand == nil {
                        Text("触发词最多 24 个字符，不能重复、包含空格或额外斜杠，也不能使用 /clear。")
                            .foregroundStyle(DS.StatusText.warning)
                    }
                }

                Section {
                    TextEditor(text: $templateText)
                        .frame(minHeight: 140)
                        .accessibilityIdentifier("slashCommandEditor.template")

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DS.Spacing.xs) {
                            ForEach(PromptTemplateEngine.availableVariables) { variable in
                                Button {
                                    templateText += variable.token
                                } label: {
                                    Text(verbatim: "\(variable.label) \(variable.token)")
                                        .font(.caption2.monospaced())
                                        .padding(.horizontal, DS.Spacing.sm)
                                        .padding(.vertical, 6)
                                        .background(DS.Surface.subtle, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                } header: {
                    Text("模板正文")
                } footer: {
                    Text("选中该指令后会自动填充此正文，并在填入时自动替换日期、当前模型等变量。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle(existing == nil ? "新建斜杠指令" : "编辑斜杠指令")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard store.upsert(
                            id: existing?.id,
                            command: commandText,
                            title: titleText,
                            subtitle: subtitleText,
                            template: templateText
                        ) != nil else { return }
                        AppPreferences.shared.triggerSelectionHaptic()
                        dismiss()
                    }
                    .disabled(!canSave)
                    .accessibilityIdentifier("slashCommandEditor.save")
                }
            }
        }
    }
}
