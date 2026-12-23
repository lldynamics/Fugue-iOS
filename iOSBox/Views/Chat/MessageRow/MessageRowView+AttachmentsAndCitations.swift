import SwiftUI
import UIKit
import FugueCore

enum UserPromptCollapsePolicy {
    static let maxCharacters = 480
    static let maxLines = 10
    static let collapsedLineLimit = 8

    static func shouldCollapse(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if text.count > maxCharacters { return true }
        var lines = 1
        for ch in text where ch.isNewline {
            lines += 1
            if lines > maxLines { return true }
        }
        return false
    }
}

extension MessageRowView {
    // MARK: - User Prompt (Editorial Section Heading or Soft Micro-Bubble)

    var userMessageView: some View {
        let attachments = message.attachments
        let meta = message.assistanceMetadata
        let currentBranchIdx = branchSiblings.firstIndex(where: { $0.id == message.id }) ?? 0
        let theme = preferences.accentTheme
        let useEditorial = preferences.chatMessageStyle == .editorial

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

                                userStatusBadges(meta: meta, showsDotPrefix: true)

                                Spacer(minLength: 4)

                                userBranchPager(branchSiblings: branchSiblings, currentBranchIdx: currentBranchIdx)
                            }

                            if !message.content.isEmpty {
                                let collapsible = !message.content.contains("```")
                                    && UserPromptCollapsePolicy.shouldCollapse(message.content)
                                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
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
                                                .lineLimit(collapsible && !isUserPromptExpanded ? UserPromptCollapsePolicy.collapsedLineLimit : nil)
                                                .opacity(meta.isExcludedFromContext ? 0.65 : 1.0)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contextMenu { userMessageContextMenu(meta: meta) }

                                    if collapsible {
                                        userPromptExpandButton(characterCount: message.content.count, theme: theme)
                                    }
                                }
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
                            let collapsible = !message.content.contains("```")
                                && UserPromptCollapsePolicy.shouldCollapse(message.content)
                            VStack(alignment: .trailing, spacing: DS.Spacing.xxs) {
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
                                            .lineLimit(collapsible && !isUserPromptExpanded ? UserPromptCollapsePolicy.collapsedLineLimit : nil)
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

                                if collapsible {
                                    userPromptExpandButton(characterCount: message.content.count, theme: theme)
                                }
                            }
                        }

                        if !meta.groupReactions.isEmpty {
                            groupReactionsStrip(meta.groupReactions)
                        }

                        HStack(spacing: DS.Spacing.sm) {
                            userStatusBadges(meta: meta, showsDotPrefix: false)
                            userBranchPager(branchSiblings: branchSiblings, currentBranchIdx: currentBranchIdx)
                            if showsPromptActions {
                                userActionButtons(meta: meta, attachments: attachments)
                            }
                        }
                        .padding(.trailing, DS.Spacing.xxs)
                    }
                }
            }
        }
    }

    private func userPromptExpandButton(characterCount: Int, theme: DS.AccentTheme) -> some View {
        Button {
            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.2)) {
                isUserPromptExpanded.toggle()
            }
        } label: {
            HStack(spacing: DS.Spacing.xxs) {
                Text(isUserPromptExpanded
                     ? String(localized: "收起")
                     : String(localized: "展开全文（\(characterCount) 字）"))
                Image(systemName: isUserPromptExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(theme.readableText)
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityIdentifier("prompt.toggleExpand")
    }

    func quotedExcerptBox(_ quote: String, theme: DS.AccentTheme) -> some View {
        HStack(spacing: DS.Spacing.xs) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(theme.tintColor.opacity(0.75))
                .frame(width: 2.5)
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                Text(verbatim: quote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                if let parts = message.assistanceMetadata.quotedMaterials {
                    DisclosureGroup("组合引用（\(parts.count)）") {
                        ForEach(parts.indices, id: \.self) { index in
                            VStack(alignment: .leading) {
                                Text(verbatim: parts[index].text).font(.callout).textSelection(.enabled)
                                if let source = parts[index].origin, let open = actions.onOpenQuoteOrigin {
                                    Button("查看出处") { open(source) }.font(.caption)
                                }
                            }
                        }
                    }
                } else if let origin = message.assistanceMetadata.quoteOrigin, let open = actions.onOpenQuoteOrigin {
                    Button("查看出处") { open(origin) }
                        .font(.caption).accessibilityIdentifier("message.quote.source")
                }
            }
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
                                    actions.onPresentSheet?(.previewImage(IdentifiableImage(image: uiImg)))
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
                                if let versions = att.editedVersions, !versions.isEmpty {
                                    Menu("历史版本") {
                                        ForEach(versions) { version in
                                            Button(version.instruction) {
                                                if let data = version.hydratedPNG(from: .shared),
                                                   let image = UIImage(data: data) {
                                                    actions.onPresentSheet?(.previewImage(IdentifiableImage(image: image)))
                                                }
                                            }
                                        }
                                    }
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
                    actions.onPresentSheet?(.previewDocument(doc))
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

    @ViewBuilder
    private func userStatusBadges(meta: AssistanceMetadata, showsDotPrefix: Bool) -> some View {
        if meta.isExcludedFromContext {
            (showsDotPrefix ? Text("· 已移出上下文") : Text("已移出上下文"))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        if meta.isBookmarked {
            Image(systemName: "bookmark.fill")
                .font(.caption2)
                .foregroundStyle(DS.StatusText.warning)
        }
    }

    @ViewBuilder
    private func userBranchPager(branchSiblings: [ChatMessage], currentBranchIdx: Int) -> some View {
        if branchSiblings.count > 1, let onSwitchBranch = actions.onSwitchBranch {
            branchPager(
                current: currentBranchIdx,
                total: branchSiblings.count,
                onPrev: {
                    if currentBranchIdx > 0 { onSwitchBranch(branchSiblings[currentBranchIdx - 1]) }
                },
                onNext: {
                    if currentBranchIdx + 1 < branchSiblings.count { onSwitchBranch(branchSiblings[currentBranchIdx + 1]) }
                }
            )
        }
    }
}
