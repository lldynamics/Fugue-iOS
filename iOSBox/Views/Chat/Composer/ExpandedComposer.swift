import SwiftUI

/// Edits the same unsent draft as the compact composer. There is no second
/// copy of either the text or its quotes that could replace newer edits on exit.
struct ExpandedComposer: View {
    @Bindable var draft: ChatDraftState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                if !draft.attachments.isEmpty || !draft.materials.isEmpty {
                    Text("附有 \(draft.attachments.count) 个附件、\(draft.materials.count) 条引用")
                        .font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                }
                TextEditor(text: $draft.text)
                    .scrollContentBackground(.hidden)
                    .font(.body)
                    .lineSpacing(4)
                    .focused($focused)
                    .disabled(!draft.isLoaded || draft.isDeleted)
                    .accessibilityLabel("编辑问题")
                    .accessibilityIdentifier("chatComposer.fullText")
                if let error = draft.persistenceError {
                    Text(verbatim: error).font(.footnote).foregroundStyle(DS.StatusText.error)
                } else {
                    HStack {
                        Text(draft.isSaved ? "草稿已保存在本机" : "正在保存草稿…")
                        Spacer()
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
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { draft.save(); dismiss() }
                        .accessibilityIdentifier("chatComposer.collapse")
                }
            }
            .onAppear { focused = true }
            .onChange(of: draft.text) { draft.scheduleAutosave() }
            .onChange(of: draft.isDeleted) { if draft.isDeleted { dismiss() } }
            .onChange(of: scenePhase) { if scenePhase != .active { draft.flushForTransition() } }
            .onDisappear { draft.flushForTransition() }
        }
    }
}
