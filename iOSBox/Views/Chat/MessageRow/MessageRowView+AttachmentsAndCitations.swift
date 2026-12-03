import SwiftUI
import UIKit

extension MessageRowView {
    // MARK: - User Prompt (Editorial Section Heading or Soft Micro-Bubble)

    var userMessageView: some View {
        let attachments = message.attachments
        let meta = message.assistanceMetadata
        let currentBranchIdx = branchSiblings.firstIndex(where: { $0.id == message.id }) ?? 0
        let theme = preferences.accentTheme
        let useEditorial = preferences.chatMessageStyle == .editorial && !isCompactCard

        return Group {
            if useEditorial {
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    if !attachments.isEmpty {
                        attachmentGrid(attachments, alignment: .leading)
                    }

                    if let quote = meta.quotedExcerpt, !quote.isEmpty {
                        quotedExcerptBox(quote, theme: theme)
                    }

                    HStack(alignment: .top, spacing: DS.Spacing.md) {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(theme.solidFill.opacity(meta.isExcludedFromContext ? 0.45 : 1.0))
                            .frame(width: 2.5)
                            .padding(.vertical, 2)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                            HStack(spacing: DS.Spacing.xs) {
                                Text("提问")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(theme.readableText)

                                if meta.isExcludedFromContext {
                                    Text("· 已移出上下文")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }

                                if meta.isBookmarked {
                                    Image(systemName: "bookmark.fill")
                                        .font(.caption2)
                                        .foregroundStyle(DS.StatusText.warning)
                                }

                                Spacer(minLength: 4)

                                if branchSiblings.count > 1, let onSwitchBranch = actions.onSwitchBranch {
                                    branchPager(
                                        current: currentBranchIdx,
                                        total: branchSiblings.count,
                                        onPrev: {
                                            if currentBranchIdx > 0 {
                                                onSwitchBranch(branchSiblings[currentBranchIdx - 1])
                                            }
                                        },
                                        onNext: {
                                            if currentBranchIdx + 1 < branchSiblings.count {
                                                onSwitchBranch(branchSiblings[currentBranchIdx + 1])
                                            }
                                        }
                                    )
                                }
                            }

                            if !message.content.isEmpty {
                                Group {
                                    if message.content.contains("```") {
                                        MarkdownContentView(text: message.content, isStreaming: false)
                                            .opacity(meta.isExcludedFromContext ? 0.65 : 1.0)
                                    } else {
                                        Text(message.content)
                                            .font(DS.Typography.prose(
                                                size: baseBodySize * preferences.fontScale * 1.03,
                                                serif: preferences.literarySerifBody,
                                                weight: .semibold
                                            ))
                                            .foregroundStyle(.primary)
                                            .lineSpacing(4)
                                            .opacity(meta.isExcludedFromContext ? 0.65 : 1.0)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contextMenu { userMessageContextMenu(meta: meta) }
                            }
                        }
                    }

                    if !meta.groupReactions.isEmpty {
                        groupReactionsStrip(meta.groupReactions)
                    }

                    if showsPromptActions {
                        HStack(spacing: DS.Spacing.xs) {
                            Spacer(minLength: 0)
                            userActionButtons(meta: meta, attachments: attachments)
                        }
                    }
                }
            } else {
                HStack {
                    Spacer(minLength: 44)
                    VStack(alignment: .trailing, spacing: DS.Spacing.xs) {
                        if !attachments.isEmpty {
                            attachmentGrid(attachments, alignment: .trailing)
                        }

                        if let quote = meta.quotedExcerpt, !quote.isEmpty {
                            quotedExcerptBox(quote, theme: theme)
                        }

                        if !message.content.isEmpty {
                            Group {
                                if message.content.contains("```") {
                                    MarkdownContentView(text: message.content, isStreaming: false)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 10)
                                        .background(
                                            DS.Surface.subtle,
                                            in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                                                .strokeBorder(theme.tintColor.opacity(meta.isExcludedFromContext ? 0.16 : 0.30), lineWidth: 1)
                                        )
                                        .opacity(meta.isExcludedFromContext ? 0.65 : 1.0)
                                } else {
                                    Text(message.content)
                                        .font(.system(size: baseBodySize * preferences.fontScale))
                                        .foregroundStyle(.primary)
                                        .lineSpacing(3.5)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 10)
                                        .background(
                                            theme.softFill.opacity(meta.isExcludedFromContext ? 0.55 : 1.0),
                                            in: UnevenRoundedRectangle(
                                                topLeadingRadius: DS.Radius.lg,
                                                bottomLeadingRadius: DS.Radius.lg,
                                                bottomTrailingRadius: DS.Radius.lg,
                                                topTrailingRadius: 6,
                                                style: .continuous
                                            )
                                        )
                                        .overlay(
                                            UnevenRoundedRectangle(
                                                topLeadingRadius: DS.Radius.lg,
                                                bottomLeadingRadius: DS.Radius.lg,
                                                bottomTrailingRadius: DS.Radius.lg,
                                                topTrailingRadius: 6,
                                                style: .continuous
                                            )
                                            .strokeBorder(theme.tintColor.opacity(meta.isExcludedFromContext ? 0.18 : 0.34), lineWidth: 1)
                                        )
                                }
                            }
                            .contextMenu { userMessageContextMenu(meta: meta) }
                        }

                        if !meta.groupReactions.isEmpty {
                            groupReactionsStrip(meta.groupReactions)
                        }

                        HStack(spacing: DS.Spacing.sm) {
                            if meta.isExcludedFromContext {
                                Text("已移出上下文")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            if meta.isBookmarked {
                                Image(systemName: "bookmark.fill")
                                    .font(.caption2)
                                    .foregroundStyle(DS.StatusText.warning)
                            }

                            if branchSiblings.count > 1, let onSwitchBranch = actions.onSwitchBranch {
                                branchPager(
                                    current: currentBranchIdx,
                                    total: branchSiblings.count,
                                    onPrev: {
                                        if currentBranchIdx > 0 {
                                            onSwitchBranch(branchSiblings[currentBranchIdx - 1])
                                        }
                                    },
                                    onNext: {
                                        if currentBranchIdx + 1 < branchSiblings.count {
                                            onSwitchBranch(branchSiblings[currentBranchIdx + 1])
                                        }
                                    }
                                )
                            }

                            if showsPromptActions {
                                userActionButtons(meta: meta, attachments: attachments)
                            }
                        }
                        .padding(.trailing, DS.Spacing.xxs)
                    }
                }
            }
        }
        .sheet(item: $previewImage) { wrapper in
            ImageFullScreenSheet(image: wrapper.image)
        }
        .sheet(item: $previewDocument) { doc in
            SentDocumentPreviewSheet(attachment: doc)
        }
        .sheet(item: $workshop) { item in NavigationStack { ModelWorkshop(mode: item.mode, initialAttachments: message.attachments, input: item.text) } }
        .sheet(isPresented: $showEditSheet) {
            NavigationStack {
                VStack(spacing: DS.Spacing.md) {
                    TextEditor(text: $editDraftText)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .focused($editFieldFocused)
                        .padding(DS.Spacing.sm)
                        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                                .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                        )
                        .padding()
                        .onAppear {
                            editFieldFocused = true
                        }

                    Text("保存后将生成新的对话分支并保留原有历史记录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, DS.Spacing.md)
                }
                .navigationTitle("编辑提问并重发")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showEditSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        let canResend = !editDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
                        Button("重新发送") {
                            let updated = editDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !updated.isEmpty || !attachments.isEmpty else { return }
                            showEditSheet = false
                            actions.onEditAndResend?(updated)
                        }
                        .fontWeight(.semibold)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!canResend)
                    }
                }
            }
            .presentationDetents(usesPhoneWorkspace ? [.medium, .large] : [.large])
        }
        .sheet(isPresented: $showTextSelectionSheet) {
            TextSelectionSheet(text: message.content)
        }
    }

    func quotedExcerptBox(_ quote: String, theme: DS.AccentTheme) -> some View {
        HStack(spacing: DS.Spacing.xs) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(theme.tintColor.opacity(0.75))
                .frame(width: 2.5)
            Text(quote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, DS.Spacing.sm)
        .padding(.vertical, DS.Spacing.xs)
        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                .strokeBorder(DS.Surface.hairline, lineWidth: 1)
        )
    }

    @ViewBuilder
    func groupReactionsStrip(_ reactions: [GroupReaction]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DS.Spacing.xs) {
                ForEach(reactions) { item in
                    HStack(spacing: 3) {
                        Text(item.emoji)
                            .font(.caption)
                        Text(item.memberName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, DS.Spacing.sm)
                    .padding(.vertical, 3)
                    .background(DS.Surface.subtle, in: Capsule())
                    .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(String(localized: "\(item.memberName) 回应了 \(item.emoji)"))
                }
            }
        }
    }

    @ViewBuilder
    func attachmentGrid(_ items: [MessageAttachment], alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: DS.Spacing.xs) {
            let images = items.filter { $0.kind == .image }
            if !images.isEmpty {
                let imageStrip = HStack(spacing: DS.Spacing.xs) {
                    ForEach(images) { att in
                        if let uiImg = att.cachedImage {
                            VStack(alignment: .leading, spacing: 0) {
                                Button {
                                    previewImage = IdentifiableImage(image: uiImg)
                                } label: {
                                    Image(uiImage: uiImg)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 112, height: 112)
                                        .contentShape(Rectangle())
                                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                                                .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                                        )
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                                .draggable(Image(uiImage: uiImg))
                                .accessibilityLabel("查看图片 \(att.fileName)")
                                if message.role == .assistant {
                                    Button("选区改图") { editingImage = att }
                                        .font(.caption)
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .frame(minHeight: 44)
                                        .accessibilityIdentifier("attachment.editRegion")
                                }
                            }
                        }
                    }
                }
                if images.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        imageStrip
                            .padding(.vertical, 1)
                    }
                } else {
                    imageStrip
                }
            }

            ForEach(items.filter { $0.kind == .document }) { doc in
                Button {
                    previewDocument = doc
                } label: {
                    HStack(spacing: DS.Spacing.sm) {
                        Image(systemName: doc.mimeType == "application/pdf" ? "doc.richtext.fill" : "doc.text.fill")
                            .foregroundStyle(preferences.accentTheme.readableText)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(doc.fileName)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(doc.formattedSize)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, DS.Spacing.md)
                    .padding(.vertical, DS.Spacing.xs)
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                            .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel(String(localized: "预览文档 \(doc.fileName)"))
            }
        }
    }
}
