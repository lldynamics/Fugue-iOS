import SwiftUI
import UIKit

extension MessageRowView {
    @ViewBuilder
    func userMessageContextMenu(meta: AssistanceMetadata) -> some View {
        Button("存入盲测题库") { workshop = .init(mode: .blind, text: message.content) }
        Button {
            UIPasteboard.general.string = message.content
        } label: {
            Label("复制提问", systemImage: "doc.on.doc")
        }

        Button {
            showTextSelectionSheet = true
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

        if actions.onEditAndResend != nil {
            Button {
                editDraftText = message.content
                showEditSheet = true
            } label: {
                Label("编辑重发", systemImage: "pencil")
            }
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

        if let onForkConversation = actions.onForkConversation {
            Button {
                onForkConversation()
            } label: {
                Label("从此处分叉新对话", systemImage: "arrow.triangle.branch")
            }
        }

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
        if actions.onEditAndResend != nil && (!message.content.isEmpty || !attachments.isEmpty) {
            Button {
                editDraftText = message.content
                showEditSheet = true
            } label: {
                Label("编辑重发", systemImage: "pencil")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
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
                if let onDeleteMessage = actions.onDeleteMessage {
                    Divider()
                    Button(role: .destructive) {
                        onDeleteMessage()
                    } label: {
                        Label("删除此条消息", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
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
        isSpeaking: Bool,
        groupPersona: String?, canCheckClaim: Bool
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
                        replyActionLabel(copiedToastText == nil ? "复制" : "已复制",
                                         icon: copiedToastText == nil ? "doc.on.doc" : "checkmark")
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityLabel("复制纯文本")
                    .accessibilityIdentifier("reply.copy")
                }

                if (prioritizesFollowUp || showsPadExpandedActions), let quote = actions.onQuote, !message.content.isEmpty {
                    Button { quote(inlineSelection.text ?? message.content) } label: {
                        replyActionLabel("追问", icon: "quote.opening")
                            .foregroundStyle(preferences.accentTheme.readableText)
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .onDrag {
                        let snippet = inlineSelection.text ?? message.content
                        let speaker = message.modelDisplayName.isEmpty ? nil : message.modelDisplayName
                        return CrossWindowDragPayload.quotedReply(text: snippet, speaker: speaker).makeItemProvider()
                    }
                    .accessibilityLabel("引用追问")
                    .accessibilityIdentifier("reply.followUp")
                    .contextMenu {
                        Button("选择文本") { showTextSelectionSheet = true }
                    }
                }
                if !prioritizesFollowUp, let retry = actions.onRegenerate {
                    regenerateMenu(retry, groupPersona: groupPersona)
                        .hoverEffect(.highlight)
                }

                if showsPadExpandedActions, let onToggleBookmark = actions.onToggleBookmark {
                    Button(action: onToggleBookmark) {
                        Image(systemName: meta.isBookmarked ? "bookmark.fill" : "bookmark")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(meta.isBookmarked ? DS.StatusText.warning : .secondary)
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityLabel(meta.isBookmarked ? String(localized: "取消收藏") : String(localized: "收藏消息"))
                    .accessibilityIdentifier("reply.bookmark")
                }

                let hasSecondaryActions = !message.content.isEmpty || actions.onQuote != nil || actions.onToggleBookmark != nil || actions.onForkConversation != nil || actions.onToggleExcludeFromContext != nil || actions.onDeleteMessage != nil
                if hasSecondaryActions || (prioritizesFollowUp && actions.onRegenerate != nil) {
                    Menu {
                        if canCheckClaim {
                            Button("逐条核对出处") { checkingClaim = .init(text: inlineSelection.text ?? message.content, version: .init(message)) }
                        }
                        Button("在本机处理选文") { workshop = .init(mode: .local, text: inlineSelection.text ?? message.content) }
                        // Frequent, non-destructive actions sit in one compact row at the top of the menu.
                        if !message.content.isEmpty || actions.onToggleBookmark != nil {
                            ControlGroup {
                                if !message.content.isEmpty {
                                    Button {
                                        if let onToggleSpeak = actions.onToggleSpeak {
                                            onToggleSpeak()
                                        } else {
                                            speech.toggleSpeaking(messageID: message.id, text: message.content, personaID: meta.groupMemberID)
                                        }
                                    } label: {
                                        Label(isSpeaking ? String(localized: "停止朗读") : String(localized: "朗读回复"),
                                              systemImage: isSpeaking ? "stop.fill" : "speaker.wave.2")
                                    }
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
                                        showTextSelectionSheet = true
                                    } label: {
                                        Label("选择文本", systemImage: "selection.pin.in.out")
                                    }
                                }
                            }
                            .controlGroupStyle(.compactMenu)
                        }

                        Section {
                            if prioritizesFollowUp, let retry = actions.onRegenerate {
                                regenerateMenu(retry, groupPersona: groupPersona)
                            }
                            if !message.content.isEmpty, !message.isStreaming, let onContinueGeneration = actions.onContinueGeneration {
                                Button {
                                    onContinueGeneration()
                                } label: {
                                    Label("从末尾继续生成", systemImage: "text.append")
                                }
                            }
                            if !prioritizesFollowUp, let onQuote = actions.onQuote, !message.content.isEmpty {
                                Button {
                                    onQuote(message.content)
                                } label: {
                                    Label("引用追问", systemImage: "quote.opening")
                                }
                            }
                        }

                        if !message.content.isEmpty {
                            Section {
                                Button {
                                    UIPasteboard.general.string = message.content
                                    triggerCopiedToast(String(localized: "已复制 Markdown"))
                                } label: {
                                    Label("复制 Markdown 原文", systemImage: "doc.on.doc")
                                }
                                if !isCompactCard {
                                    Menu {
                                        Button {
                                            exportSinglePDF(speaker: exportSpeaker)
                                        } label: {
                                            Label("导出 PDF 文档", systemImage: "doc.richtext")
                                        }
                                        Button {
                                            exportSingleShareCard(speaker: exportSpeaker)
                                        } label: {
                                            Label("导出分享长图", systemImage: "photo")
                                        }
                                    } label: {
                                        Label("导出此回复", systemImage: "square.and.arrow.up")
                                    }
                                }
                            }
                        }

                        Section {
                            if let onForkConversation = actions.onForkConversation {
                                Button {
                                    onForkConversation()
                                } label: {
                                    Label("从此处分叉新对话", systemImage: "arrow.triangle.branch")
                                }
                            }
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
                        replyActionLabel("更多", icon: "ellipsis")
                    }
                    .hoverEffect(.highlight)
                    .accessibilityLabel("更多消息操作")
                    .accessibilityIdentifier("reply.more")
                }
            }
            .foregroundStyle(.secondary)

            if totalRevisions > 1 || message.completionTokens != nil || (message.latencyMs ?? 0) > 0
                || (message.latestRequest?.firstOutputMs ?? 0) > 0 || (message.cachedTokens ?? 0) > 0 {
                HStack {
                    if totalRevisions > 1, let onSelectRevision = actions.onSelectRevision {
                        branchPager(
                            current: currentRevision,
                            total: totalRevisions,
                            onPrev: {
                                if currentRevision > 0 {
                                    onSelectRevision(currentRevision - 1)
                                }
                            },
                            onNext: {
                                if currentRevision + 1 < totalRevisions {
                                    onSelectRevision(currentRevision + 1)
                                }
                            }
                        )
                    }
                    Spacer(minLength: 4)
                    metricsBadge
                }
            }
        }
        .padding(.top, 2)
    }

    var supportsInlineFollowUp: Bool {
        !isCompactCard && message.conversation?.isArenaMode != true && message.conversation?.isGroupMode != true
    }

    var prioritizesFollowUp: Bool {
        usesPhoneWorkspace && supportsInlineFollowUp
    }

    var showsPadExpandedActions: Bool {
        !usesPhoneWorkspace && !dynamicTypeSize.isAccessibilitySize && !isCompactCard
    }

    var replySelectionContext: ReplySelectionContext? {
        guard supportsInlineFollowUp, !message.isStreaming, let quote = actions.onQuote else { return nil }
        return ReplySelectionContext(selection: inlineSelection, quote: quote)
    }

    func regenerateMenu(_ onRegenerate: @escaping () -> Void, groupPersona: String?) -> some View {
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
            if let onRegenerateWithOverride = actions.onRegenerateWithOverride, !availableCompareTargets.isEmpty {
                let others = availableCompareTargets.filter {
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
            if !isCompactCard, let onCompareWithModel = actions.onCompareWithModel, !availableCompareTargets.isEmpty {
                let others = availableCompareTargets.filter {
                    $0.modelID != message.modelID || $0.providerID != message.providerID
                }
                if !others.isEmpty {
                    Menu("与另一模型并排对比") {
                        ForEach(others) { target in
                            Button("\(target.providerName) · \(target.modelDisplayName)") {
                                onCompareWithModel(target)
                            }
                        }
                    }
                }
            }
        } label: {
            if prioritizesFollowUp {
                Label("重答", systemImage: "arrow.clockwise")
            } else {
                replyActionLabel("重答", icon: "arrow.clockwise")
            }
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
                Image(systemName: "chevron.left")
                    .font(.caption2.weight(.bold))
                    .frame(minWidth: 32, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .disabled(current <= 0)
            .accessibilityLabel("上一版本")

            Text("\(current + 1)/\(total)")
                .font(.caption2.monospacedDigit())

            Button(action: onNext) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .frame(minWidth: 32, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .disabled(current + 1 >= total)
            .accessibilityLabel("下一版本")
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .background(DS.Surface.neutralChipFill, in: Capsule())
    }

    @ViewBuilder
    var metricsBadge: some View {
        let hasExtra = (message.latestRequest?.firstOutputMs ?? 0) > 0 || (message.cachedTokens ?? 0) > 0
        Button {
            if hasExtra {
                DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.18)) {
                    showExpandedMetrics.toggle()
                }
            }
        } label: {
            HStack(spacing: 5) {
                if showExpandedMetrics, let ttft = message.latestRequest?.firstOutputMs, ttft > 0 {
                    Text("首段 \(RequestLedger.seconds(ttft))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if let prompt = message.promptTokens, let comp = message.completionTokens {
                    Text("\(prompt + comp) tok")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if let comp = message.completionTokens {
                    Text("\(comp) tok")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if showExpandedMetrics, let cached = message.cachedTokens, cached > 0 {
                    Text("缓存 \(cached)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(DS.StatusText.success)
                } else if let cached = message.cachedTokens, cached > 0 {
                    Circle()
                        .fill(Color.green.opacity(0.8))
                        .frame(width: 5, height: 5)
                }

                if let ms = message.latencyMs, ms > 0 {
                    Text(String(format: "%.1fs", Double(ms) / 1000.0))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}
