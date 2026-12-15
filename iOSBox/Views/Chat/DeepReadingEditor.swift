import SwiftData
import SwiftUI
import FugueLLM

typealias ReadingDraftAction = @MainActor @Sendable (ReadingDraftRequest) throws -> Void

extension EnvironmentValues {
    @Entry var prepareReadingDraft: ReadingDraftAction? = nil
}

extension ChatDetailView {
    var readingDraftAction: ReadingDraftAction? {
        guard !conversation.isGroupMode else { return nil }
        return { request in
            guard !conversation.isDeleted, !conversation.isGroupMode,
                  !AppLockController.shared.effectiveIsLocked(),
                  request.sources.allSatisfy({ ReadingClaimReport.allows($0, allowedBook: conversation.activeBookFriend?.bookID,
                                                                          chapterLimits: conversation.readingChapterLimits) })
            else { throw ChatMaterial.Failure.changed }
            try request.append(to: draft)
            if request.focused {
                requestOptions.historySelection = .question
                requestOptions.omitMemory = true
                requestOptions.omitKnowledge = true
                requestOptions.setSearch(false, draft: draft.text)
                draft.save()
            }
            if showsShelfReader {
                pendingReaderCoverDismissAction = focusReadingComposer
                showsShelfReader = false
            } else if sheetHandoff.active == .originalBook {
                dismissActiveSheet(then: focusReadingComposer)
            } else {
                focusReadingComposer()
            }
        }
    }
}

/// Prepare a local draft even when the reader is opened from the shelf without a chat.
struct DeepReadingEditor: View {
    let focus: DeepReadingFocus
    let throughChapter: Int?
    @Environment(\.prepareReadingDraft) private var prepareDraft
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var excerpts: DeepReadingFocus.Excerpts?
    @State private var digest: String?
    @State private var selected: DeepReadingTask = .guide
    @State private var edits: [DeepReadingTask: String] = [:]
    @State private var focused = false
    @State private var error: String?

    private var question: String {
        (edits[selected] ?? selected.prompt).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sources(_ excerpts: DeepReadingFocus.Excerpts) -> [ReadingCitation] {
        selected == .connect ? excerpts.main + excerpts.nearby : excerpts.main
    }

    var body: some View {
        NavigationStack {
            Form {
                if let excerpts {
                    Section {
                        Picker("阅读任务", selection: $selected) {
                            ForEach(DeepReadingTask.allCases, id: \.self) { task in
                                if task != .connect || !excerpts.nearby.isEmpty || excerpts.sampled {
                                    Text(verbatim: task.title).tag(task)
                                }
                            }
                        }
                        .accessibilityIdentifier("reading.task")
                        TextField("填写或修改问题", text: Binding(
                            get: { edits[selected] ?? selected.prompt },
                            set: { edits[selected] = $0 }
                        ), axis: .vertical)
                        .lineLimit(3...12)
                        .accessibilityIdentifier("reading.question")
                    } footer: {
                        Text("可在草稿中继续编辑，不会自动发送。")
                    }
                    Section {
                        ForEach(sources(excerpts), id: \.utf16Offset) { source in
                            Text(verbatim: source.excerpt).font(.callout).textSelection(.enabled)
                        }
                    } header: {
                        Text(verbatim: "《\(focus.title)》 · \(focus.section)")
                    } footer: {
                        if excerpts.sampled {
                            Text("长章节只取开头、中间和结尾各最多 400 字，空白片段已跳过。")
                        } else if selected == .connect {
                            Text("首段为所选原文，其后是同一章内的上下文，各最多 320 字。")
                        }
                    }
                    Section {
                        Toggle("要求仅依据所选原文作答", isOn: $focused)
                            .accessibilityIdentifier("reading.focused")
                    } footer: {
                        if focused && prepareDraft != nil {
                            Text("本次跳过对话历史、个人记忆、知识库和手动搜索。仍保留已有草稿、附件与角色设置，模型和工具可能补充其他信息。发送前请检查。")
                        }
                    }
                } else if error == nil { ProgressView() }
                if let error { Text(verbatim: error).foregroundStyle(DS.StatusText.error) }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("深度阅读")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(prepareDraft == nil ? String(localized: "新建草稿") : String(localized: "加入草稿")) {
                        prepare()
                    }
                    .disabled(excerpts == nil || question.isEmpty)
                    .accessibilityIdentifier("reading.prepareDraft")
                }
            }
        }
        .task(id: focus.id) {
            do {
                let key = try focus.digest(in: context, through: throughChapter)
                let value = try await focus.load(digest: key)
                try Task.checkCancellation()
                guard try focus.digest(in: context, through: throughChapter) == key else { throw ChatMaterial.Failure.changed }
                digest = key
                excerpts = value
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func prepare() {
        guard let excerpts, !question.isEmpty else { return }
        do {
            guard try focus.digest(in: context, through: throughChapter) == digest,
                  !AppLockController.shared.effectiveIsLocked() else { throw ChatMaterial.Failure.changed }
            let text = focused ? question + "\n\n" + String(localized: "仅根据我选中的原文回答。每个结论都请附上原句，原文未提及的请明确说明材料不足。") : question
            let request = ReadingDraftRequest(text: text, sources: sources(excerpts), focused: focused)
            if let prepareDraft {
                try prepareDraft(request)
                dismiss()
            } else {
                let chat = try request.create(in: context)
                dismiss()
                SystemEntryRouter.shared.routeSpotlight(conversationID: chat.id, messageID: nil)
            }
        } catch { self.error = error.localizedDescription }
    }
}
