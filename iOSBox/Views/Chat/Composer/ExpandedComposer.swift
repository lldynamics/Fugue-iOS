import SwiftUI
import FugueCore

/// Edits the same unsent draft as the compact composer. There is no second
/// copy of either the text or its quotes that could replace newer edits on exit.
struct ExpandedComposer: View {
    @Bindable var draft: ChatDraftState
    let target: ResolvedModelTarget?
    var canSendDirectly: Bool = false
    var onInsertContextDivider: (() -> Void)? = nil
    var onSend: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppEnvironment.self) private var injectedEnvironment: AppEnvironment?
    @FocusState private var focused: Bool
    @State private var slashSelectionIndex = 0
    @State private var dismissedSlashText: String?

    private var speech: SpeechService { injectedEnvironment?.speech ?? .shared }
    private var theme: DS.AccentTheme { (injectedEnvironment?.preferences ?? .shared).accentTheme }

    private var showSlashPopover: Bool {
        let t = draft.text
        guard dismissedSlashText != t else { return false }
        return SlashPromptCommand.isCommandQuery(t)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                if !draft.attachments.isEmpty || !draft.materials.isEmpty {
                    Text("附有 \(draft.attachments.count) 个附件、\(draft.materials.count) 条引用")
                        .font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                }
                if showSlashPopover {
                    SlashCommandPopover(
                        query: draft.text,
                        selectedIndex: slashSelectionIndex
                    ) { cmd in
                        applySlashCommand(cmd)
                    }
                }
                TextEditor(text: Binding(
                    get: { draft.text },
                    set: { newValue in
                        guard newValue != draft.text else { return }
                        speech.stopDictationIfActive()
                        draft.text = newValue
                    }
                ))
                    .scrollContentBackground(.hidden)
                    .font(.body)
                    .lineSpacing(4)
                    .focused($focused)
                    .disabled(!draft.isLoaded || draft.isDeleted)
                    .onKeyPress(keys: [.upArrow, .downArrow, .escape, .return], phases: .down) { press in
                        handleKeyPress(press)
                    }
                    .accessibilityLabel("编辑问题")
                    .accessibilityIdentifier("chatComposer.fullText")
                if let error = draft.persistenceError {
                    Text(verbatim: error).font(.footnote).foregroundStyle(DS.StatusText.error)
                } else {
                    HStack(spacing: DS.Spacing.sm) {
                        Button {
                            if speech.isRecording {
                                speech.stopDictation()
                            } else {
                                speech.startDictation(onTranscript: ComposerBarView.dictationHandler(for: draft, speech: speech))
                            }
                        } label: {
                            Image(systemName: speech.isRecording ? "mic.fill" : "mic")
                                .font(.body.weight(.medium))
                                .foregroundStyle(speech.isRecording ? DS.StatusText.error : theme.readableText)
                                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!draft.isLoaded || draft.isDeleted)
                        .accessibilityLabel(speech.isRecording ? Text("停止语音输入") : Text("语音输入"))
                        .accessibilityIdentifier("chatComposer.expanded.voice")

                        Text(draft.isSaved ? "草稿已保存在本机" : "正在保存草稿…")
                            .lineLimit(1)
                        Spacer(minLength: DS.Spacing.xs)
                        Text("\(draft.text.count) 字").monospacedDigit()
                    }.font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                }
            }
            .padding(.horizontal, DS.Spacing.lg)
            .padding(.bottom, DS.Spacing.md)
            .frame(maxWidth: 800)
            .navigationTitle("全屏编辑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                let showsSend = onSend != nil && canSendDirectly
                ToolbarItem(placement: showsSend ? .cancellationAction : .confirmationAction) {
                    Button("完成") {
                        speech.stopDictationIfActive()
                        draft.save()
                        dismiss()
                    }
                    .accessibilityIdentifier("chatComposer.collapse")
                }
                if let onSend, canSendDirectly {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("发送") {
                            speech.stopDictationIfActive()
                            draft.save()
                            onSend()
                            dismiss()
                        }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!draft.canSend)
                        .accessibilityIdentifier("chatComposer.expanded.send")
                    }
                }
            }
            .onAppear { focused = true }
            .onChange(of: draft.text) { _, newText in
                slashSelectionIndex = 0
                if dismissedSlashText != newText { dismissedSlashText = nil }
                draft.scheduleAutosave()
            }
            .onChange(of: draft.isDeleted) { if draft.isDeleted { dismiss() } }
            .onChange(of: scenePhase) { if scenePhase != .active { draft.flushForTransition() } }
            .onDisappear {
                speech.stopDictationIfActive()
                draft.flushForTransition()
            }
        }
    }

    private func applySlashCommand(_ cmd: SlashPromptCommand) {
        if cmd.id == "clear-context" {
            draft.text = ""
            onInsertContextDivider?()
            dismiss()
        } else {
            draft.text = PromptTemplateEngine.render(cmd.templatePrefix, target: target)
        }
        slashSelectionIndex = 0
        dismissedSlashText = nil
        AppPreferences.shared.triggerSelectionHaptic()
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isEmpty, showSlashPopover else { return .ignored }
        let matches = SlashCommandPopover.matches(for: draft.text)
        guard !matches.isEmpty else { return .ignored }
        switch press.key {
        case .downArrow:
            slashSelectionIndex = ComposerPopoverNavigation.step(current: slashSelectionIndex, delta: 1, count: matches.count)
            return .handled
        case .upArrow:
            slashSelectionIndex = ComposerPopoverNavigation.step(current: slashSelectionIndex, delta: -1, count: matches.count)
            return .handled
        case .escape:
            dismissedSlashText = draft.text
            return .handled
        case .return:
            let idx = ComposerPopoverNavigation.clamped(slashSelectionIndex, count: matches.count)
            applySlashCommand(matches[idx])
            return .handled
        default:
            return .ignored
        }
    }
}
