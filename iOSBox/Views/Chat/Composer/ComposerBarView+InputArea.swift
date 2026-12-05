import SwiftData
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

extension ComposerBarView {
    // MARK: - Main Single Input Row

    var modelActionTitle: String {
        canChooseModel ? String(localized: "选择模型") : String(localized: "连接模型")
    }
    var phoneSingleComposer: some View {
        VStack(alignment: .leading, spacing: 0) {
            let target = needsModel ? nil : effectiveTarget
            let firstConnection = writingFirst && needsModel && !canChooseModel
            let modelTitle = target?.modelDisplayName ?? modelActionTitle
            if firstConnection {
                Text("可以先写问题，连接模型后发送。")
                    .font(.subheadline)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DS.Spacing.md)
                    .padding(.top, DS.Spacing.sm)
                    .accessibilityIdentifier("chatComposer.connectionHint")
            }
            HStack(spacing: DS.Spacing.sm) {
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
                .accessibilityHint("选择模型")
                .accessibilityIdentifier("chatComposer.model")

                if hasActiveStatusChips {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DS.Spacing.xs) { statusChips }
                    }
                } else {
                    Spacer(minLength: 0)
                }

                if hasDraftContent { tokenMeter }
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
        HStack(spacing: DS.Spacing.sm) {
            Capsule()
                .fill(theme.tintColor.opacity(0.7))
                .frame(width: 2.5, height: 18)
                .accessibilityHidden(true)
            Text(verbatim: quoted)
                .accessibilityIdentifier("chatComposer.quote")
                .font(.footnote)
                .foregroundStyle(DS.Surface.inkSecondary)
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                draft.quotedText = nil
                draft.save()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除引用")
        }
        .padding(.leading, DS.Spacing.md)
        .padding(.top, DS.Spacing.xxs)
    }

    var writingEditor: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                HStack {
                    ChatStartModeMenu(isGenerating: isGenerating, onOpenArena: onOpenArenaPicker,
                                      onOpenGroup: onOpenGroupSetup, onOpenOptions: onOpenOptions)
                    Spacer()
                    if canChooseModel || !needsModel {
                        ChatModelPickerButton(modelName: needsModel ? modelActionTitle : (effectiveTarget?.modelDisplayName ?? modelActionTitle), action: onOpenModelPicker)
                            .disabled(isGenerating)
                    }
                }
                TextField("写下你的问题…", text: editableText, axis: .vertical)
                    .font(widthClass == .regular ? .title3 : .body)
                    .lineLimit(3...7)
                    .frame(minHeight: widthClass == .regular ? 104 : nil, alignment: .topLeading)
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
                    Spacer()
                    microphoneButton
                }
            }
            .padding(widthClass == .regular ? 22 : DS.Spacing.lg)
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
                if !canChooseModel {
                    Text("首次发送前，先连接一个模型。")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                }
                Button(modelActionTitle, action: onOpenModelPicker)
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("chatComposer.model")
            } else {
                if widthClass == .regular {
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
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
    func handleHardwareReturnKey(_ press: KeyPress) -> KeyPress.Result {
        guard !usesPhoneWorkspace, press.modifiers.isEmpty else {
            return .ignored
        }
        if showSlashPopover {
            let match = SlashCommandPopover.topMatch(
                for: draft.text,
                presets: conversation.isGroupMode ? [] : presets
            )
            if let cmd = match.command {
                if cmd.id == "clear-context" {
                    draft.text = ""
                    onInsertContextDivider()
                } else {
                    draft.text = cmd.templatePrefix
                }
                return .handled
            } else if let preset = match.preset {
                conversation.applyPreset(preset)
                try? modelContext.save()
                draft.text = ""
                preferences.triggerLightHaptic()
                return .handled
            }
        }
        guard preferences.hardwareKeyboardReturnToSend,
              canSend,
              !isGenerating || conversation.isGroupMode,
              !writingFirst || !needsModel else {
            return .ignored
        }
        speech.stopDictationIfActive()
        if isCapabilityDrawerOpen {
            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.18)) {
                isCapabilityDrawerOpen = false
            }
        }
        onSend()
        return .handled
    }

    func handleHardwareImagePaste(_ press: KeyPress) -> KeyPress.Result {
        guard !usesPhoneWorkspace, draft.isLoaded, draft.processingAttachments == 0 else {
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

            HStack(alignment: .bottom, spacing: DS.Spacing.xxs) {
                TextField(composerPlaceholder, text: editableText, axis: .vertical)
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
                    Button(action: onStop) {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 31))
                            .foregroundStyle(DS.StatusText.error)
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityLabel("停止生成")

                    if conversation.isGroupMode && canSend {
                        Button {
                            speech.stopDictationIfActive()
                            onSend()
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 31))
                                .foregroundStyle(theme.solidFill)
                                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .accessibilityLabel("插话发送")
                    }
                }
            } else if !writingFirst || !needsModel {
                Button {
                    speech.stopDictationIfActive()
                    if isCapabilityDrawerOpen {
                        DS.Motion.withAccessibleAnimation(.snappy(duration: 0.18)) {
                            isCapabilityDrawerOpen = false
                        }
                    }
                    onSend()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 31))
                        .foregroundStyle(canSend ? theme.solidFill : Color.secondary.opacity(0.32))
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend)
                .accessibilityLabel("发送")
                .accessibilityIdentifier("chatComposer.send")
            }
        }
    }
    var searchQueryRow: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.readableText)
            TextField(
                "搜索词（发送给 \(WebSearchClient.ledgerTarget.providerName)）",
                text: Binding(
                    get: { requestOptions.searchQuery },
                    set: {
                        searchQueryAutoSync = false
                        requestOptions.searchQuery = String($0.prefix(400))
                    }
                )
            )
            .font(.caption)
            Button {
                setWebMode(.off)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
        .padding(.horizontal, DS.Spacing.md)
        .padding(.vertical, 7)
        .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        .padding(.horizontal, DS.Spacing.md)
    }
    func quotedPreviewBanner(_ quoted: String) -> some View {
        HStack(spacing: DS.Spacing.sm) {
            Capsule()
                .fill(theme.tintColor.opacity(0.7))
                .frame(width: 2.5, height: 18)
                .accessibilityHidden(true)
            Text(verbatim: quoted)
                .accessibilityIdentifier("chatComposer.quote")
                .font(.footnote)
                .foregroundStyle(DS.Surface.inkSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                draft.quotedText = nil
                draft.save()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除引用")
        }
        .padding(.leading, DS.Spacing.md)
        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        .padding(.horizontal, DS.Spacing.md)
    }

    var draftRecoveryBanner: some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DS.StatusText.warning)
                .font(.caption)
            Text("草稿暂未读取成功")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("重试") {
                draft.load()
            }
            .font(.caption.weight(.semibold))
            Button("重置草稿", role: .destructive) {
                draft.discardUnreadableDraft()
            }
            .font(.caption.weight(.semibold))
        }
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
        return String(localized: "输入消息，支持 / 指令、@ 模型或发图…")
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
                        Button {
                            draft.insertGroupMention(String(localized: "@所有人 ").trimmingCharacters(in: .whitespacesAndNewlines))
                        } label: {
                            Text("📣 所有人")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(matchingMembers) { member in
                        Button {
                            draft.insertGroupMention("@\(member.mentionToken)", memberID: member.id)
                        } label: {
                            HStack(spacing: 5) {
                                Text(member.avatarEmoji)
                                    .font(.caption)
                                Text(member.displayLabel)
                                    .font(.caption.weight(.medium))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    ForEach(matchingTargets) { target in
                        Button {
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
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, DS.Spacing.md)
        }
    }
}
