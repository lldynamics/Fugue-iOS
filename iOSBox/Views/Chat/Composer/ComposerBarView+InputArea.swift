import SwiftData
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import FuguePersistence

extension ComposerBarView {
    // MARK: - Main Single Input Row

    var modelActionTitle: String {
        canChooseModel ? String(localized: "选择模型") : String(localized: "连接模型")
    }
    var phoneSingleComposer: some View {
        VStack(alignment: .leading, spacing: 0) {
            let target = needsModel ? nil : effectiveTarget
            let firstConnection = writingFirst && needsModel && !canChooseModel
            let compactHint = firstConnection && typeSize.isAccessibilitySize && inputFocus.wrappedValue
            let modelTitle = target?.modelDisplayName ?? modelActionTitle
            if firstConnection && !compactHint {
                Text("可以先写问题，连接模型后发送。")
                    .font(.subheadline)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DS.Spacing.md)
                    .padding(.top, DS.Spacing.sm)
                    .accessibilityIdentifier("chatComposer.connectionHint")
            }
            let modelHeader = HStack(spacing: DS.Spacing.sm) {
                Button {
                    isCapabilityDrawerOpen = false
                    onOpenModelPicker()
                } label: {
                    HStack(spacing: DS.Spacing.xxs) {
                        Text(verbatim: modelTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(firstConnection ? theme.solidForeground : (target == nil ? theme.readableText : Color.primary))
                            .lineLimit(1)
                        Image(systemName: firstConnection ? "chevron.right" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(firstConnection ? theme.solidForeground : Color.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, firstConnection ? DS.Spacing.sm : 0)
                    .padding(.vertical, firstConnection ? DS.Spacing.xs : 0)
                    .background(firstConnection ? theme.solidFill : Color.clear, in: Capsule())
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isGenerating)
                .layoutPriority(1)
                .accessibilityLabel(Text(verbatim: [modelTitle, target?.providerName ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")))
                .accessibilityHint(compactHint ? Text("可以先写问题，连接模型后发送。") : Text("选择模型"))
                .accessibilityIdentifier("chatComposer.model")

                if hasActiveStatusChips {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DS.Spacing.xs) { statusChips }
                    }
                    .frame(minWidth: DS.TouchTarget.minimum)
                } else {
                    Spacer(minLength: 0)
                }

                if hasDraftContent { tokenMeter }
            }
            Group {
                if offersReplySuggestions && inlineSuggestions {
                    ComposerSuggestionsView(conversation: conversation, draft: draft, inputFocus: inputFocus) {
                        modelHeader
                    }
                    .id(conversation.id)
                } else {
                    modelHeader
                }
            }
            .padding(.horizontal, DS.Spacing.md)

            Divider().accessibilityHidden(true)
            if let quoted = draft.quotedText, !quoted.isEmpty {
                inlineQuoteRow(quoted)
            }
            inputRow.padding(.horizontal, DS.Spacing.xs).padding(.vertical, DS.Spacing.xxs)
            if writingFirst && !inputFocus.wrappedValue && hasDraftContent {
                draftStatus.padding(.horizontal, DS.Spacing.md).padding(.bottom, DS.Spacing.xs)
            }
        }
        .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.xl))
        .overlay {
            RoundedRectangle(cornerRadius: DS.Radius.xl)
                .strokeBorder(DS.Surface.strongBorder)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, DS.Spacing.md)
    }

    func inlineQuoteRow(_ quoted: String) -> some View {
        quoteBanner(quoted, inline: true)
    }

    var writingEditor: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            VStack(alignment: .leading, spacing: compactWritingEditor ? DS.Spacing.xs : DS.Spacing.md) {
                HStack {
                    ChatStartModeMenu(onOpenOptions: onOpenOptions)
                    Spacer()
                    if !needsModel {
                        ChatModelPickerButton(modelName: effectiveTarget?.modelDisplayName ?? modelActionTitle, action: onOpenModelPicker)
                            .disabled(isGenerating)
                    }
                    if compactWritingEditor {
                        writingAction.layoutPriority(1)
                    }
                }
                TextField("写下你的问题…", text: editableText,
                          prompt: Text("写下你的问题…").foregroundColor(DS.Surface.inputHint), axis: .vertical)
                    .font(widthClass == .regular ? .title3 : .body)
                    .lineLimit(compactWritingEditor ? 2...3 : 3...7)
                    .frame(minHeight: widthClass == .regular && !compactWritingEditor ? 104 : nil, alignment: .topLeading)
                    .focused(inputFocus)
                    .disabled(!draft.isLoaded)
                    .onKeyPress(keys: [.return], phases: .down) { press in
                        handleHardwareReturnKey(press)
                    }
                    .onKeyPress(keys: [KeyEquivalent("v")], phases: .down) { press in
                        handleHardwareImagePaste(press)
                    }
                    .accessibilityIdentifier("chatComposer.input")
                HStack {
                    attachmentButton
                    if compactWritingEditor { draftStatus }
                    Spacer()
                    microphoneButton
                }
            }
            .padding(compactWritingEditor ? DS.Spacing.sm : (widthClass == .regular ? 22 : DS.Spacing.lg))
            .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.island, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DS.Radius.island, style: .continuous)
                    .strokeBorder(
                        inputFocus.wrappedValue ? theme.tintColor.opacity(0.55) : DS.Surface.strongBorder,
                        lineWidth: inputFocus.wrappedValue ? 1.5 : 1
                    )
                    .allowsHitTesting(false)
            }
            .dsAnimation(.easeOut(duration: 0.16), value: inputFocus.wrappedValue)
            .shadow(color: Color.black.opacity(0.05), radius: 8, x: 0, y: 3)

            if !compactWritingEditor {
                writingFooter
            }
        }
    }

    @ViewBuilder private var writingFooter: some View {
        if widthClass == .compact || typeSize.isAccessibilitySize {
            VStack(alignment: .trailing, spacing: 6) {
                draftStatus.frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                writingAction.frame(maxWidth: .infinity, alignment: .trailing)
            }
        } else {
            HStack {
                draftStatus
                Spacer(minLength: 12)
                writingAction
            }
        }
    }

    @ViewBuilder private var draftStatus: some View {
        if hasDraftContent && draft.persistenceError == nil {
            Text(draft.isSaved ? String(localized: "草稿已保存在本机") : String(localized: "正在保存草稿…"))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    var writingAction: some View {
        HStack(spacing: DS.Spacing.sm) {
            if needsModel {
                if !canChooseModel && !compactWritingEditor {
                    Text("首次发送前，先连接一个模型。")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                }
                Button(modelActionTitle, action: onOpenModelPicker)
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("chatComposer.model")
            } else {
                if widthClass == .regular && !compactWritingEditor {
                    Text(verbatim: preferences.hardwareKeyboardReturnToSend ? "↩" : "⌘↩")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(DS.Surface.neutralChipFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .accessibilityHidden(true)
                }
                Button("发送") {
                    speech.stopDictationIfActive()
                    onSend()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .hoverEffect(.highlight)
                .disabled(!canSend || isGenerating)
                .reviewableSend(action: reviewBeforeSending)
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
    func handleHardwareReturnKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isEmpty else {
            return .ignored
        }
        if showSlashPopover {
            if let cmd = SlashCommandPopover.matches(for: draft.text).first {
                if cmd.id == "clear-context" {
                    draft.text = ""
                    onInsertContextDivider()
                } else {
                    draft.text = cmd.templatePrefix
                }
                return .handled
            }
        }
        guard preferences.hardwareKeyboardReturnToSend,
              canSend,
              !isGenerating || conversation.isGroupMode,
              !writingFirst || !needsModel else {
            return .ignored
        }
        submitComposerMessage()
        return .handled
    }

    private func submitComposerMessage() {
        speech.stopDictationIfActive()
        if isCapabilityDrawerOpen {
            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.18)) {
                isCapabilityDrawerOpen = false
            }
        }
        onSend()
    }

    func handleHardwareImagePaste(_ press: KeyPress) -> KeyPress.Result {
        guard draft.isLoaded, draft.processingAttachments == 0 else {
            return .ignored
        }
        if press.modifiers == [.command, .shift] {
            if UIPasteboard.general.hasImages {
                pasteImagesFromClipboard()
                return .handled
            }
            return .ignored
        }
        if press.modifiers == .command,
           UIPasteboard.general.hasImages,
           !UIPasteboard.general.hasStrings {
            pasteImagesFromClipboard()
            return .handled
        }
        return .ignored
    }

    var editableText: Binding<String> {
        Binding(get: { draft.text }, set: { newValue in
            guard newValue != draft.text else { return }
            speech.stopDictationIfActive()
            draft.text = newValue
        })
    }
    var inputRow: some View {
        HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
            attachmentButton
            if usesPhoneChatColumns && inputFocus.wrappedValue {
                Button { inputFocus.wrappedValue = false } label: {
                    Label("完成", systemImage: "keyboard.chevron.compact.down")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                }
                .accessibilityIdentifier("chatComposer.dismissKeyboard")
            }

            HStack(alignment: .bottom, spacing: DS.Spacing.xxs) {
                TextField(composerPlaceholder, text: editableText,
                          prompt: Text(verbatim: composerPlaceholder).foregroundColor(DS.Surface.inputHint), axis: .vertical)
                    .accessibilityIdentifier("chatComposer.input")
                    .focused(inputFocus)
                    .disabled(!draft.isLoaded)
                    .lineLimit(1...6)
                    .onKeyPress(keys: [.return], phases: .down) { press in
                        handleHardwareReturnKey(press)
                    }
                    .onKeyPress(keys: [KeyEquivalent("v")], phases: .down) { press in
                        handleHardwareImagePaste(press)
                    }
                    .padding(.leading, 14)
                    .padding(.vertical, 10)

                microphoneButton
                .padding(.trailing, 4)
                .padding(.bottom, 1)
            }
            .background(usesPhoneWorkspace ? DS.Surface.canvas : DS.Surface.subtle,
                        in: RoundedRectangle(cornerRadius: DS.Radius.xl, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.xl, style: .continuous)
                    .strokeBorder(
                        inputFocus.wrappedValue ? theme.tintColor.opacity(0.50) : DS.Surface.hairline,
                        lineWidth: inputFocus.wrappedValue ? 1.5 : 1
                    )
                    .allowsHitTesting(false)
            )
            .dsAnimation(.easeOut(duration: 0.16), value: inputFocus.wrappedValue)

            if isGenerating {
                HStack(spacing: DS.Spacing.xs) {
                    composerCircleIconButton(systemName: "stop.circle.fill", foreground: DS.StatusText.error, accessibilityLabel: "停止生成", action: onStop)

                    if conversation.isGroupMode && canSend {
                        composerCircleIconButton(systemName: "arrow.up.circle.fill", foreground: theme.solidFill, accessibilityLabel: "插话发送") {
                            speech.stopDictationIfActive()
                            onSend()
                        }
                    }
                }
            } else if !writingFirst || !needsModel {
                composerCircleIconButton(
                    systemName: "arrow.up.circle.fill",
                    foreground: canSend ? theme.solidFill : Color.secondary.opacity(0.32),
                    accessibilityLabel: "发送",
                    action: submitComposerMessage
                )
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend)
                .reviewableSend(action: reviewBeforeSending)
            }
        }
    }

    private func reviewBeforeSending() {
        speech.stopDictationIfActive()
        onReview()
    }

    private func composerCircleIconButton(
        systemName: String,
        foreground: Color,
        accessibilityLabel: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 31))
                .foregroundStyle(foreground)
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(accessibilityLabel)
    }
    var searchQueryRow: some View {
        let cleaned = requestOptions.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let readingPage = requestOptions.readsProviderPage || TavilySearchClient.explicitPageURL(cleaned) != nil
        let tavilyConfigured = readingPage && WebSearchClient.isConfigured(engine: .tavily)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: readingPage ? "link" : "magnifyingglass")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.readableText)
                let placeholder = readingPage
                    ? String(localized: "粘贴完整的公开 HTTPS 网址")
                    : String(localized: "搜索词（发送给 \(WebSearchClient.ledgerTarget.providerName)）")
                TextField(placeholder, text: Binding(
                    get: { requestOptions.searchQuery },
                    set: {
                        searchQueryAutoSync = false
                        requestOptions.searchQuery = $0
                    }
                ), prompt: Text(verbatim: placeholder).foregroundColor(DS.Surface.inputHint))
                .font(.footnote)
                .frame(minHeight: DS.TouchTarget.minimum)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("chatComposer.providerPageURL")
                Button {
                    setWebMode(.off)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
                .accessibilityHint("关闭搜索")
                .accessibilityIdentifier("chatComposer.search.close")
            }
            if readingPage {
                Text(tavilyConfigured
                     ? String(localized: "网址会发给 Tavily。读取成功后，正文会发给你选择的模型。夜奔不会直接下载网页。")
                     : String(localized: "还没配置 Tavily，网址不会发送。可以从 Safari 分享正文，或选择已保存的 PDF。"))
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chatComposer.providerPageDisclosure")
                if !tavilyConfigured {
                    Button {
                        setWebMode(.off)
                        showFileImporter = true
                    } label: {
                        Text("改用 PDF")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(theme.readableText)
                            .frame(minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                }
            }
        }
        .padding(.horizontal, DS.Spacing.md)
        .padding(.bottom, readingPage ? DS.Spacing.xs : 0)
        .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        .padding(.horizontal, DS.Spacing.md)
    }
    func quotedPreviewBanner(_ quoted: String) -> some View {
        quoteBanner(quoted, inline: false)
    }

    private func quoteBanner(_ quoted: String, inline: Bool) -> some View {
        HStack(spacing: 0) {
            if let items = draft.quotedMaterials {
                Button { presentComposerTool(.materials) } label: {
                    Label("组合引用（\(items.count)）", systemImage: "rectangle.stack")
                        .lineLimit(1).frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                }
                .accessibilityIdentifier("chatComposer.quotes")
            } else {
                ComposerQuotePreview(
                    quoted: quoted, origin: draft.quoteOrigin,
                    match: draft.quotePreviewRange, collapsed: draft.hasText
                )
            }
            if let origin = draft.quoteOrigin, let open = onOpenQuoteOrigin {
                Button { open(origin) } label: {
                    Image(systemName: "arrow.up.right.square")
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                }
                .buttonStyle(ComposerPressStyle())
                .accessibilityLabel("查看出处")
                .accessibilityIdentifier("chatComposer.quote.source")
            }
            Button {
                draft.quotedText = nil
                draft.save()
                preferences.triggerSelectionHaptic()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(inline ? .footnote : .caption)
                    .foregroundStyle(.secondary)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ComposerPressStyle())
            .accessibilityLabel("移除引用")
        }
        .padding(.leading, DS.Spacing.md)
        .padding(.vertical, DS.Spacing.xxs)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(theme.tintColor.opacity(0.7))
                .frame(width: 3)
                .padding(.vertical, DS.Spacing.xs)
                .accessibilityHidden(true)
        }
        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        .padding(.horizontal, inline ? DS.Spacing.xs : DS.Spacing.md)
        .padding(.top, inline ? DS.Spacing.xxs : 0)
    }

    var draftRecoveryBanner: some View {
        let notice = Label("草稿暂未读取成功", systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(DS.StatusText.warning)
        let actions = HStack(spacing: DS.Spacing.md) {
            Button { draft.load() } label: {
                Text("重试")
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            Button(role: .destructive) { draft.discardUnreadableDraft() } label: {
                Text("重置草稿")
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
        }
        .font(.footnote.weight(.semibold))
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: DS.Spacing.sm) {
                notice.fixedSize()
                Spacer(minLength: 0)
                actions.fixedSize()
            }
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                notice
                actions
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, DS.Spacing.xs)
    }

    var composerPlaceholder: String {
        if writingFirst { return String(localized: "写下你的问题…") }
        if conversation.isGroupMode {
            return isGenerating
                ? String(localized: "讨论进行中，可直接输入插话打断…")
                : String(localized: "发消息进群讨论，输入 @ 点名角色…")
        }
        if conversation.readingVolumeID != nil { return String(localized: "就这段继续提问…") }
        return String(localized: "问点什么，输入 / 用指令")
    }

    var mentionPopover: some View {
        let query = (activeMentionQuery ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matchingMembers = conversation.activeGroupMembers.filter { member in
            guard !query.isEmpty else { return true }
            return member.displayLabel.lowercased().contains(query)
                || member.mentionToken.lowercased().contains(query)
                || member.name.lowercased().contains(query)
        }
        let matchingTargets = availableTargets.filter { target in
            guard !query.isEmpty else { return true }
            return target.modelDisplayName.lowercased().contains(query)
                || target.modelID.lowercased().contains(query)
                || target.providerName.lowercased().contains(query)
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DS.Spacing.sm) {
                if conversation.isGroupMode {
                    if query.isEmpty || "所有人".contains(query) || "all".contains(query) {
                        mentionPillButton {
                            draft.insertGroupMention(String(localized: "@所有人 ").trimmingCharacters(in: .whitespacesAndNewlines))
                        } label: {
                            Text("📣 所有人")
                                .font(.caption.weight(.semibold))
                        }
                    }

                    ForEach(matchingMembers) { member in
                        mentionPillButton {
                            draft.insertGroupMention("@\(member.mentionToken)", memberID: member.id)
                        } label: {
                            HStack(spacing: 5) {
                                Text(member.avatarEmoji)
                                    .font(.caption)
                                Text(member.displayLabel)
                                    .font(.caption.weight(.medium))
                            }
                        }
                    }
                } else {
                    ForEach(matchingTargets) { target in
                        mentionPillButton {
                            temporaryTarget = target
                            if let atIndex = draft.text.lastIndex(of: "@") {
                                draft.text = String(draft.text[..<atIndex])
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(Color(hex: target.accentHex))
                                    .frame(width: 7, height: 7)
                                Text(target.modelDisplayName)
                                    .font(.caption.weight(.medium))
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, DS.Spacing.md)
        }
    }

    private func mentionPillButton<Label: View>(
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action) {
            label()
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Only reorder a known book heading. A draft may contain a bounded excerpt or an
/// annotation, so never substitute the unbounded original for what will be sent.
struct ComposerQuoteSummary {
    let excerpt: String
    let source: String?

    init(quoted: String, origin: QuoteOrigin?) {
        if case .book(let citation) = origin {
            let label = [citation.documentTitle, citation.chapter].filter { !$0.isEmpty }.joined(separator: " · ")
            let savedHeading = "《\(SavedLibraryItem.quoteHeading(label))》"
            for (heading, separator) in [(citation.quoteHeading, "\n"), (savedHeading, " ")] {
                let prefix = heading + separator
                guard quoted.hasPrefix(prefix) else { continue }
                let content = quoted.dropFirst(prefix.count).drop(while: \.isWhitespace)
                if !content.isEmpty {
                    excerpt = String(content)
                    source = heading
                    return
                }
            }
        }
        excerpt = quoted
        source = nil
    }

    var spokenText: String { source.map { excerpt + "\n" + $0 } ?? excerpt }

    /// Start near the search hit, even if preceding paragraphs contain hard line breaks.
    /// A stale range must never produce text from outside the draft or split a grapheme.
    func preview(match: NSRange?, compact: Bool) -> AttributedString {
        func singleLine(_ text: Substring) -> String {
            String(text.map { $0.isNewline ? " " : $0 })
        }
        guard source != nil, let match, match.location >= 0, match.length > 0,
              match.location <= excerpt.utf16.count, match.length <= excerpt.utf16.count - match.location,
              let range = Range(match, in: excerpt),
              let lower = range.lowerBound.samePosition(in: excerpt),
              let upper = range.upperBound.samePosition(in: excerpt)
        else { return AttributedString(singleLine(excerpt[...])) }
        let prefix = excerpt[..<lower].suffix(compact ? 2 : 6)
        let lead = (prefix.startIndex == excerpt.startIndex ? "" : "…") + singleLine(prefix)
        let keyword = singleLine(excerpt[lower..<upper])
        return SearchExcerpt(
            before: lead, match: keyword, after: singleLine(excerpt[upper...]),
            highlightTerms: [keyword]
        ).highlighted
    }
}

private struct ComposerQuotePreview: View {
    let quoted: String
    let origin: QuoteOrigin?
    let match: NSRange?
    let collapsed: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showingQuote = false

    var body: some View {
        let summary = ComposerQuoteSummary(quoted: quoted, origin: origin)
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.preview(match: match, compact: collapsed || typeSize.isAccessibilitySize))
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .lineLimit(collapsed && !typeSize.isAccessibilitySize ? 1 : 2)
                    .accessibilityLabel(Text(verbatim: summary.spokenText))
                    .accessibilityIdentifier("chatComposer.quote")
                if let source = summary.source {
                    Text(verbatim: source)
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { showingQuote = true }

            Button { showingQuote = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.footnote)
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ComposerPressStyle())
            .accessibilityLabel("查看完整引用")
            .accessibilityIdentifier("chatComposer.quote.expand")
        }
        .sheet(isPresented: $showingQuote) {
            NavigationStack {
                ScrollView {
                    Text(verbatim: quoted)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .accessibilityIdentifier("chatComposer.quote.fullText")
                }
                .background(DS.Surface.canvas)
                .navigationTitle("查看完整引用")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showingQuote = false }
                            .accessibilityIdentifier("chatComposer.quote.done")
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
}

private extension View {
    func reviewableSend(action: @escaping () -> Void) -> some View {
        accessibilityIdentifier("chatComposer.send")
            .accessibilityAction(named: Text("发送前确认"), action)
            .contextMenu {
                Button(action: action) { Label("发送前确认", systemImage: "checklist") }
                    .accessibilityIdentifier("chatComposer.review")
            }
    }
}
