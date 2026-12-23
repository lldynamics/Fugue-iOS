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
                        Group {
                            if target != nil {
                                Text(verbatim: modelTitle)
                            } else {
                                // Keep the user's font size and the full spoken action.
                                ViewThatFits(in: .horizontal) {
                                    Text(verbatim: modelTitle).fixedSize()
                                    Text(verbatim: canChooseModel ? String(localized: "选择") : String(localized: "连接"))
                                        .minimumScaleFactor(0.75)
                                }
                            }
                        }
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
                    .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .escape], phases: .down) { press in
                        handleHardwarePopoverKey(press)
                    }
                    .onKeyPress(keys: [KeyEquivalent("v")], phases: .down) { press in
                        handleHardwareImagePaste(press)
                    }
                    .accessibilityIdentifier("chatComposer.input")
                HStack {
                    attachmentButton
                    expandButton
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
    func applySlashCommand(_ cmd: SlashPromptCommand) {
        if cmd.id == "clear-context" {
            draft.text = ""
            onInsertContextDivider()
        } else {
            draft.text = PromptTemplateEngine.render(cmd.templatePrefix, target: effectiveTarget)
        }
        slashSelectionIndex = 0
        dismissedSlashText = nil
        preferences.triggerSelectionHaptic()
    }

    func handleHardwarePopoverKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isEmpty else { return .ignored }
        if showSlashPopover {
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
            default:
                return .ignored
            }
        }
        if showMentionPopover {
            let targets = matchingMentionTargets
            guard !targets.isEmpty else { return .ignored }
            switch press.key {
            case .rightArrow, .downArrow:
                mentionSelectionIndex = ComposerPopoverNavigation.step(current: mentionSelectionIndex, delta: 1, count: targets.count)
                return .handled
            case .leftArrow, .upArrow:
                mentionSelectionIndex = ComposerPopoverNavigation.step(current: mentionSelectionIndex, delta: -1, count: targets.count)
                return .handled
            case .escape:
                dismissedMentionText = draft.text
                return .handled
            default:
                return .ignored
            }
        }
        return .ignored
    }

    func handleHardwareReturnKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isEmpty else {
            return .ignored
        }
        if showSlashPopover {
            let matches = SlashCommandPopover.matches(for: draft.text)
            if !matches.isEmpty {
                let idx = ComposerPopoverNavigation.clamped(slashSelectionIndex, count: matches.count)
                applySlashCommand(matches[idx])
                return .handled
            }
        }
        if showMentionPopover {
            let targets = matchingMentionTargets
            if !targets.isEmpty {
                let idx = ComposerPopoverNavigation.clamped(mentionSelectionIndex, count: targets.count)
                selectMentionTarget(targets[idx])
                return .handled
            }
        }
        guard preferences.hardwareKeyboardReturnToSend,
              canSend,
              !writingFirst || !needsModel else {
            return .ignored
        }
        if isGenerating {
            guard !isQueuedForNextTurn, let onQueueFollowUp else { return .ignored }
            speech.stopDictationIfActive()
            onQueueFollowUp()
            return .handled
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
    var expandButton: some View {
        Button {
            speech.stopDictationIfActive()
            isCapabilityDrawerOpen = false
            inputFocus.wrappedValue = false
            expandedDraft = draft
        } label: {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.body.weight(.medium))
                .foregroundStyle(DS.Surface.inkSecondary)
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("全屏编辑")
        .accessibilityIdentifier("chatComposer.expand")
        .disabled(!draft.isLoaded || draft.isDeleted)
    }

    var inputRow: some View {
        HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
            VStack(spacing: 0) {
                if !isCapabilityDrawerOpen && (draft.text.utf8.count >= 120 || draft.text.contains(where: \.isNewline)) {
                    expandButton
                }
                attachmentButton
            }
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
                    .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .escape], phases: .down) { press in
                        handleHardwarePopoverKey(press)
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
                if canSend && !isQueuedForNextTurn && (!writingFirst || !needsModel), let onQueueFollowUp {
                    composerCircleIconButton(
                        systemName: "arrow.up.circle",
                        foreground: theme.readableText,
                        accessibilityLabel: "排队发送",
                        action: {
                            speech.stopDictationIfActive()
                            onQueueFollowUp()
                        }
                    )
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityIdentifier("chatComposer.queueSend")
                }
                composerCircleIconButton(systemName: "stop.circle.fill", foreground: DS.StatusText.error, accessibilityLabel: "停止生成", action: onStop)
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

    var queuedFollowUpBanner: some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.readableText)
                .accessibilityHidden(true)
            Text("已排入下一轮，当前回复结束后自动发送")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button("取消") {
                onCancelQueuedFollowUp?()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(theme.readableText)
            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
            .buttonStyle(.plain)
            .accessibilityIdentifier("chatComposer.cancelQueue")
        }
        .padding(.leading, DS.Spacing.md)
        .padding(.trailing, DS.Spacing.xs)
        .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        .padding(.horizontal, DS.Spacing.md)
        .accessibilityIdentifier("chatComposer.queuedBanner")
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
        if conversation.readingVolumeID != nil { return String(localized: "就这段继续提问…") }
        return String(localized: "问点什么，输入 / 用指令")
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
