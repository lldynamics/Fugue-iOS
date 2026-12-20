import SwiftUI
import UIKit
import FugueCore

extension MessageRowView {
    @ViewBuilder
    func userMessageContextMenu(meta: AssistanceMetadata) -> some View {
        Button {
            UIPasteboard.general.string = message.content
        } label: {
            Label("复制提问", systemImage: "doc.on.doc")
        }

        Button {
            actions.onPresentSheet?(.textSelection(id: UUID(), text: message.content, onQuote: nil))
        } label: {
            Label("选择文本", systemImage: "selection.pin.in.out")
        }

        if let onQuote = actions.onQuote {
            Button {
                onQuote(message.content)
            } label: {
                Label("引用追问", systemImage: "quote.opening")
            }
        }

        if let onEditAndResend = actions.onEditAndResend {
            Button {
                actions.onPresentSheet?(.editMessage(
                    id: UUID(),
                    initialText: message.content,
                    hasAttachments: !message.attachments.isEmpty,
                    onResend: onEditAndResend
                ))
            } label: {
                Label("编辑重发", systemImage: "pencil")
            }
        }

        userBookmarkMenuButton(meta: meta)
        toggleExcludeContextMenuButton(meta: meta)
        forkConversationMenuButton()
        userDeleteMenuButton()
    }

    @ViewBuilder
    private func toggleExcludeContextMenuButton(meta: AssistanceMetadata) -> some View {
        if let onToggleExcludeFromContext = actions.onToggleExcludeFromContext {
            Button {
                onToggleExcludeFromContext()
            } label: {
                Label(
                    meta.isExcludedFromContext ? String(localized: "恢复携带上下文") : String(localized: "移出上下文"),
                    systemImage: meta.isExcludedFromContext ? "eye" : "eye.slash"
                )
            }
        }
    }

    @ViewBuilder
    private func forkConversationMenuButton() -> some View {
        if let onForkConversation = actions.onForkConversation {
            Button {
                onForkConversation()
            } label: {
                Label("从此处分叉新对话", systemImage: "arrow.triangle.branch")
            }
        }
    }

    @ViewBuilder
    private func userBookmarkMenuButton(meta: AssistanceMetadata) -> some View {
        if let onToggleBookmark = actions.onToggleBookmark {
            Button {
                onToggleBookmark()
            } label: {
                Label(
                    meta.isBookmarked ? String(localized: "取消收藏") : String(localized: "收藏消息"),
                    systemImage: meta.isBookmarked ? "bookmark.slash" : "bookmark"
                )
            }
        }
    }

    @ViewBuilder
    private func userDeleteMenuButton() -> some View {
        if let onDeleteMessage = actions.onDeleteMessage {
            Divider()
            Button(role: .destructive) {
                onDeleteMessage()
            } label: {
                Label("删除此条消息", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    func userActionButtons(meta: AssistanceMetadata, attachments: [MessageAttachment]) -> some View {
        if let onEditAndResend = actions.onEditAndResend, (!message.content.isEmpty || !attachments.isEmpty) {
            Button {
                actions.onPresentSheet?(.editMessage(
                    id: UUID(),
                    initialText: message.content,
                    hasAttachments: !attachments.isEmpty,
                    onResend: onEditAndResend
                ))
            } label: {
                Label("编辑重发", systemImage: "pencil")
                    .font(.footnote)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .frame(minWidth: DS.TouchTarget.minimum + 2, minHeight: DS.TouchTarget.minimum + 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
        }

        if actions.onQuote != nil || actions.onDeleteMessage != nil {
            Menu {
                if let onQuote = actions.onQuote, !message.content.isEmpty {
                    Button {
                        onQuote(message.content)
                    } label: {
                        Label("引用追问", systemImage: "quote.opening")
                    }
                }
                userBookmarkMenuButton(meta: meta)
                userDeleteMenuButton()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.footnote)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .frame(width: DS.TouchTarget.minimum + 2, height: DS.TouchTarget.minimum + 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("更多消息操作")
        }
    }

    @ViewBuilder
    func assistantFooter(
        meta: AssistanceMetadata,
        totalRevisions: Int,
        currentRevision: Int,
        canCheckClaim: Bool
    ) -> some View {
        let exportSpeaker = meta.groupSpeakerDisplayTitle
            ?? (message.modelDisplayName.isEmpty ? String(localized: "AI 助手") : message.modelDisplayName)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if !message.content.isEmpty {
                    Button {
                        UIPasteboard.general.string = PlainTextFormatter.format(message.content)
                        triggerCopiedToast(String(localized: "已复制纯文本"))
                    } label: {
                        Label(copiedToastText == nil ? "复制" : "已复制",
                              systemImage: copiedToastText == nil ? "doc.on.doc" : "checkmark")
                            .labelStyle(.iconOnly)
                            .font(.footnote.weight(.medium))
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityLabel("复制纯文本")
                    .accessibilityValue(Text(verbatim: copiedToastText ?? ""))
                    .accessibilityIdentifier("reply.copy")
                }

                if let quote = actions.onQuote, !message.content.isEmpty {
                    Button { quote(inlineSelection.text ?? message.content) } label: {
                        replyActionLabel("追问", icon: "quote.opening")
                            .foregroundStyle(preferences.accentTheme.readableText)
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .onDrag {
                        let snippet = inlineSelection.text ?? message.content
                        let speaker = message.modelDisplayName.isEmpty ? nil : message.modelDisplayName
                        return CrossWindowDragPayload.quotedReply(text: snippet, speaker: speaker,
                        origin: message.conversation.map { .message(conversationID: $0.id, messageID: message.id) }).makeItemProvider()
                    }
                    .accessibilityLabel("引用追问")
                    .accessibilityIdentifier("reply.followUp")
                    .contextMenu {
                        Button("选择文本") {
                            actions.onPresentSheet?(.textSelection(id: UUID(), text: message.content, onQuote: actions.onQuote))
                        }
                    }
                }
                Menu {
                    if canCheckClaim {
                        Button("逐条核对出处") {
                            actions.onPresentSheet?(.claimCheck(
                                id: UUID(),
                                message: message,
                                text: inlineSelection.text ?? message.content,
                                version: .init(message),
                                sources: resolvedClaimSources(),
                                onOpenCitation: actions.onOpenCitation
                            ))
                        }
                    }
                    if !message.content.isEmpty {
                        if let mark = actions.onMarkStageConclusion {
                            Button("标记为阶段结论") { mark(inlineSelection.text) }
                                .accessibilityIdentifier("reply.stageConclusion")
                        }
                        Button("用这段练习") {
                            let origin = message.conversation.map { QuoteOrigin.message(conversationID: $0.id, messageID: message.id) }
                            actions.onPresentSheet?(.practiceMaterial(LearningMaterial(
                                text: inlineSelection.text ?? message.content,
                                sourceTitle: message.conversation?.title ?? exportSpeaker,
                                origin: origin
                            )))
                        }
                        .accessibilityIdentifier("reply.practiceMaterial")
                        Button("成果文档") {
                            actions.onPresentSheet?(.workDocument(
                                WorkDocument(
                                    title: message.conversation?.title ?? exportSpeaker,
                                    body: inlineSelection.text ?? message.content,
                                    projectID: message.conversation?.assistanceSettings.project?.id
                                ),
                                message: message
                            ))
                        }
                        Button("选择会议待办") { actions.onPresentSheet?(.meetingReminders(message)) }
                    }
                    Button("在本机处理选文") {
                        actions.onPresentSheet?(.workshop(id: UUID(), text: inlineSelection.text ?? message.content))
                    }
                    // Frequent, non-destructive actions sit in one compact row at the top of the menu.
                    if !message.content.isEmpty || actions.onToggleBookmark != nil {
                        ControlGroup {
                            if !message.content.isEmpty {
                                MessageSpeakMenuButton(
                                    messageID: message.id,
                                    text: message.content,
                                    personaID: meta.groupMemberID,
                                    onToggleSpeak: actions.onToggleSpeak
                                )
                            }
                            if let onToggleBookmark = actions.onToggleBookmark {
                                Button {
                                    onToggleBookmark()
                                } label: {
                                    Label(
                                        meta.isBookmarked ? String(localized: "取消收藏") : String(localized: "收藏消息"),
                                        systemImage: meta.isBookmarked ? "bookmark.slash" : "bookmark"
                                    )
                                }
                            }
                            if !message.content.isEmpty {
                                Button {
                                    actions.onPresentSheet?(.textSelection(id: UUID(), text: message.content, onQuote: actions.onQuote))
                                } label: {
                                    Label("选择文本", systemImage: "selection.pin.in.out")
                                }
                            }
                        }
                        .controlGroupStyle(.compactMenu)
                    }

                    Section {
                        if let retry = actions.onRegenerate {
                            regenerateMenu(retry)
                        }
                        Button("回复详情") { showReplyDetails = true }
                            .accessibilityIdentifier("reply.details")
                    }

                    if !message.content.isEmpty {
                        Section {
                            Button {
                                UIPasteboard.general.string = message.content
                                triggerCopiedToast(String(localized: "已复制 Markdown"))
                            } label: {
                                Label("复制 Markdown 原文", systemImage: "doc.on.doc")
                            }
                            Button {
                                exportSinglePDF(speaker: exportSpeaker)
                            } label: {
                                Label("导出 PDF 文档", systemImage: "doc.richtext")
                            }
                        }
                    }

                    Section {
                        forkConversationMenuButton()
                        toggleExcludeContextMenuButton(meta: meta)
                    }

                    if let onDeleteMessage = actions.onDeleteMessage {
                        Section {
                            Button(role: .destructive) {
                                onDeleteMessage()
                            } label: {
                                Label("删除此条消息", systemImage: "trash")
                            }
                        }
                    }
                } label: {
                    Label("更多", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .font(.footnote.weight(.medium))
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .hoverEffect(.highlight)
                .accessibilityLabel("更多消息操作")
                .accessibilityIdentifier("reply.more")
            }
            .foregroundStyle(DS.Surface.inkSecondary)

            if showReplyDetails { replyDetails }
            if totalRevisions > 1, let select = actions.onSelectRevision {
                branchPager(current: currentRevision, total: totalRevisions,
                            onPrev: { select(currentRevision - 1) },
                            onNext: { select(currentRevision + 1) })
            }
        }
        .padding(.top, 2)
    }

    var replySelectionContext: ReplySelectionContext? {
        guard !message.isStreaming, let quote = actions.onQuote else { return nil }
        return ReplySelectionContext(selection: inlineSelection, quote: quote)
    }

    func regenerateMenu(_ onRegenerate: @escaping () -> Void) -> some View {
        Menu {
            Button {
                onRegenerate()
            } label: {
                Label(
                    String(localized: "使用原模型重答 (\(message.modelDisplayName))"),
                    systemImage: "arrow.clockwise"
                )
            }
            if let onRegenerateWithCurrentModel = actions.onRegenerateWithCurrentModel {
                Button {
                    onRegenerateWithCurrentModel()
                } label: {
                    Label("使用当前所选模型重答", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            if let onRegenerateWithOverride = actions.onRegenerateWithOverride, !availableRegenerationTargets.isEmpty {
                let others = availableRegenerationTargets.filter {
                    $0.modelID != message.modelID || $0.providerID != message.providerID
                }
                if !others.isEmpty {
                    Menu("换用其他模型重答此条") {
                        ForEach(others) { target in
                            Button("\(target.providerName) · \(target.modelDisplayName)") {
                                onRegenerateWithOverride(target)
                            }
                        }
                    }
                }
            }
        } label: {
            Label("重答", systemImage: "arrow.clockwise")
        }
        .accessibilityIdentifier("reply.regenerate")
    }

    func replyActionLabel(_ title: LocalizedStringKey, icon: String) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(title, systemImage: icon).fixedSize()
            Text(title).fixedSize()
            Image(systemName: icon).accessibilityLabel(Text(title))
        }
        .font(.footnote.weight(.medium))
        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    func branchPager(
        current: Int,
        total: Int,
        onPrev: @escaping () -> Void,
        onNext: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 2) {
            Button(action: onPrev) {
                Image(systemName: "chevron.backward")
                    .font(.caption2.weight(.bold))
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .disabled(current <= 0)
            .accessibilityLabel("上一版本")

            Text("\(current + 1)/\(total)")
                .font(.caption2.monospacedDigit())

            Button(action: onNext) {
                Image(systemName: "chevron.forward")
                    .font(.caption2.weight(.bold))
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .disabled(current + 1 >= total)
            .accessibilityLabel("下一版本")
        }
        .foregroundStyle(DS.Surface.inkSecondary)
        .padding(.horizontal, 4)
        .background(DS.Surface.neutralChipFill, in: Capsule())
    }

    var replyDetails: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Text("回复详情").fontWeight(.semibold)
                Spacer()
                Button { showReplyDetails = false } label: {
                    Text("收起")
                        .foregroundStyle(preferences.accentTheme.readableText)
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("reply.details.close")
            }
            if !message.providerName.isEmpty { LabeledContent("服务商", value: message.providerName) }
            let model = message.modelDisplayName.isEmpty ? message.modelID : message.modelDisplayName
            LabeledContent("模型", value: model.isEmpty ? "—" : model)
                .accessibilityIdentifier("reply.details.model")
            LabeledContent("时间", value: message.createdAt.formatted())
            if let input = message.promptTokens { LabeledContent("已知输入 Token", value: input.formatted()) }
            if let output = message.completionTokens { LabeledContent("已知输出 Token", value: output.formatted()) }
            if let cached = message.cachedTokens { LabeledContent("缓存命中 Token", value: cached.formatted()) }
            if let ms = message.latestRequest?.firstOutputMs { LabeledContent("首段输出", value: RequestLedger.seconds(ms)) }
            if let ms = message.latencyMs { LabeledContent("总耗时", value: RequestLedger.seconds(ms)) }
            if let speed = message.latestRequest?.tokensPerSecond {
                LabeledContent("输出速率（估算）", value: String(format: "%.1f tok/s", speed))
            }
            let toolCalls = message.assistanceMetadata.toolCalls
            if !toolCalls.isEmpty {
                let durations = toolCalls.compactMap(\.durationMs)
                let summary: String = durations.isEmpty
                    ? String(localized: "\(toolCalls.count) 次")
                    : String(localized: "\(toolCalls.count) 次 · \(ToolCallRecord.formattedDuration(durations.reduce(0, +)))")
                LabeledContent("工具调用", value: summary)
                Button {
                    actions.onPresentSheet?(.toolTimeline(
                        message: message,
                        selectedCallID: nil,
                        onRegenerate: actions.onRegenerate
                    ))
                } label: {
                    Label("查看工具时间线", systemImage: "wrench.and.screwdriver")
                        .foregroundStyle(preferences.accentTheme.readableText)
                }
                .accessibilityIdentifier("reply.details.toolTimeline")
            }
        }
        .font(.footnote)
        .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.subtle, padding: DS.Spacing.md)
    }
}

/// Isolates observation of `SpeechService.speakingMessageID` to this single button so toggling
/// TTS playback does not invalidate every message row in the conversation timeline.
private struct MessageSpeakMenuButton: View {
    let messageID: UUID
    let text: String
    let personaID: UUID?
    let onToggleSpeak: (() -> Void)?

    @State private var speech = SpeechService.shared

    var body: some View {
        let isSpeaking = speech.speakingMessageID == messageID
        Button {
            if let onToggleSpeak {
                onToggleSpeak()
            } else {
                speech.toggleSpeaking(messageID: messageID, text: text, personaID: personaID)
            }
        } label: {
            Label(
                isSpeaking ? String(localized: "停止朗读") : String(localized: "朗读回复"),
                systemImage: isSpeaking ? "stop.fill" : "speaker.wave.2"
            )
        }
    }
}
