import SwiftData
import SwiftUI
import UIKit

extension ChatDetailView {
    var writingFirst: Bool {
        conversation.messages.isEmpty && !conversation.isArenaMode && !conversation.isGroupMode &&
        conversation.activeBookFriend == nil && conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty &&
        clearedHistory == nil
    }

    var routedTarget: ResolvedModelTarget? {
        let settings = conversation.assistanceSettings
        guard !conversation.isArenaMode, !conversation.isGroupMode, requestOptions.temporaryTarget == nil,
              settings.automaticRouting, let primary = conversation.primaryTarget else { return nil }
        return AssistancePolicy.route(primary: primary, settings: settings, text: draft.text,
                                      attachments: draft.attachments, providers: providers)
    }

    func modelPickerButton(title: String? = nil) -> some View {
        let target = requestOptions.temporaryTarget ?? routedTarget ?? conversation.primaryTarget
        let actionTitle = canPickConnectedModel ? String(localized: "选择模型") : String(localized: "连接模型")
        return ChatModelPickerButton(conversationTitle: title,
                                     modelName: needsAPIKeyBanner ? actionTitle : (target?.modelDisplayName ?? actionTitle),
                                     action: beginModelSetup)
            .disabled(engine.isGenerating(in: conversation.id))
    }

    func knowledgeMenu(compact: Bool = false) -> some View {
        BoundKnowledgeMenu(ids: conversation.assistanceSettings.knowledgeVolumeIDs,
                           omitted: $requestOptions.omitKnowledge, compact: compact,
                           canManage: !engine.isGenerating(in: conversation.id),
                           onManage: conversation.activeBookFriend == nil ? { presentSheet(.knowledge) } : nil)
    }

    func composer(writingFirst: Bool) -> some View {
        ComposerBarView(
            conversation: conversation,
            draft: draft,
            providers: providers,
            presets: presets,
            routedTarget: routedTarget,
            isGenerating: engine.isGenerating(in: conversation.id),
            requestOptions: $requestOptions,
            onOpenModelPicker: beginModelSetup,
            onOpenArenaPicker: { presentSheet(.arena) },
            onOpenGroupSetup: { presentSheet(.groupSetup) },
            onOpenOptions: { presentSheet(.options) },
            onManageKnowledge: { presentSheet(.knowledge) },
            onOpenLiveCall: conversation.isGroupMode || conversation.isArenaMode ? nil : {
                inputFocused = false
                presentSheet(.liveCall)
            },
            onOpenAudioTranscription: { presentSheet(.audioTranscription) },
            externalDocumentScanTrigger: externalDocumentScanTrigger,
            writingFirst: writingFirst,
            needsModel: needsAPIKeyBanner,
            canChooseModel: canPickConnectedModel,
            inputFocus: $inputFocused,
            phoneEntry: $pendingPhoneEntry,
            onInsertContextDivider: {
                engine.insertContextDivider(in: conversation, context: modelContext)
            },
            onSend: { handleSend() },
            onStop: { engine.stopGeneration(for: conversation.id) }
        )
    }

    var writingWorkspace: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                    HStack(spacing: DS.Spacing.md) {
                        FugueSealMark(character: "夜", size: 42, theme: theme)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("今晚想推演什么问题？")
                                .font(.system(.title3, design: preferences.literarySerifBody ? .serif : .default).weight(.bold))
                                .foregroundStyle(.primary)
                            Text("支持拖入文档与图片提问 · ⌘K 快速切换对话与书架")
                                .font(.footnote)
                                .foregroundStyle(.primary)
                        }
                    }
                    .padding(.top, DS.Spacing.xs)

                    composer(writingFirst: true)

                    if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if let workspaceNavigation, geometry.size.width >= 600 {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 190), spacing: DS.Spacing.sm)],
                                spacing: DS.Spacing.sm
                            ) {
                                padQuickEntryCard(
                                    title: String(localized: "打开书架精读"),
                                    subtitle: String(localized: "双栏原文伴读、批注与语义检索"),
                                    symbol: "books.vertical.fill"
                                ) {
                                    workspaceNavigation.openBookshelf()
                                }
                                if preferences.showsArena {
                                    padQuickEntryCard(
                                        title: String(localized: "开启多模型对比"),
                                        subtitle: String(localized: "并排比对思考链与裁判汇总"),
                                        symbol: "square.split.2x1.fill"
                                    ) {
                                        presentSheet(.arena)
                                    }
                                }
                                if preferences.showsBookFriends {
                                    padQuickEntryCard(
                                        title: String(localized: "好友与圆桌"),
                                        subtitle: String(localized: "书中好友伴读与持续记忆"),
                                        symbol: "person.2.fill"
                                    ) {
                                        workspaceNavigation.openFriends()
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                            Text("推演灵感")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .padding(.horizontal, 2)

                            quickSuggestionButton(String(localized: "帮我对比一下 Swift Actor 和传统锁的性能与适用场景"))
                            quickSuggestionButton(String(localized: "用通俗生动的语言解释 Transformer 的自注意力机制"))
                            quickSuggestionButton(String(localized: "帮我写一段高质量的 Python 异步并发请求模板"))
                        }
                        .padding(.top, DS.Spacing.xxs)
                    }
                }
                .frame(maxWidth: 820)
                .padding(.horizontal, geometry.size.width >= 600 ? 36 : 16)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height, alignment: geometry.size.width < 600 ? .top : .center)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    func padQuickEntryCard(title: String, subtitle: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            preferences.triggerSelectionHaptic()
            action()
        } label: {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.readableText)
                    .frame(width: 28, height: 28)
                    .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(verbatim: subtitle)
                        .font(.caption2)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.sm)
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous).strokeBorder(DS.Surface.hairline, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    var phoneWritingWorkspace: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            composer(writingFirst: true).padding(.bottom, DS.Spacing.sm)
        }
    }

    var phoneStartModeMenu: some View {
        ChatStartModeMenu(
            isGenerating: engine.isGenerating(in: conversation.id),
            onOpenArena: { presentSheet(.arena) },
            onOpenGroup: { presentSheet(.groupSetup) },
            onOpenOptions: { presentSheet(.options) }
        )
    }

    /// An untouched home has no history entry. Activate the same draft object on first use.
    func activateLandingDraft() {
        guard isLandingDraft, conversation.modelContext == nil, !conversation.isDeleted else { return }
        modelContext.insert(conversation)
        do { try modelContext.save() }
        catch { presentHistoryError(error.localizedDescription) }
    }

    var draftProviderFingerprint: [String] {
        conversation.messages.isEmpty ? SystemIntegration.fingerprint(providers) : []
    }

    func webpageApprovalBar(_ request: ChatEngine.PendingWebpageApproval) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Text(request.searchQuery == nil ? "确认读取外部网页？" : "确认发送搜索词？").font(.headline)
            ScrollView {
                Group {
                    if let query = request.searchQuery { Text(verbatim: "Tavily\n" + query) }
                    else { Text("AI 请求访问你未直接输入的外部链接：\n\(request.url.absoluteString)") }
                }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 76)
            HStack {
                Button("允许本次") {
                    engine.resolvePendingWebpageApproval(id: request.id, decision: .allow, rememberHost: false)
                }
                Button("拒绝", role: .cancel) {
                    engine.resolvePendingWebpageApproval(id: request.id, decision: .deny, rememberHost: false)
                }
            }
            .buttonStyle(.bordered)
            if request.searchQuery == nil && request.url.query == nil {
                Button("本对话记住此链接") {
                    engine.resolvePendingWebpageApproval(id: request.id, decision: .allow, rememberHost: true)
                }
            }
        }
        .font(.subheadline)
        .padding(.horizontal)
        .padding(.vertical, DS.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    @ViewBuilder
    var chatWithDraftControls: some View {
        chatWithToolbar
        .onAppear {
            prepareDraftModels(chooseInitial: true)
            loadDraft()
            dismissUndoIfRestored()
        }
        .onChange(of: conversation.id) { oldID, newID in
            guard oldID != newID else { return }
            SpeechService.shared.stopDictationIfActive()
            saveDraft()
            draft = ChatDraftStore.shared.state(for: newID)
            loadDraft()
        }
        .onChange(of: draftProviderFingerprint) { prepareDraftModels(chooseInitial: false) }
        .onReceive(NotificationCenter.default.publisher(for: .init("IOSBoxCredentialsChanged"))) { _ in prepareDraftModels(chooseInitial: false) }
        .onDisappear {
            modelDirectory.cancelInFlight()
            if sheetHandoff.active == nil && sheetHandoff.isPresentingOrDismissing {
                _ = sheetHandoff.handleDismiss()
            }
            saveDraft()
        }
        .confirmationDialog("清空整个对话？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空全部分支", role: .destructive) { Task { await clearAllMessages() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将移除所有分支中的 \(conversation.messages.count) 条消息及其附件。可以在此页面撤销，也可以从已有备份恢复。")
        }
        .alert(
            infoAlert?.title ?? String(localized: "操作失败"),
            isPresented: Binding(get: { infoAlert != nil }, set: { if !$0 { infoAlert = nil } })
        ) {
            Button("好", role: .cancel) { infoAlert = nil }
        } message: { Text(verbatim: infoAlert?.message ?? "") }
        .aiConsentSheet(consent)
        .onChange(of: scenePhase) { _, phase in if phase != .active { saveDraft() } }
        .onChange(of: inputFocused) { _, focused in if focused && !usesPhoneWorkspace { activateLandingDraft() } }
        .onChange(of: sheetHandoff.active) { _, sheet in if sheet != nil { activateLandingDraft() } }
        .onChange(of: draft.processingAttachments) { _, count in if count > 0 { activateLandingDraft() } }
        .onChange(of: draft.attachments) { _, items in if !items.isEmpty { activateLandingDraft() } }
        .onChange(of: draft.text) { _, _ in
            activateLandingDraft()
            draft.scheduleAutosave()
        }
        .alert(
            draft.isLoaded ? String(localized: "草稿保存失败") : String(localized: "草稿读取失败"),
            isPresented: Binding(get: { draft.persistenceError != nil }, set: { if !$0 { draft.persistenceError = nil } })
        ) {
            Button("重试") {
                if draft.isLoaded { saveDraft() } else { loadDraft() }
            }
            if !draft.isLoaded {
                Button("重置草稿", role: .destructive) {
                    draft.discardUnreadableDraft()
                }
            }
            Button("取消", role: .cancel) { }
        } message: { Text(draft.persistenceError ?? "") }
    }

    @ViewBuilder
    var groupDiscussionControlBar: some View {
        let generating = engine.isGenerating(in: conversation.id)
        if generating {
            HStack(spacing: DS.Spacing.sm) {
                ProgressView()
                    .controlSize(.mini)
                Text(
                    engine.activeGroupSpeaker(in: conversation.id).map { String(localized: "\($0) 正在发言…") }
                        ?? String(localized: "群成员正在接力讨论…")
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

                Spacer()

                Text("可直接输入插话")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial)
        } else if hasActiveTopicAfterDivider {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DS.Spacing.sm) {
                    Button {
                        reviewGroupAction(.continueDiscussion)
                    } label: {
                        Label("继续聊一轮", systemImage: "bubble.left.and.bubble.right.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.readableText)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(theme.softFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        reviewGroupAction(.vote)
                    } label: {
                        Label("发起表决", systemImage: "hand.raised.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(DS.Surface.subtle, in: Capsule())
                            .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Menu {
                        ForEach(conversation.activeGroupMembers) { member in
                            Button("\(member.avatarEmoji) 由 \(member.displayLabel) 总结") {
                                reviewGroupAction(.summary(member))
                            }
                            .disabled(engine.groupSummarizer(member, in: conversation, providers: providers) == nil)
                        }
                    } label: {
                        Label("总结纪要", systemImage: "list.clipboard")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(DS.Surface.subtle, in: Capsule())
                            .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                    }
                }
                .padding(.horizontal, DS.Spacing.md)
                .padding(.vertical, DS.Spacing.xs)
            }
            .background(.ultraThinMaterial)
        }
    }

    func reviewGroupAction(_ action: ChatEngine.GroupFollowUp) {
        guard sendReview == nil, reviewedSend == nil else { return }
        let history = activeMessages
        let settings = conversation.assistanceSettings
        guard let opening = engine.groupOpening(.followUp(action), in: conversation, providers: providers,
                                                prior: history, speakingMode: settings.groupSpeakingMode) else {
            sendBlockedReason = .noAvailableModel
            return
        }
        let candidates = opening.dynamic ? opening.roster : opening.steps.map(\.member)
        let targets = candidates.map(\.target)
        guard targets.contains(where: isReady) else { beginModelSetup(); return }
        let options = engine.groupTurnOptions(in: history)
        func reviewMemories() -> [ChatSendReview.MemoryItem] {
            guard settings.usePersonalMemory, !options.omittedMemory,
                  let eligible = try? PersonalMemory.entries(in: modelContext, allowedIDs: settings.scopedMemoryIDs) else { return [] }
            let previouslyAllowed = options.selectedMemoryIDs ?? Set(eligible.map(\.id))
            return eligible.filter { previouslyAllowed.contains($0.id) }.map { .init(id: $0.id, content: $0.content) }
        }
        let memoryItems = reviewMemories()
        let estimateHistory = history + (action.hostMessage.map { [ChatMessage(role: .user, content: $0)] } ?? [])
        let budgetNotice = reviewBudgetNotice()
        let shown = recipients(for: targets)
        let originalSettings = conversation.assistanceSettingsData
        let timestamp = conversation.updatedAt
        let isCurrent = {
            guard conversation.updatedAt == timestamp, memoryItems == reviewMemories(), originalSettings == conversation.assistanceSettingsData,
                  !engine.isGenerating(in: conversation.id), shown == recipients(for: targets),
                  let latest = engine.groupOpening(.followUp(action), in: conversation, providers: providers,
                                                   prior: activeMessages, speakingMode: settings.groupSpeakingMode) else { return false }
            return latest.roster == opening.roster && latest.steps.map(\.member) == opening.steps.map(\.member)
                && latest.maxTurns == opening.maxTurns
        }
        var seen = Set<String>()
        sendReview = ChatSendReview(answerRecipients: shown.filter { seen.insert($0).inserted }, titleRecipient: nil,
            attachmentCount: 0, knowledgeCount: options.omittedKnowledge ? 0 : settings.knowledgeVolumeIDs.count,
            searchRecipient: nil, searchQuery: nil, requestCount: String(localized: "本次最多 \(opening.maxTurns) 轮发言"),
            estimateSelection: { selected in
                groupCosts(opening, history: estimateHistory, omittedMemory: options.omittedMemory,
                           selected: selected, budgetNotice: budgetNotice)
            }, adjustModels: {
                reviewedSend = { presentSheet(.groupSetup) }
                sendReview = nil
            }, memories: memoryItems, send: { selected in
                guard isCurrent() else {
                    infoAlert = ChatAlertItem(title: String(localized: "暂时无法发送"), message: AppCompliance.RequestChanged().localizedDescription)
                    return
                }
                authorize(targets, isCurrent: isCurrent) {
                    let outcome: SendOutcome
                    switch action {
                    case .continueDiscussion:
                        outcome = engine.continueGroupDiscussion(in: conversation, providers: providers, context: modelContext, selectedMemoryIDs: selected ?? [])
                    case .vote:
                        outcome = engine.startGroupVote(in: conversation, providers: providers, context: modelContext, selectedMemoryIDs: selected ?? [])
                    case .summary(let member):
                        outcome = engine.summarizeGroupDiscussion(by: member, in: conversation, providers: providers, context: modelContext, selectedMemoryIDs: selected ?? [])
                    }
                    if outcome == .sent { isPinnedToBottom = true } else { sendBlockedReason = outcome }
                }
            })
    }
}
