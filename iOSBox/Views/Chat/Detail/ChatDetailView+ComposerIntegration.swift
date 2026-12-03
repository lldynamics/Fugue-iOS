import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension ChatDetailView {
    var writingFirst: Bool {
        conversation.messages.isEmpty && conversation.assistanceSettings.studyCheckpoint == nil && !conversation.isArenaMode && !conversation.isGroupMode &&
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
            .disabled(session.isGenerating)
    }

    func knowledgeMenu(compact: Bool = false) -> some View {
        BoundKnowledgeMenu(ids: conversation.assistanceSettings.knowledgeVolumeIDs,
                           omitted: $requestOptions.omitKnowledge, compact: compact,
                           canManage: !session.isGenerating,
                           onManage: conversation.activeBookFriend == nil ? { presentSheet(.knowledge) } : nil)
    }

    func composer(writingFirst: Bool) -> some View {
        ComposerBarView(
            conversation: conversation,
            draft: draft,
            providers: providers,
            presets: presets,
            routedTarget: routedTarget,
            isGenerating: session.isGenerating,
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
                chat.mutations.insertContextDivider(in: conversation, context: modelContext)
            },
            onSend: { handleSend() },
            onStop: { chat.stop(for: conversation.id) }
        )
        .task(id: workspaceNavigation?.draftToFocus) {
            guard workspaceNavigation?.draftToFocus == conversation.id else { return }
            // Let the composer attach its focus binding after the search sheet or navigation closes.
            await Task.yield()
            guard !Task.isCancelled, workspaceNavigation?.draftToFocus == conversation.id else { return }
            workspaceNavigation?.draftToFocus = nil
            inputFocused = true
        }
    }

    var writingWorkspace: some View {
        let hasDraft = draft.hasContent
        return GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                    if !hasDraft {
                        HStack(spacing: DS.Spacing.md) {
                            FugueSealMark(character: "夜", size: 42, theme: theme)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("今晚想推演什么问题？")
                                    .font(.system(.title3, design: preferences.literarySerifBody ? .serif : .default).weight(.bold))
                                    .foregroundStyle(.primary)
                                Text("支持拖入文档与图片提问 · ⌘K 快速切换对话与书架")
                                    .font(.footnote)
                                    .foregroundStyle(DS.Surface.inkSecondary)
                            }
                        }
                        .padding(.top, DS.Spacing.xs)
                    }

                    composer(writingFirst: true)

                    if !hasDraft {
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
                            quickSuggestionButton(String(localized: "帮我把这段学习笔记整理成三个要点"))
                            LocalReadingSampleButton()
                                .buttonStyle(.bordered)
                        }
                        .padding(.top, DS.Spacing.xxs)
                    }
                }
                .frame(maxWidth: 820)
                .padding(.horizontal, geometry.size.width >= 600 ? 36 : 16)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height, alignment: hasDraft || geometry.size.width < 600 ? .top : .center)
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
            if !draft.hasContent {
                ScrollView {
                    VStack(spacing: DS.Spacing.md) {
                        emptyWelcomeView
                            .padding(.top, DS.Spacing.xl)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, DS.Spacing.lg)
                }
                .scrollDismissesKeyboard(.interactively)
            } else {
                Spacer(minLength: 0)
            }
            composer(writingFirst: true).padding(.bottom, DS.Spacing.sm)
        }
    }

    var phoneStartModeMenu: some View {
        ChatStartModeMenu(
            isGenerating: session.isGenerating,
            onOpenArena: { presentSheet(.arena) },
            onOpenGroup: { presentSheet(.groupSetup) },
            onOpenOptions: { presentSheet(.options) }
        )
    }

    var stageDropOverlay: some View {
        RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
            .strokeBorder(theme.tintColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
            .background(theme.softFill.opacity(0.6), in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
            .overlay {
                Label("松开即可加入当前提问", systemImage: "tray.and.arrow.down.fill")
                    .font(.headline)
                    .foregroundStyle(theme.readableText)
                    .padding(.horizontal, DS.Spacing.lg)
                    .padding(.vertical, DS.Spacing.md)
                    .background(.regularMaterial, in: Capsule())
            }
            .padding(DS.Spacing.lg)
            .allowsHitTesting(false)
    }

    func handleStageDrop(_ itemProviders: [NSItemProvider]) -> Bool {
        guard draft.isLoaded, !draft.isDeleted, !itemProviders.isEmpty else { return false }
        let targetDraft = draft
        var remainingSlots = max(0, AttachmentProcessor.maximumAttachmentCount - targetDraft.attachments.count)
        var handledAny = false

        for provider in itemProviders.prefix(AttachmentProcessor.maximumAttachmentCount) {
            if provider.hasItemConformingToTypeIdentifier(UTType.json.identifier),
               !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handledAny = true
                activateLandingDraft()
                Task { @MainActor in
                    guard let payload = await CrossWindowDragPayload.loadIfPresent(from: provider),
                          targetDraft.isLoaded, !targetDraft.isDeleted else { return }
                    switch payload {
                    case .readingCitation(let citation):
                        try? targetDraft.addReadingCitation(citation)
                    case .quotedReply(let text, _):
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            targetDraft.quotedText = String(trimmed.prefix(1600))
                            targetDraft.save()
                        }
                    }
                    preferences.triggerLightHaptic()
                    focusReadingComposer()
                }
                continue
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handledAny = true
                _ = provider.loadObject(ofClass: NSURL.self) { item, _ in
                    guard let url = item as? URL,
                          url.scheme?.lowercased() == "iosbox",
                          url.host?.lowercased() == "book",
                          let volumeID = UUID(uuidString: url.lastPathComponent) else { return }
                    Task { @MainActor in
                        guard !conversation.isDeleted, conversation.activeBookFriend == nil else { return }
                        if !conversation.assistanceSettings.knowledgeVolumeIDs.contains(volumeID) {
                            activateLandingDraft()
                            conversation.assistanceSettings.knowledgeVolumeIDs.append(volumeID)
                            try? modelContext.save()
                            preferences.triggerLightHaptic()
                        }
                    }
                }
                continue
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                guard remainingSlots > 0 else {
                    targetDraft.attachmentError = AttachmentError.limit.localizedDescription
                    handledAny = true
                    continue
                }
                remainingSlots -= 1
                handledAny = true
                activateLandingDraft()
                targetDraft.processingAttachments += 1
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    let result: Result<MessageAttachment, Error>
                    if let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                        result = Result { try AttachmentProcessor.processFileURL(url) }
                    } else {
                        result = .failure(error ?? AttachmentError.unsupportedBinary)
                    }
                    Task { @MainActor in
                        defer { targetDraft.processingAttachments = max(0, targetDraft.processingAttachments - 1) }
                        switch result {
                        case .success(let attachment):
                            targetDraft.append(attachment)
                        case .failure(let err):
                            targetDraft.attachmentError = String(localized: "读取文件失败：\(err.localizedDescription)")
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
                guard remainingSlots > 0 else {
                    targetDraft.attachmentError = AttachmentError.limit.localizedDescription
                    handledAny = true
                    continue
                }
                remainingSlots -= 1
                handledAny = true
                activateLandingDraft()
                targetDraft.processingAttachments += 1
                let suggestedName = provider.suggestedName
                _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.pdf.identifier) { tempURL, error in
                    let result: Result<MessageAttachment, Error>
                    if let tempURL {
                        result = Result {
                            var att = try AttachmentProcessor.processFileURL(tempURL)
                            if let suggestedName, !suggestedName.isEmpty {
                                att.fileName = suggestedName.lowercased().hasSuffix(".pdf") ? suggestedName : "\(suggestedName).pdf"
                            }
                            return att
                        }
                    } else {
                        result = .failure(error ?? AttachmentError.unsupportedBinary)
                    }
                    Task { @MainActor in
                        defer { targetDraft.processingAttachments = max(0, targetDraft.processingAttachments - 1) }
                        switch result {
                        case .success(let attachment):
                            targetDraft.append(attachment)
                        case .failure(let err):
                            targetDraft.attachmentError = String(localized: "读取文件失败：\(err.localizedDescription)")
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                guard remainingSlots > 0 else {
                    targetDraft.attachmentError = AttachmentError.limit.localizedDescription
                    handledAny = true
                    continue
                }
                remainingSlots -= 1
                handledAny = true
                activateLandingDraft()
                targetDraft.processingAttachments += 1
                let imageType = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
                    ?? UTType.image.identifier
                Task { @MainActor in
                    defer { targetDraft.processingAttachments = max(0, targetDraft.processingAttachments - 1) }
                    switch await ComposerBarView.loadAttachmentViaFileRepresentation(provider, typeIdentifier: imageType, imageOnly: true) {
                    case .success(let attachment):
                        targetDraft.append(attachment)
                    case .failure(let error):
                        targetDraft.attachmentError = error.localizedDescription
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
                || provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                let typeID = provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
                    ? UTType.utf8PlainText.identifier
                    : UTType.plainText.identifier
                handledAny = true
                activateLandingDraft()
                Task { @MainActor in
                    guard let text = try? await ShareInputLoader.loadPlainText(provider, type: typeID),
                          targetDraft.isLoaded, !targetDraft.isDeleted else { return }
                    let available = AttachmentProcessor.maxTextCharacters - targetDraft.text.count - 1
                    guard available > 0 else { return }
                    let bounded = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(available))
                    guard !bounded.isEmpty else { return }
                    targetDraft.text = ChatDetailView.mergingComposerDraft(existing: targetDraft.text, incoming: bounded)
                    targetDraft.save()
                }
            }
        }
        return handledAny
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

    func webpageApprovalBar(_ request: PendingToolApproval) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            let titleText: String = {
                switch request.kind {
                case .mcpTool:
                    return String(localized: "确认调用外部 MCP 工具？")
                case .webSearch:
                    return String(localized: "确认发送搜索词？")
                case .webpage:
                    return String(localized: "确认读取外部网页？")
                }
            }()
            Text(titleText).font(.headline)
            ScrollView {
                Group {
                    switch request.kind {
                    case .mcpTool(_, let mcpTitle, let detail):
                        Text(verbatim: "\(mcpTitle)\n\(request.url.absoluteString)\n\(detail ?? "{}")")
                    case .webSearch(let query):
                        Text(verbatim: "\(WebSearchClient.ledgerTarget.providerName)\n" + query)
                    case .webpage:
                        Text("AI 请求访问你未直接输入的外部链接：\n\(request.url.absoluteString)")
                    }
                }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 88)
            HStack {
                Button("允许本次") {
                    chat.tools.resolveApproval(id: request.id, decision: .allow, rememberHost: false)
                }
                Button("拒绝", role: .cancel) {
                    chat.tools.resolveApproval(id: request.id, decision: .deny, rememberHost: false)
                }
            }
            .buttonStyle(.bordered)
            switch request.kind {
            case .mcpTool:
                Button("本对话信任此 MCP 服务") {
                    chat.tools.resolveApproval(id: request.id, decision: .allow, rememberHost: true)
                }
            case .webpage where request.url.query == nil:
                Button("本对话记住此链接") {
                    chat.tools.resolveApproval(id: request.id, decision: .allow, rememberHost: true)
                }
            case .webpage, .webSearch:
                EmptyView()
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
            activeDockedArtifact = nil
            collapsedArtifactSheet = nil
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
        let generating = session.isGenerating
        if generating {
            HStack(spacing: DS.Spacing.sm) {
                ProgressView()
                    .controlSize(.mini)
                Text(
                    session.activeGroupSpeaker.map { String(localized: "\($0) 正在发言…") }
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
                            .disabled(chat.groups.groupSummarizer(member, in: conversation, providers: providers) == nil)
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

    func reviewGroupAction(_ action: GroupFollowUp) {
        guard sendReview == nil, reviewedSend == nil else { return }
        let history = activeMessages
        let settings = conversation.assistanceSettings
        guard let opening = chat.groups.groupOpening(.followUp(action), in: conversation, providers: providers,
                                                     prior: history, speakingMode: settings.groupSpeakingMode) else {
            sendBlockedReason = .noAvailableModel
            return
        }
        let candidates = opening.dynamic ? opening.roster : opening.steps.map(\.member)
        let targets = candidates.map(\.target)
        guard targets.contains(where: isReady) else { beginModelSetup(); return }
        let options = chat.groups.groupTurnOptions(in: history)
        let automaticPlan = SendTargetPlanner.automaticAIRecipientPlan(
            in: conversation, providers: providers,
            answerTargets: targets.filter(isReady), omitMemory: options.omittedMemory,
            memoryStore: chat.jobs.friendMemoryStore
        )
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
        let reviewedConnections = GroupConnectionSnapshot.snapshot(for: targets, providers: providers)
        let originalSettings = conversation.assistanceSettingsData
        let timestamp = conversation.updatedAt
        let isCurrent = {
            guard conversation.updatedAt == timestamp, memoryItems == reviewMemories(), originalSettings == conversation.assistanceSettingsData,
                  !session.isGenerating, shown == recipients(for: targets),
                  reviewedConnections == GroupConnectionSnapshot.snapshot(for: targets, providers: providers),
                  let latest = chat.groups.groupOpening(.followUp(action), in: conversation, providers: providers,
                                                      prior: activeMessages, speakingMode: settings.groupSpeakingMode) else { return false }
            return latest.roster == opening.roster && latest.steps.map(\.member) == opening.steps.map(\.member)
                && latest.maxTurns == opening.maxTurns
                && automaticPlan == SendTargetPlanner.automaticAIRecipientPlan(
                    in: conversation, providers: providers,
                    answerTargets: targets.filter(isReady), omitMemory: options.omittedMemory,
                    memoryStore: chat.jobs.friendMemoryStore
                )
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
            }, memories: memoryItems, automaticRecipients: automaticPlan.disclosures, send: { selected in
                guard isCurrent() else {
                    infoAlert = ChatAlertItem(title: String(localized: "暂时无法发送"), message: AppCompliance.RequestChanged().localizedDescription)
                    return
                }
                authorize(targets, automaticPlan: automaticPlan, isCurrent: isCurrent) {
                    let outcome: SendOutcome
                    switch action {
                    case .continueDiscussion:
                        outcome = chat.groups.continueGroupDiscussion(in: conversation, providers: providers, context: modelContext,
                                                                      selectedMemoryIDs: selected ?? [], automaticAIPlan: automaticPlan)
                    case .vote:
                        outcome = chat.groups.startGroupVote(in: conversation, providers: providers, context: modelContext,
                                                             selectedMemoryIDs: selected ?? [], automaticAIPlan: automaticPlan)
                    case .summary(let member):
                        outcome = chat.groups.summarizeGroupDiscussion(by: member, in: conversation, providers: providers, context: modelContext,
                                                                       selectedMemoryIDs: selected ?? [], automaticAIPlan: automaticPlan)
                    }
                    if outcome == .sent { isPinnedToBottom = true } else { sendBlockedReason = outcome }
                }
            })
    }
}
