import SwiftData
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import FugueCore

struct ChatModelPickerButton: View {
    var conversationTitle: String? = nil
    let modelName: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 0) {
                if let conversationTitle {
                    Text(verbatim: conversationTitle).font(.headline).foregroundStyle(.primary)
                }
                HStack(spacing: 4) {
                    Text(verbatim: modelName)
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                }
                .font(conversationTitle == nil ? .subheadline.weight(.medium) : .caption.weight(.medium))
                .foregroundStyle(AppPreferences.shared.accentTheme.readableText)
            }
            .lineLimit(1)
            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("选择模型")
        .accessibilityIdentifier("chatComposer.model")
    }
}

struct ChatStartModeMenu: View {
    let onOpenOptions: () -> Void

    @State private var preferences = AppPreferences.shared

    var body: some View {
        if !preferences.simpleDailyMode {
            Menu {
                Button(action: onOpenOptions) { Label("请求选项", systemImage: "slider.horizontal.3") }
            } label: {
                HStack(spacing: DS.Spacing.xs) {
                    Text("单聊")
                    Image(systemName: "chevron.down").font(.caption2).accessibilityHidden(true)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.vertical, 7)
                .background(DS.Surface.card, in: Capsule())
                .overlay(Capsule().strokeBorder(DS.Surface.strongBorder, lineWidth: 1).allowsHitTesting(false))
                .frame(minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

extension ComposerBarView {
    var theme: DS.AccentTheme { preferences.accentTheme }
    var usesPhoneSingleComposer: Bool {
        usesPhoneWorkspace && !conversation.isGroupMode
    }

    var temporaryTarget: ResolvedModelTarget? {
        get { requestOptions.temporaryTarget }
        nonmutating set { requestOptions.temporaryTarget = newValue }
    }

    var canSend: Bool { draft.canSend }

    var availableTargets: [ResolvedModelTarget] {
        SendTargetPlanner.availableTargets(from: providers)
    }

    var hasDraftContent: Bool {
        draft.hasContent
    }

    var showSlashPopover: Bool {
        let t = draft.text
        return t.hasPrefix("/") && t.index(t.startIndex, offsetBy: 25, limitedBy: t.endIndex) == nil && !t.contains("\n")
    }

    static func estimatesImmediately(_ text: String) -> Bool {
        text.index(text.startIndex, offsetBy: 97, limitedBy: text.endIndex) == nil
    }

    var activeMentionQuery: String? {
        Self.mentionQuery(in: draft.text)
    }

    static func mentionQuery(in text: String) -> String? {
        // Only the last @ followed by at most 24 characters can trigger the picker.
        guard let atIndex = text.suffix(25).lastIndex(of: "@") else { return nil }
        let tail = text[text.index(after: atIndex)...]
        guard !tail.contains(where: \.isWhitespace) else { return nil }
        if atIndex > text.startIndex {
            let prev = text[text.index(before: atIndex)]
            // Avoid triggering inside email addresses like name@example.com
            if prev.isLetter || prev.isNumber { return nil }
        }
        return String(tail)
    }

    var showMentionPopover: Bool {
        guard activeMentionQuery != nil else { return false }
        if conversation.isGroupMode {
            return !conversation.activeGroupMembers.isEmpty
        }
        return !availableTargets.isEmpty
    }

    var mentionOnlyHint: String? {
        guard conversation.isGroupMode,
              conversation.assistanceSettings.groupSpeakingMode == .mentionOnly,
              draft.hasText,
              !draft.text.contains("@") else {
            return nil
        }
        return String(localized: "当前为「仅 @ 点名」模式，输入 @ 选择要回答的群成员")
    }

    func refreshMonthlyBudgetNotice() {
        guard preferences.monthlyBudgetLimit > 0 else {
            budgetEvaluation = nil
            return
        }
        budgetEvaluation = MonthlyBudgetEvaluator.evaluateCurrentMonth(in: modelContext, preferences: preferences)
    }

    /// Images attached while the target model(s) aren't flagged as vision-capable.
    var visionWarning: String? {
        guard draft.attachments.contains(where: { $0.kind == .image }) else { return nil }
        if conversation.isGroupMode {
            let names = conversation.activeGroupMembers
                .filter { !$0.target.supportsVision }
                .map(\.displayLabel)
            guard !names.isEmpty else { return nil }
            let joined = names.joined(separator: String(localized: "、"))
            return String(localized: "\(joined) 绑定的模型未标记支持识图，图片可能被忽略或导致报错。")
        }
        let singleTarget = temporaryTarget ?? (conversation.assistanceSettings.automaticRouting ? nil : conversation.primaryTarget)
        guard let target = singleTarget, !target.supportsVision else { return nil }
        return String(localized: "当前模型「\(target.modelDisplayName)」未标记支持识图，图片可能被忽略或导致报错（可在服务商页修改「识图」标记）。")
    }

    var routingUnavailable: Bool {
        !conversation.isGroupMode && requestOptions.temporaryTarget == nil
            && conversation.assistanceSettings.automaticRouting && conversation.primaryTarget != nil && routedTarget == nil
    }

    var effectiveTarget: ResolvedModelTarget? {
        if let target = requestOptions.forSend(in: conversation, quote: draft.quotedText).overrideTarget { return target }
        guard let primary = conversation.primaryTarget else { return nil }
        if conversation.assistanceSettings.automaticRouting {
            return routedTarget ?? primary
        }
        return primary
    }

    enum WebMode {
        case off, search, readPage
    }

    var usesNativeGrounding: Bool {
        !conversation.isGroupMode && conversation.assistanceSettings.enableNativeGrounding
    }

    var webMode: WebMode {
        if requestOptions.useSearch && requestOptions.readsProviderPage { return .readPage }
        return requestOptions.useSearch || usesNativeGrounding ? .search : .off
    }

    var webModeTitle: String {
        if requestOptions.readsProviderPage { return String(localized: "读取网址 · Tavily") }
        if requestOptions.useSearch && usesNativeGrounding {
            return String(localized: "联网搜索 · 本次 + 原生联网 · 本会话")
        }
        if requestOptions.useSearch { return String(localized: "联网搜索 · 本次") }
        if usesNativeGrounding { return String(localized: "原生联网 · 本会话") }
        return String(localized: "联网")
    }

    var showSessionStatusChips: Bool {
        !isCapabilityDrawerOpen || preferences.simpleDailyMode
    }

    var canShowThinkingControl: Bool {
        !conversation.isGroupMode && (!usesPhoneSingleComposer || (!needsModel && effectiveTarget != nil))
    }

    var showsThinkingChip: Bool {
        showSessionStatusChips && canShowThinkingControl && conversation.enableThinking
    }

    var showsAgentToolsChip: Bool {
        showSessionStatusChips && !conversation.isGroupMode && conversation.assistanceSettings.enableAgentTools
    }

    var hasActiveStatusChips: Bool {
        (!conversation.isGroupMode && requestOptions.temporaryTarget != nil)
            || (!isCapabilityDrawerOpen && webMode != .off)
            || showsThinkingChip
            || showsAgentToolsChip
            || skippingMemory
            || routingUnavailable
            || (routedTarget != nil && routedTarget?.id != conversation.primaryTarget?.id)
            || (conversation.isGroupMode && !conversation.activeGroupMembers.isEmpty)
    }
    // MARK: - Active Status Strip (Slim, State-Driven)

    var skippingMemory: Bool {
        requestOptions.omitMemory && conversation.hasPersonalMemoryOptions
    }

    var activeStatusStrip: some View {
        HStack(spacing: DS.Spacing.xs) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DS.Spacing.xs) { statusChips }
            }
            if hasDraftContent { tokenMeter }
        }
        .padding(.horizontal, DS.Spacing.md)
    }

    private func passiveStatusChip(_ text: LocalizedStringKey, foreground: Color, fill: Color) -> some View {
        Text(text).font(.caption2.weight(.medium)).foregroundStyle(foreground)
            .padding(.horizontal, DS.Spacing.sm).padding(.vertical, 4).background(fill, in: Capsule())
    }

    @ViewBuilder
    var statusChips: some View {
                    if !conversation.isGroupMode, let temp = requestOptions.temporaryTarget {
                        removableChip(
                            title: String(localized: "本次 · \(temp.modelDisplayName)"),
                            systemImage: "cpu",
                            tint: theme.readableText
                        ) {
                            requestOptions.temporaryTarget = nil
                        }
                    }

                    if routingUnavailable {
                        passiveStatusChip("路由模型不可用", foreground: DS.StatusText.warning, fill: DS.StatusText.warning.opacity(0.12))
                    } else if let target = routedTarget, target.id != conversation.primaryTarget?.id {
                        passiveStatusChip("本次模型：\(target.modelDisplayName)", foreground: DS.Surface.inkSecondary, fill: DS.Surface.subtle)
                    }

                    if webMode != .off && !isCapabilityDrawerOpen {
                        removableChip(
                            title: webModeTitle,
                            systemImage: "globe",
                            tint: theme.readableText
                        ) {
                            setWebMode(.off)
                        }
                        .disabled(isGenerating)
                    }

                    if showsThinkingChip {
                        Menu {
                            thinkingMenuItems
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "brain")
                                    .font(.caption2.weight(.semibold))
                                Text("思考 · \(max(1, conversation.thinkingBudgetTokens / 1024))K")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(theme.readableText)
                            .padding(.horizontal, DS.Spacing.sm)
                            .padding(.vertical, 4)
                            .background {
                                Capsule()
                                    .fill(DS.Surface.card)
                                    .overlay(Capsule().fill(theme.softFill))
                                    .overlay(Capsule().strokeBorder(theme.tintColor.opacity(0.28), lineWidth: 1))
                            }
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                        }
                        .disabled(isGenerating)
                    }

                    if showsAgentToolsChip {
                        removableChip(
                            title: String(localized: "工具"),
                            systemImage: "wrench.and.screwdriver",
                            tint: theme.readableText
                        ) {
                            conversation.assistanceSettings.enableAgentTools = false
                        }
                        .disabled(isGenerating)
                    }

                    if skippingMemory {
                        removableChip(
                            title: String(localized: "本次不使用记忆"),
                            systemImage: "brain.head.profile",
                            tint: theme.readableText
                        ) {
                            requestOptions.omitMemory = false
                        }
                        .disabled(isGenerating)
                    }

                    if conversation.isGroupMode && !conversation.activeGroupMembers.isEmpty {
                        Menu {
                            Button("📣 @所有人") {
                                draft.insertGroupMention(String(localized: "@所有人 ").trimmingCharacters(in: .whitespacesAndNewlines))
                            }
                            Divider()
                            ForEach(conversation.activeGroupMembers) { member in
                                Button("\(member.avatarEmoji) \(member.displayLabel) · \(member.target.modelDisplayName)") {
                                    draft.insertGroupMention("@\(member.mentionToken)", memberID: member.id)
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text("@")
                                    .font(.caption2.weight(.bold))
                                Text("点名")
                                    .font(.caption2.weight(.medium))
                            }
                            .foregroundStyle(theme.readableText)
                            .padding(.horizontal, DS.Spacing.sm)
                            .padding(.vertical, 4)
                            .background(theme.softFill, in: Capsule())
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel("点名群成员")
                    }
    }

    /// Estimated context use. Neutral until it is worth a warning, so the accent color never reads as an alert.
    @ViewBuilder var tokenMeter: some View {
        if draft.hasText && draft.quotedText == nil && !isGenerating && !conversation.isGroupMode &&
            conversation.activeBookFriend == nil && conversation.assistanceSettings.privatePersona == nil {
            RelatedMaterialHint(chat: conversation, text: debouncedEstimateText) { presentComposerTool(.materials) }
                .id(conversation.id)
        }
        Button { presentComposerTool(.context) } label: {
            HStack(spacing: 3) {
                let isFiltered = requestOptions.historySelection != nil || requestOptions.omitMemory || requestOptions.omitKnowledge
                if needsModel || effectiveTarget == nil {
                    Label("本次上下文", systemImage: isFiltered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(isFiltered ? theme.readableText : DS.Surface.inkSecondary)
                } else {
                    if isFiltered { Image(systemName: "line.3.horizontal.decrease.circle.fill") }
                    tokenMeterLabel
                }
            }
            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("调整本次上下文")
        .accessibilityIdentifier("chatComposer.context")
    }

    private var tokenMeterLabel: some View {
        let target = effectiveTarget
        let textForEstimate = debouncedEstimateText.isEmpty || Self.estimatesImmediately(draft.text) ? draft.text : debouncedEstimateText
        let estimate = TokenEstimator.estimateUpcomingInput(
            conversation: conversation,
            providers: providers,
            draftText: textForEstimate,
            attachments: draft.attachments,
            quotedText: draft.quotedText,
            target: target,
            omitMemory: skippingMemory, omitKnowledge: requestOptions.omitKnowledge,
            selectedMemoryIDs: requestOptions.retryMemoryIDs.map { Set($0) }, quotedMaterials: draft.quotedMaterials,
            historySelection: requestOptions.historySelection, retryReplyID: requestOptions.retryReplyID
        )
        let windowLimit = ContextWindowCatalog.contextLimit(for: target?.modelID)
        let formattedWindow = ContextWindowCatalog.formattedWindow(windowLimit)
        let fillRatio = ContextWindowCatalog.fillRatio(inputTokens: estimate.inputTokens, modelID: target?.modelID)
        let levelColor: Color = fillRatio >= 0.85 ? DS.StatusText.error
            : (fillRatio >= 0.65 ? DS.StatusText.warning : DS.Surface.inkSecondary)

        let cost = estimate.estimatedCostText
        return HStack(spacing: 5) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(DS.Surface.strongBorder)
                    .frame(width: 26, height: 4)
                Capsule()
                    .fill(levelColor)
                    .frame(width: max(3, 26 * CGFloat(fillRatio)), height: 4)
            }
            .accessibilityHidden(true)

            // Leave room for the model and active options in compact headers.
            // The context sheet and VoiceOver always retain the complete estimate.
            ViewThatFits(in: .horizontal) {
                if let cost {
                    HStack(spacing: 3) {
                        Text(verbatim: "~\(estimate.inputTokens) / \(formattedWindow)")
                        Text("· \(cost)")
                    }
                    .fixedSize()
                }
                Text(verbatim: "~\(estimate.inputTokens) / \(formattedWindow)").fixedSize()
                Text(verbatim: "~\(estimate.inputTokens)").fixedSize()
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(levelColor)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "上下文占用约 \(estimate.inputTokens) Token，窗口上限 \(formattedWindow)"))
        .accessibilityValue(Text(verbatim: cost ?? ""))
    }
    // MARK: - Subcomponents & Menus

    @ViewBuilder
    var thinkingMenuItems: some View {
        Button {
            conversation.enableThinking = false
        } label: {
            Label("关闭思考", systemImage: conversation.enableThinking ? "circle" : "checkmark.circle.fill")
        }
        Divider()
        ForEach([
            (2048, String(localized: "轻量思考 (2K)")),
            (8192, String(localized: "均衡思考 (8K)")),
            (16384, String(localized: "深度思考 (16K)")),
            (32768, String(localized: "极限推理 (32K)"))
        ], id: \.0) { budget, title in
            Button {
                conversation.enableThinking = true
                conversation.thinkingBudgetTokens = budget
                preferences.triggerSelectionHaptic()
            } label: {
                let selected = conversation.enableThinking && conversation.thinkingBudgetTokens == budget
                Label(title, systemImage: selected ? "checkmark.circle.fill" : "brain")
            }
        }
    }

    func webModeButton(_ title: LocalizedStringKey, mode: WebMode) -> some View {
        Button {
            setWebMode(mode)
        } label: {
            if webMode == mode { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    func setWebMode(_ mode: WebMode) {
        preferences.triggerSelectionHaptic()
        if mode != .search && searchQueryAutoSync {
            requestOptions.searchQuery = ""
            searchQueryAutoSync = false
        }
        switch mode {
        case .off:
            requestOptions.setSearch(false, draft: "")
            if !conversation.isGroupMode { conversation.assistanceSettings.enableNativeGrounding = false }
        case .readPage:
            requestOptions.readsProviderPage = true
            searchQueryAutoSync = true
            let suggested = TavilySearchClient.suggestedManualQuery(draft.text)
            requestOptions.searchQuery = TavilySearchClient.explicitPageURL(suggested) == nil ? "" : suggested
            requestOptions.setSearch(true, draft: "")
        case .search:
            requestOptions.readsProviderPage = false
            if WebSearchClient.isConfigured || conversation.isGroupMode || requestOptions.useSearch {
                let trimmed = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !requestOptions.useSearch { searchQueryAutoSync = requestOptions.searchQuery.isEmpty }
                requestOptions.setSearch(true, draft: trimmed)
            } else {
                conversation.assistanceSettings.enableNativeGrounding = true
            }
        }
    }
}
