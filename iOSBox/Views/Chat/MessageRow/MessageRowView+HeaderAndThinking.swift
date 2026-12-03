import SwiftUI
import UIKit

extension MessageRowView {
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
        let attachments = message.attachments
        let totalRevisions = meta.activeRevisionIndex == nil ? (meta.revisions.count + 1) : meta.revisions.count
        let currentRevision = meta.activeRevisionIndex ?? (totalRevisions - 1)
        let isSpeaking = speech.speakingMessageID == message.id
        let groupPersona = meta.groupSpeakerDisplayTitle
        let speaker = meta.speakerByline(privateProfile: message.conversation?.assistanceSettings.privatePersona,
                                         accentHex: message.accentHex)
        let references = actions.onOpenCitation != nil
            ? ReadingReferences(knowledge: meta.knowledgeEvidence, book: meta.bookReply, friend: message.conversation?.activeBookFriend,
                                limits: message.conversation?.readingChapterLimits ?? [:])
            : ReadingReferences()
        let claimSources: [ReadingCitation] = {
            if !references.sources.isEmpty { return references.sources }
            guard message.isSynthesis, let group = message.comparisonGroupID, let conversation = message.conversation else { return [] }
            var sources: [ReadingCitation] = []
            for candidate in ArenaSynthesis.eligibleSources(in: conversation.messages, groupID: group) {
                let info = candidate.assistanceMetadata
                let refs = ReadingReferences(knowledge: info.knowledgeEvidence, book: info.bookReply,
                                             friend: conversation.activeBookFriend, limits: conversation.readingChapterLimits)
                for source in refs.sources where !sources.contains(where: { $0.volumeID == source.volumeID && $0.excerpt == source.excerpt }) {
                    sources.append(source)
                }
            }
            return sources
        }()
        let bodyText = MarkdownContentView(text: currentContent, isStreaming: message.isStreaming,
                                           references: references, onOpenCitation: actions.onOpenCitation,
                                           replySelection: replySelectionContext)

        return VStack(alignment: .leading, spacing: speaker != nil ? DS.Spacing.sm : 10) {
            if !isCompactCard {
                assistantHeader(meta: meta, speaker: speaker)
                    .onDrag {
                        guard !currentContent.isEmpty else { return NSItemProvider() }
                        let speakerLabel = speaker?.label ?? (message.modelDisplayName.isEmpty ? nil : message.modelDisplayName)
                        return CrossWindowDragPayload.quotedReply(text: currentContent, speaker: speakerLabel).makeItemProvider()
                    }
            }
            if speaker == nil, meta.isPersonaSimulation, meta.bookReply == nil {
                Label("AI 模拟", systemImage: "person.crop.circle").font(.footnote)
            }

            if speaker == nil, message.assistanceMetadataData != nil {
                AssistanceEvidenceView(metadata: meta, message: message, showsKnowledge: actions.onOpenCitation == nil)
            }

            if speaker == nil || (message.isStreaming && currentContent.isEmpty) {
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
                if ((isReading && !usesPhoneWorkspace) || speaker != nil) && !isCompactCard {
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
                let loadingLabel: String = {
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

            // When every retrieved passage is already linked inline, the list would only repeat the footnotes.
            if let open = actions.onOpenCitation, !references.sources.isEmpty,
               message.isStreaming || !references.citesAllSources(in: message.content) {
                DisclosureGroup {
                    ForEach(Array(references.sources.enumerated()), id: \.offset) { _, source in
                        ReadingCitationButton(citation: source, open: open)
                    }
                } label: {
                    Label("找到 \(references.sources.count) 段相关原文", systemImage: "books.vertical")
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
                .font(.subheadline)
                .tint(DS.Surface.inkSecondary)
            }

            if speaker != nil {
                if message.assistanceMetadataData != nil {
                    AssistanceEvidenceView(metadata: meta, message: message, showsKnowledge: actions.onOpenCitation == nil)
                }
                DisclosureGroup("回复详情") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: [message.providerName, message.modelDisplayName].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.footnote).foregroundStyle(.secondary)
                        if !(message.isStreaming && message.content.isEmpty) { reasoningCard }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.subheadline)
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
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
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
                .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            if !message.isStreaming, !message.content.isEmpty,
               meta.claimChecks?.isEmpty == false || meta.revisions.contains(where: { $0.claimChecks?.isEmpty == false }) {
                Button {
                    checkingClaim = .init(text: message.content, version: .init(message))
                } label: {
                    Label(meta.claimChecks?.isEmpty == false ? "查看本版出处核对" : "本版出处待核对", systemImage: "text.badge.checkmark")
                }.font(.footnote).accessibilityIdentifier("reply.claimRecords")
            }
            if !message.isStreaming && (!message.content.isEmpty || !attachments.isEmpty || message.errorMessage != nil) {
                assistantFooter(
                    meta: meta,
                    totalRevisions: totalRevisions,
                    currentRevision: currentRevision,
                    isSpeaking: isSpeaking,
                    groupPersona: groupPersona,
                    canCheckClaim: !message.content.isEmpty
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $previewImage) { wrapper in
            ImageFullScreenSheet(image: wrapper.image)
        }
        .sheet(item: $previewDocument) { doc in
            SentDocumentPreviewSheet(attachment: doc)
        }
        .sheet(isPresented: $showTextSelectionSheet, onDismiss: {
            if let quote = pendingSelectedQuote {
                pendingSelectedQuote = nil
                actions.onQuote?(quote)
            }
        }) {
            TextSelectionSheet(text: message.content, onQuote: supportsInlineFollowUp && actions.onQuote != nil ? { pendingSelectedQuote = $0 } : nil)
        }
        .sheet(item: $workshop) { item in NavigationStack { ModelWorkshop(mode: item.mode, initialAttachments: message.attachments, input: item.text) } }
        .sheet(item: $editingImage) { item in NavigationStack { RegionImageEditor(message: message, attachmentID: item.id) } }
        .sheet(item: $checkingClaim) { item in
            ClaimCheckSheet(message: message, version: item.version, sources: claimSources, open: actions.onOpenCitation, allowedBook: message.conversation?.activeBookFriend?.bookID, chapterLimits: message.conversation?.readingChapterLimits ?? [:], claim: item.text)
        }
        .sheet(item: $exportShareItem) { payload in
            ReplyActivityShareSheet(items: [payload.url])
        }
        .alert("导出失败", isPresented: Binding(
            get: { exportErrorMessage != nil },
            set: { if !$0 { exportErrorMessage = nil } }
        )) {
            Button("好", role: .cancel) { exportErrorMessage = nil }
        } message: {
            Text(exportErrorMessage ?? "")
        }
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
        let title = message.conversation?.title ?? speaker
        do {
            let url = try MessageExportRenderer.writePDFFile(
                title: title,
                speaker: speaker,
                date: message.createdAt,
                markdown: message.content
            )
            exportShareItem = ExportSharePayload(url: url)
        } catch {
            exportErrorMessage = error.localizedDescription
        }
    }

    func exportSingleShareCard(speaker: String) {
        let title = message.conversation?.title ?? speaker
        do {
            if let url = try MessageExportRenderer.writeShareCardFile(
                title: title,
                speaker: speaker,
                date: message.createdAt,
                markdown: message.content,
                accentHex: message.accentHex,
                colorScheme: colorScheme
            ) {
                exportShareItem = ExportSharePayload(url: url)
            } else {
                exportErrorMessage = String(localized: "当前消息暂无可导出的文本内容。")
            }
        } catch {
            exportErrorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    var reasoningCard: some View {
        let reasoning = displayReasoning
        if !reasoning.isEmpty {
            let activelyThinking = message.isStreaming && displayContent.isEmpty
            if let syncedExpanded = arenaReasoningExpanded, !activelyThinking {
                syncedArenaReasoningView(
                    reasoning: reasoning,
                    isExpanded: syncedExpanded,
                    durationMs: displayThinkingDurationMs
                )
            } else {
                ReasoningCardView(reasoning: reasoning,
                                  isActivelyThinking: activelyThinking,
                                  durationMs: displayThinkingDurationMs)
            }
        }
    }

    private func syncedArenaReasoningView(reasoning: String, isExpanded: Bool, durationMs: Int?) -> some View {
        let theme = preferences.accentTheme
        let headerTitle: String = {
            if let ms = durationMs, ms > 0 {
                let seconds = Double(ms) / 1000.0
                return String(localized: "已深度思考（\(seconds, format: .number.precision(.fractionLength(1))) 秒）")
            }
            return String(localized: "已深度思考")
        }()
        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Button {
                onToggleArenaReasoning?()
            } label: {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "sparkle")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(theme.readableText)
                        .accessibilityHidden(true)

                    Text(headerTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 0)

                    Text(isExpanded ? String(localized: "收起批注") : String(localized: "展开批注"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, DS.Spacing.md)
                .padding(.vertical, 9)
                .frame(minHeight: DS.TouchTarget.minimum)
                .background(DS.Surface.subtle.opacity(0.82), in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                        .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)

            if isExpanded {
                Text(reasoning)
                    .font(DS.Typography.prose(.subheadline, serif: preferences.literarySerifBody))
                    .foregroundStyle(.secondary)
                    .lineSpacing(4.5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, DS.Spacing.sm + 2)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(theme.solidFill.opacity(0.55))
                            .frame(width: 2)
                    }
                    .padding(.leading, DS.Spacing.sm)
                    .padding(.vertical, 2)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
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
        } else {
            HStack(spacing: DS.Spacing.xs) {
                // A model color only helps tell speakers apart in comparisons and group chats.
                let distinguishesModels = message.conversation?.isArenaMode == true || message.conversation?.isGroupMode == true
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
        }
    }
}
