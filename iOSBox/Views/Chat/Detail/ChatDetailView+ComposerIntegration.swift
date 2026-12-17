import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FugueCore

extension ChatDetailView {
    var writingFirst: Bool {
        conversation.assistanceSettings.studyCheckpoint == nil && !conversation.isGroupMode &&
        conversation.activeBookFriend == nil && conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty &&
        clearedHistory == nil && timelineSnapshot.totalMessageCount == 0
    }

    var routedTarget: ResolvedModelTarget? {
        let settings = conversation.assistanceSettings
        guard !conversation.isGroupMode, requestOptions.temporaryTarget == nil,
              settings.automaticRouting, let primary = conversation.primaryTarget else { return nil }
        return AssistancePolicy.route(primary: primary, settings: settings, text: draft.text,
                                      attachments: draft.attachments, providers: providers)
    }

    func modelPickerButton(title: String? = nil) -> some View {
        ChatRoutedModelPickerButton(
            conversation: conversation,
            draft: draft,
            providers: providers,
            temporaryTarget: requestOptions.temporaryTarget,
            conversationTitle: title,
            needsAPIKeyBanner: needsAPIKeyBanner,
            canPickConnectedModel: canPickConnectedModel,
            isGenerating: session.isGenerating,
            action: beginModelSetup
        )
    }

    func knowledgeMenu(compact: Bool = false) -> some View {
        BoundKnowledgeMenu(ids: conversation.assistanceSettings.knowledgeVolumeIDs,
                           omitted: $draft.requestOptions.omitKnowledge, compact: compact,
                           canManage: !session.isGenerating,
                           onManage: conversation.activeBookFriend == nil ? { presentSheet(.knowledge) } : nil)
    }

    func composer(writingFirst: Bool) -> some View {
        ChatComposerHost(
            conversation: conversation,
            draft: draft,
            providers: providers,
            isGenerating: session.isGenerating,
            requestOptions: $draft.requestOptions,
            onOpenModelPicker: beginModelSetup,
            onOpenOptions: { presentSheet(.options) },
            onManageKnowledge: { presentSheet(.knowledge) },
            onOpenQuoteOrigin: openQuoteOrigin,
            onOpenLiveCall: conversation.isGroupMode ? nil : {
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
                if !chat.mutations.insertContextDivider(in: conversation, context: modelContext) {
                    presentHistoryError(String(localized: "更改未保存，请重试。"))
                }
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
                    if hasDraft, !inputFocused, let landingHeader {
                        landingHeader
                    }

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
                                if preferences.showsFriendsWorkspace {
                                    padQuickEntryCard(
                                        title: String(localized: "好友"),
                                        subtitle: preferences.showsBookFriends
                                            ? String(localized: "书中好友伴读与持续记忆")
                                            : String(localized: "语习私教"),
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

                            quickSuggestionButton(String(localized: "用通俗的话解释这段文字"))
                            quickSuggestionButton(String(localized: "帮我把这段学习笔记整理成三个要点"))
                            LocalReadingSampleButton()
                                .buttonStyle(.bordered)
                        }
                        .padding(.top, DS.Spacing.xxs)
                    }
                }
                .frame(maxWidth: hasDraft ? 720 : 820)
                .padding(.horizontal, hasDraft || geometry.size.width < 600 ? DS.Spacing.lg : 36)
                .padding(.vertical, hasDraft ? DS.Spacing.sm : 20)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height, alignment: hasDraft || geometry.size.width < 600 ? .top : .center)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .safeAreaInset(edge: .top) {
            // Leave space for the model and send controls above the landscape keyboard.
            if !hasDraft, !inputFocused, let landingHeader { landingHeader }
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

        func claimAttachmentSlot() -> Bool {
            handledAny = true
            guard remainingSlots > 0 else {
                targetDraft.attachmentError = AttachmentError.limit.localizedDescription
                return false
            }
            remainingSlots -= 1
            activateLandingDraft()
            targetDraft.processingAttachments += 1
            return true
        }

        @Sendable func completeAttachmentLoad(_ result: Result<MessageAttachment, Error>, prefixError: Bool = true) {
            Task { @MainActor in
                defer { targetDraft.processingAttachments = max(0, targetDraft.processingAttachments - 1) }
                switch result {
                case .success(let attachment):
                    targetDraft.append(attachment)
                case .failure(let err):
                    targetDraft.attachmentError = prefixError
                        ? String(localized: "读取文件失败：\(err.localizedDescription)")
                        : err.localizedDescription
                }
            }
        }

        for provider in itemProviders.prefix(AttachmentProcessor.maximumAttachmentCount) {
            if CrossWindowDragPayload.hasLocalPayload(from: provider) {
                handledAny = true
                activateLandingDraft()
                Task { @MainActor in
                    guard let payload = await CrossWindowDragPayload.loadIfPresent(from: provider),
                          targetDraft.isLoaded, !targetDraft.isDeleted else { return }
                    payload.apply(to: targetDraft)
                    preferences.triggerLightHaptic()
                    focusReadingComposer()
                }
                continue
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.json.identifier),
               !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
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
                guard claimAttachmentSlot() else { continue }
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    let result: Result<MessageAttachment, Error>
                    if let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                        result = Result { try AttachmentProcessor.processFileURL(url) }
                    } else {
                        result = .failure(error ?? AttachmentError.unsupportedBinary)
                    }
                    completeAttachmentLoad(result)
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
                guard claimAttachmentSlot() else { continue }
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
                    completeAttachmentLoad(result)
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                guard claimAttachmentSlot() else { continue }
                let imageType = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
                    ?? UTType.image.identifier
                Task { @MainActor in
                    let result: Result<MessageAttachment, Error> = switch await ComposerBarView.loadAttachmentViaFileRepresentation(provider, typeIdentifier: imageType, imageOnly: true) {
                    case .success(let att): .success(att)
                    case .failure(let err): .failure(err)
                    }
                    completeAttachmentLoad(result, prefixError: false)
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
                    await targetDraft.saveAsync()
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

    @ViewBuilder
    func webpageApprovalBar(_ request: PendingToolApproval) -> some View {
        if case .mcpTool(_, let title, let argumentsJSON) = request.kind {
            MCPInlineApprovalView(title: title, endpoint: request.url, argumentsJSON: argumentsJSON) { decision, remember in
                chat.tools.resolveApproval(id: request.id, decision: decision, rememberHost: remember)
            }
            .id(request.id)
        } else {
            ExternalWebApprovalBar(request: request) { decision, remember in
                chat.tools.resolveApproval(id: request.id, decision: decision, rememberHost: remember)
            }
            .id(request.id)
        }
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
            chat.sessions.existingSession(for: oldID)?.invalidateTimelineSnapshot()
            SpeechService.shared.stopDictationIfActive()
            activeDockedArtifact = nil
            collapsedArtifactSheet = nil
            saveDraft()
            draft = ChatDraftStore.shared.state(for: newID)
            loadDraft()
        }
        .onChange(of: draftProviderFingerprint) { prepareDraftModels(chooseInitial: false) }
        .onReceive(NotificationCenter.default.publisher(for: .iosBoxCredentialsChanged)) { _ in prepareDraftModels(chooseInitial: false) }
        .onDisappear {
            chat.sessions.existingSession(for: conversation.id)?.invalidateTimelineSnapshot()
            modelDirectory.cancelInFlight()
            if sheetHandoff.active == nil && sheetHandoff.isPresentingOrDismissing {
                _ = sheetHandoff.handleDismiss()
            }
            saveDraft()
        }
        .confirmationDialog("重新生成回答？", isPresented: Binding(
            get: { pendingSearchRetry != nil }, set: { if !$0 { pendingSearchRetry = nil } }
        ), titleVisibility: .visible) {
            if let pending = pendingSearchRetry {
                Button("仅重新生成") {
                    pendingSearchRetry = nil
                    retry(pending.message, override: pending.target, acknowledgedSearch: true)
                }
            }
            Button("取消", role: .cancel) { pendingSearchRetry = nil }
        } message: {
            Text("不会重复上次手动搜索或网页读取，也不会带上那次检索结果。需要最新来源时，请取消并在输入框重新发起搜索。现有工具和模型联网仍按请求授权处理。")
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
        .background(
            ChatDraftObserverHost(
                draft: draft,
                activateLandingDraft: activateLandingDraft,
                saveDraft: saveDraft,
                loadDraft: loadDraft
            )
        )
    }

    @ViewBuilder
    var groupSpeakerStatus: some View {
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
        }
    }
}

/// Displays the destination captured for this request, including its full query.
private struct ExternalWebApprovalBar: View {
    let request: PendingToolApproval
    let resolve: (WebpageApprovalDecision, Bool) -> Void
    @State private var bottomSeen = false

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Text(request.searchQuery == nil ? String(localized: "确认读取外部网页？") : String(localized: "确认发送搜索词？"))
                .font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text(verbatim: ApprovalVisibleText.render(request.url.absoluteString))
                        .accessibilityIdentifier("web.approval.destination")
                    if let query = request.searchQuery {
                        Text(verbatim: ApprovalVisibleText.render(query))
                            .accessibilityIdentifier("web.approval.query")
                    }
                    Color.clear.frame(height: 1)
                        .onScrollVisibilityChange(threshold: 0.5) { visible in
                            if visible { bottomSeen = true }
                        }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 88)
            if !bottomSeen {
                Text("查看完整内容后可放行，也可直接拒绝。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("允许本次") { resolve(.allow, false) }
                    .disabled(!bottomSeen)
                    .accessibilityIdentifier("web.approval.allow")
                Button("拒绝", role: .cancel) { resolve(.deny, false) }
            }
            .buttonStyle(.bordered)
            if request.searchQuery == nil, request.url.query == nil {
                Button("本对话记住此链接") { resolve(.allow, true) }
                    .disabled(!bottomSeen)
            }
        }
        .font(.subheadline)
        .padding(.horizontal)
        .padding(.vertical, DS.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }
}
