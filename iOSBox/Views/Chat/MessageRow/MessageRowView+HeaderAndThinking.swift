import SwiftUI
import UIKit

extension MessageRowView {
    static func reasoningPrecedesBody(hasSpeaker: Bool, isStreaming: Bool, content: String) -> Bool {
        !hasSpeaker || (isStreaming && content.isEmpty)
    }

    // MARK: - Assistant Card

    var liveSlot: StreamingSlotState? {
        message.isStreaming ? (injectedAppEnvironment ?? .shared).sessionStore.slotState(for: message.id) : nil
    }

    var displayContent: String {
        liveSlot?.liveContent ?? message.content
    }

    var displayReasoning: String {
        liveSlot?.liveReasoning ?? message.reasoningContent
    }

    var displayThinkingDurationMs: Int? {
        liveSlot?.thinkingDurationMs ?? message.thinkingDurationMs
    }

    var assistantMessageView: some View {
        let currentContent = displayContent
        let currentReasoning = displayReasoning
        let meta = message.assistanceMetadataData != nil ? message.assistanceMetadata : AssistanceMetadata()
        let displayedToolCalls: [ToolCallRecord] = {
            if let live = liveSlot?.liveToolCalls, !live.isEmpty { return live }
            return meta.toolCalls
        }()
        let attachments = message.attachments
        let totalRevisions = meta.activeRevisionIndex == nil ? (meta.revisions.count + 1) : meta.revisions.count
        let currentRevision = meta.activeRevisionIndex ?? (totalRevisions - 1)
        let groupPersona = meta.groupSpeakerDisplayTitle
        let speaker = message.assistanceMetadataData == nil ? nil : meta.speakerByline(
            privateProfile: message.conversation?.assistanceSettings.privatePersona, accentHex: message.accentHex
        )
        let reasoningFirst = Self.reasoningPrecedesBody(
            hasSpeaker: speaker != nil, isStreaming: message.isStreaming, content: currentContent)
        let references = actions.onOpenCitation != nil && (meta.knowledgeEvidence != nil || meta.bookReply != nil)
            ? ReadingReferences(knowledge: meta.knowledgeEvidence, book: meta.bookReply, friend: message.conversation?.activeBookFriend,
                                limits: message.conversation?.readingChapterLimits ?? [:])
            : ReadingReferences()
        let claimSources = { () -> [ReadingCitation] in
            if !references.sources.isEmpty { return references.sources }
            guard message.isSynthesis, let group = message.comparisonGroupID, let conversation = message.conversation else { return [] }
            var sources: [ReadingCitation] = []
            for candidate in ArenaSynthesis.eligibleSources(in: conversation.messages, groupID: group) where candidate.parentMessageID == message.parentMessageID {
                let info = candidate.assistanceMetadata
                let refs = ReadingReferences(knowledge: info.knowledgeEvidence, book: info.bookReply,
                                             friend: conversation.activeBookFriend, limits: conversation.readingChapterLimits)
                for source in refs.sources where !sources.contains(where: { $0.volumeID == source.volumeID && $0.excerpt == source.excerpt }) {
                    sources.append(source)
                }
            }
            return sources
        }
        let bodyText = MarkdownContentView(text: currentContent, isStreaming: message.isStreaming,
                                           references: references, onOpenCitation: actions.onOpenCitation,
                                           replySelection: replySelectionContext)

        return VStack(alignment: .leading, spacing: speaker != nil ? DS.Spacing.sm : 10) {
            assistantHeader(meta: meta, speaker: speaker)
                .contextMenu {
                    if !message.isStreaming {
                        if let onRegenerate = actions.onRegenerate {
                            Button(action: onRegenerate) {
                                Label(
                                    String(localized: "使用原模型重答 (\(message.modelDisplayName))"),
                                    systemImage: "arrow.clockwise"
                                )
                            }
                        }
                        if let onRegenerateWithCurrentModel = actions.onRegenerateWithCurrentModel {
                            Button(action: onRegenerateWithCurrentModel) {
                                Label("使用当前所选模型重答", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        if !message.content.isEmpty {
                            Button {
                                UIPasteboard.general.string = message.content
                                triggerCopiedToast(String(localized: "已复制 Markdown"))
                            } label: {
                                Label("复制 Markdown 原文", systemImage: "doc.plaintext")
                            }
                        }
                        Button {
                            showReplyDetails = true
                        } label: {
                            Label("回复详情", systemImage: "info.circle")
                        }
                        if let onForkConversation = actions.onForkConversation {
                            Button(action: onForkConversation) {
                                Label("从此处分叉新对话", systemImage: "arrow.triangle.branch")
                            }
                        }
                    }
                }
                .onDrag {
                    guard !currentContent.isEmpty else { return NSItemProvider() }
                    let speakerLabel = speaker?.label ?? (message.modelDisplayName.isEmpty ? nil : message.modelDisplayName)
                    return CrossWindowDragPayload.quotedReply(text: currentContent, speaker: speakerLabel,
                        origin: message.conversation.map { .message(conversationID: $0.id, messageID: message.id) }).makeItemProvider()
                }
            if speaker == nil, meta.isPersonaSimulation, meta.bookReply == nil {
                Label("AI 模拟", systemImage: "person.crop.circle").font(.footnote)
            }

            if speaker == nil, message.assistanceMetadataData != nil {
                AssistanceEvidenceView(metadata: meta, message: message, showsKnowledge: actions.onOpenCitation == nil)
            }

            if speaker == nil, !displayedToolCalls.isEmpty {
                toolTimelineCard(displayedToolCalls)
            }

            if reasoningFirst {
                reasoningCard
            }

            if !attachments.isEmpty {
                attachmentGrid(attachments, alignment: .leading)
            }

            if let replyExcerpt = meta.groupReplyToExcerpt, !replyExcerpt.isEmpty {
                HStack(spacing: DS.Spacing.xs) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color(hex: message.accentHex).opacity(0.65))
                        .frame(width: 2.5)
                    Text(
                        meta.groupReplyToSpeaker.map { String(localized: "回复 \($0)：\(replyExcerpt)") }
                            ?? replyExcerpt
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                }
                .padding(.horizontal, DS.Spacing.sm)
                .padding(.vertical, 5)
                .background(DS.Surface.neutralChipFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            if !currentContent.isEmpty {
                if (isReading && horizontalSizeClass == .regular) || speaker != nil {
                    bodyText
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                                .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                        )
                        .opacity(meta.isExcludedFromContext ? 0.65 : 1.0)
                } else {
                    bodyText
                        .opacity(meta.isExcludedFromContext ? 0.65 : 1.0)
                }
            } else if message.isStreaming && currentReasoning.isEmpty && attachments.isEmpty {
                let hasActiveTool = displayedToolCalls.contains { $0.effectiveStatus.isActive }
                if !hasActiveTool {
                    let loadingLabel: String = {
                        if !displayedToolCalls.isEmpty {
                            return String(localized: "正在整理工具结果…")
                        }
                        if meta.requestedSearchQuery != nil && meta.search == nil {
                            return String(localized: "正在搜索网页…")
                        }
                        return groupPersona != nil ? String(localized: "正在组织发言…") : String(localized: "正在连接模型生成回复…")
                    }()
                    HStack(spacing: DS.Spacing.sm) {
                        ProgressView()
                            .controlSize(.small)
                        Text(loadingLabel)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, DS.Spacing.xxs)
                }
            }

            // Keep a reliable route to saved evidence even when markers render as code or ordinary links.
            if let open = actions.onOpenCitation, !references.sources.isEmpty {
                ReadingEvidenceSources(references: references, reply: message.isStreaming ? nil : currentContent, open: open)
            }

            if speaker != nil {
                if message.assistanceMetadataData != nil {
                    AssistanceEvidenceView(metadata: meta, message: message, showsKnowledge: actions.onOpenCitation == nil)
                }
                if !displayedToolCalls.isEmpty {
                    toolTimelineCard(displayedToolCalls)
                }
                if !reasoningFirst { reasoningCard }
            }

            if let samples = meta.personaExcerpts, !samples.isEmpty {
                DisclosureGroup("本次参考的人物资料") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(samples.enumerated()), id: \.offset) { _, sample in
                            Text(verbatim: sample.source).font(.footnote.bold())
                            Text(verbatim: sample.excerpt).font(.callout).textSelection(.enabled)
                        }
                    }
                }
            }
            if let book = meta.bookReply, actions.onOpenCitation == nil || message.conversation?.activeBookFriend == nil {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(book.excerpts) { part in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: part.chapter).fontWeight(.semibold)
                                Text(verbatim: part.text).textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, DS.Spacing.xxs)
                } label: {
                    Label("本次参考 · 《\(book.title)》", systemImage: "book")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if meta.groupAskedHost && !message.isStreaming {
                DSBadge(
                    text: String(localized: "向你抛出了问题，等你拍板回应"),
                    icon: "mic.fill",
                    style: .accent(preferences.accentTheme)
                )
            }

            if !meta.groupReactions.isEmpty {
                groupReactionsStrip(meta.groupReactions)
            }

            if !message.isStreaming, !message.content.isEmpty, let reason = message.finishReasonValue {
                VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                    Label(reason.userNotice, systemImage: reason == .length ? "scissors" : "shield.lefthalf.filled")
                        .font(.caption)
                        .foregroundStyle(DS.StatusText.warning)

                    if reason == .length, let onContinueGeneration = actions.onContinueGeneration {
                        Button {
                            onContinueGeneration()
                        } label: {
                            Label("继续生成", systemImage: "text.append")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, DS.Spacing.sm)
                .padding(.vertical, DS.Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DS.StatusText.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            if let err = message.errorMessage, !err.isEmpty {
                let canContinueFromInterruption = !message.content.isEmpty && actions.onContinueGeneration != nil
                HStack(alignment: .top, spacing: DS.Spacing.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DS.StatusText.warning)
                    VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                        if canContinueFromInterruption {
                            Text("已保留已生成内容，可从断点续写或重新请求。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: DS.Spacing.sm) {
                            if canContinueFromInterruption, let onContinueGeneration = actions.onContinueGeneration {
                                Button {
                                    onContinueGeneration()
                                } label: {
                                    Label("从断句处继续", systemImage: "text.append")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                            }
                            if let onRegenerate = actions.onRegenerate {
                                if canContinueFromInterruption {
                                    Button("重试请求") {
                                        onRegenerate()
                                    }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                } else {
                                    Button("重试请求") {
                                        onRegenerate()
                                    }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                }
                .padding(DS.Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DS.StatusText.warning.opacity(0.11), in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            if !message.isStreaming, !message.content.isEmpty,
               meta.claimChecks?.isEmpty == false || meta.revisions.contains(where: { $0.claimChecks?.isEmpty == false }) {
                let latest = ReadingClaimReport.latest(meta.claimChecks,
                    allowedBook: message.conversation?.activeBookFriend?.bookID,
                    chapterLimits: message.conversation?.readingChapterLimits ?? [:])
                Button {
                    actions.onPresentSheet?(.claimCheck(
                        id: UUID(),
                        message: message,
                        text: message.content,
                        version: .init(message),
                        sources: claimSources(),
                        onOpenCitation: actions.onOpenCitation
                    ))
                } label: {
                    if let latest {
                        Label(latest.summary, systemImage: latest.needsReview ? "exclamationmark.triangle" : "text.badge.checkmark")
                            .multilineTextAlignment(.leading)
                            .foregroundStyle(latest.needsReview ? DS.StatusText.warning : DS.Surface.inkSecondary)
                    } else {
                        Label("本版出处待核对", systemImage: "text.badge.checkmark")
                    }
                }.font(.footnote).accessibilityIdentifier("reply.claimRecords")
            }
            if !message.isStreaming, MeetingActionItem.hasActionList(message.content) {
                Button { actions.onPresentSheet?(.meetingReminders(message)) } label: {
                    Label("选择会议待办", systemImage: "checklist")
                }
                .accessibilityIdentifier("reply.meetingReminders")
            }
            if !message.isStreaming && (!message.content.isEmpty || !attachments.isEmpty || message.errorMessage != nil) {
                let canStage = replyTextReserve?.hasPrepared == true && totalRevisions == 1 &&
                    !dynamicTypeSize.isAccessibilitySize && !UIAccessibility.isVoiceOverRunning &&
                    !UIAccessibility.isSwitchControlRunning
                ReplyActionSlot(staged: canStage) {
                    assistantFooter(
                        meta: meta,
                        totalRevisions: totalRevisions,
                        currentRevision: currentRevision,
                        canCheckClaim: !message.content.isEmpty
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func resolvedClaimSources() -> [ReadingCitation] {
        let meta = message.assistanceMetadata
        let references = actions.onOpenCitation != nil && (meta.knowledgeEvidence != nil || meta.bookReply != nil)
            ? ReadingReferences(knowledge: meta.knowledgeEvidence, book: meta.bookReply, friend: message.conversation?.activeBookFriend,
                                limits: message.conversation?.readingChapterLimits ?? [:])
            : ReadingReferences()
        if !references.sources.isEmpty { return references.sources }
        guard message.isSynthesis, let group = message.comparisonGroupID, let conversation = message.conversation else { return [] }
        var sources: [ReadingCitation] = []
        for candidate in ArenaSynthesis.eligibleSources(in: conversation.messages, groupID: group) where candidate.parentMessageID == message.parentMessageID {
            let info = candidate.assistanceMetadata
            let refs = ReadingReferences(knowledge: info.knowledgeEvidence, book: info.bookReply,
                                         friend: conversation.activeBookFriend, limits: conversation.readingChapterLimits)
            for source in refs.sources where !sources.contains(where: { $0.volumeID == source.volumeID && $0.excerpt == source.excerpt }) {
                sources.append(source)
            }
        }
        return sources
    }

    func triggerCopiedToast(_ label: String) {
        let token = UUID()
        copyToastToken = token
        copiedToastText = label
        preferences.triggerLightHaptic()
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            await MainActor.run {
                if copyToastToken == token {
                    copiedToastText = nil
                }
            }
        }
    }

    func exportSinglePDF(speaker: String) {
        let title = ConversationExporter.exportTitle(message.conversation, selectedIDs: [message.id])
        do {
            let url = try MessageExportRenderer.writePDFFile(
                title: title,
                speaker: speaker,
                date: message.createdAt,
                markdown: message.content
            )
            actions.onPresentSheet?(.exportShare(ExportSharePayload(url: url)))
        } catch {
            actions.onPresentAlert?(ChatAlertItem(title: String(localized: "导出失败"), message: error.localizedDescription))
        }
    }

    @ViewBuilder
    var reasoningCard: some View {
        let reasoning = displayReasoning
        if !reasoning.isEmpty {
            let activelyThinking = message.isStreaming && displayContent.isEmpty
            ReasoningCardView(
                reasoning: reasoning,
                isActivelyThinking: activelyThinking,
                durationMs: displayThinkingDurationMs
            )
        }
    }

    @ViewBuilder
    private func assistantHeaderTrailing(meta: AssistanceMetadata) -> some View {
        if meta.isExcludedFromContext {
            DSBadge(text: String(localized: "已移出上下文"), style: .neutral)
        }
        Spacer()
        if meta.isBookmarked {
            Image(systemName: "bookmark.fill")
                .font(.caption)
                .foregroundStyle(DS.StatusText.warning)
        }
        if message.isStreaming {
            ProgressView()
                .controlSize(.mini)
        }
    }

    @ViewBuilder
    func assistantHeader(meta: AssistanceMetadata, speaker: PersonaByline?) -> some View {
        if let speaker {
            let identity = HStack(spacing: DS.Spacing.sm) {
                PersonaAvatar(identity: speaker)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: speaker.label).font(.subheadline.weight(.semibold))
                    if meta.isPersonaSimulation {
                        Text("AI 模拟").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack(spacing: DS.Spacing.sm) {
                if let mention = actions.onMentionMember, let memberID = meta.groupMemberID, let name = meta.groupMemberName {
                    Button { mention(memberID) } label: { identity }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "点名 \(meta.groupSpeakerDisplayTitle ?? name)"))
                } else {
                    identity.accessibilityElement(children: .combine)
                }

                if let intent = meta.groupSpeechIntent,
                   let badge = intent.badgeTitle {
                    DSBadge(text: badge, icon: intent.badgeIcon, style: .tinted(Color(hex: message.accentHex)))
                }

                assistantHeaderTrailing(meta: meta)
            }
        } else {
            HStack(spacing: DS.Spacing.xs) {
                // A model color only helps tell speakers apart in comparisons and group chats.
                let distinguishesModels = message.comparisonGroupID != nil || message.conversation?.isGroupMode == true
                Circle()
                    .fill(distinguishesModels ? Color(hex: message.accentHex) : DS.Surface.inkSecondary.opacity(0.55))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)

                Text(meta.bookReply?.byline ?? (message.modelDisplayName.isEmpty ? String(localized: "AI 助手") : message.modelDisplayName))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)

                if !message.providerName.isEmpty {
                    Text("· \(message.providerName)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                assistantHeaderTrailing(meta: meta)
            }
        }
    }

    @ViewBuilder
    func toolTimelineCard(_ calls: [ToolCallRecord]) -> some View {
        ToolTimelineCardView(
            toolCalls: calls,
            isStreaming: message.isStreaming,
            onSelectStep: { callID in
                actions.onPresentSheet?(.toolTimeline(
                    message: message,
                    selectedCallID: callID,
                    onRegenerate: actions.onRegenerate
                ))
            },
            onSkipStep: message.isStreaming ? { callID in
                let targetConversationID = message.conversation?.id ?? conversationID
                (injectedAppEnvironment ?? .shared).chat.tools.cancelOrSkipToolCall(id: callID, in: targetConversationID)
            } : nil
        )
    }
}

/// Keep the fixed-height action strip out of the paragraph's first layout pass.
/// Preserve the initial decision so warming the reserve never hides existing controls.
private struct ReplyActionSlot<Content: View>: View {
    private let staged: Bool
    private let content: () -> Content
    @State private var ready: Bool
    @State private var pending: ReplyDisplayTick?

    init(staged: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.staged = staged
        self.content = content
        _ready = State(initialValue: !staged)
    }

    var body: some View {
        if ready || !staged {
            content()
        } else {
            Color.clear
                .frame(height: DS.TouchTarget.minimum + 2)
                .accessibilityHidden(true)
                .onAppear {
                    guard pending == nil else { return }
                    pending = ReplyDisplayTick {
                        ready = true
                        pending = nil
                    }
                }
                .onDisappear {
                    pending?.cancel()
                    pending = nil
                }
        }
    }
}

@MainActor
final class ReplyDisplayTick {
    private var link: CADisplayLink?
    private var action: (() -> Void)?

    init(_ action: @escaping () -> Void) {
        self.action = action
        let link = CADisplayLink(target: self, selector: #selector(fire))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func fire() {
        let action = action
        cancel()
        action?()
    }

    func cancel() {
        link?.invalidate()
        link = nil
        action = nil
    }
}
