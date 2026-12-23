import SwiftData
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import FugueCore

extension EnvironmentValues {
    @Entry var compactWritingEditor = false
}

struct ComposerBarView: View {
    private static let importableDocumentTypes: [UTType] = [
        .pdf, .plainText, .text, .json, .commaSeparatedText, .xml, .sourceCode, .image
    ] + ["docx", "xlsx", "pptx", "md", "markdown"].compactMap { UTType(filenameExtension: $0) }

    @Bindable var conversation: Conversation
    @Bindable var draft: ChatDraftState
    let providers: [ProviderConfig]
    let routedTarget: ResolvedModelTarget?
    let isGenerating: Bool
    @Binding var requestOptions: ComposerRequestOptions
    let onOpenModelPicker: () -> Void
    let onOpenOptions: () -> Void
    let onManageKnowledge: () -> Void
    var onOpenQuoteOrigin: ((QuoteOrigin) -> Void)? = nil
    var onOpenLiveCall: (() -> Void)? = nil
    var onOpenAudioTranscription: (() -> Void)? = nil
    var externalDocumentScanTrigger: Int = 0
    var writingFirst = false
    var needsModel = false
    var canChooseModel = false
    let inputFocus: FocusState<Bool>.Binding
    @Binding var phoneEntry: PhoneComposeEntry?
    let onInsertContextDivider: () -> Void
    var isQueuedForNextTurn: Bool = false
    var onQueueFollowUp: (() -> Void)? = nil
    var onCancelQueuedFollowUp: (() -> Void)? = nil
    let onSend: () -> Void
    let onReview: () -> Void
    let onStop: () -> Void

    @Environment(\.horizontalSizeClass) var widthClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) var typeSize
    @Environment(\.compactWritingEditor) var compactWritingEditor
    @Environment(\.usesPhoneWorkspace) var usesPhoneWorkspace
    @Environment(\.usesPhoneChatColumns) var usesPhoneChatColumns
    @Environment(\.modelContext) var modelContext
    @State var isCapabilityDrawerOpen = false
    @State var budgetEvaluation: MonthlyBudgetEvaluation?
    @State var dismissedBudgetNotice = false
    @State var selectedPhotoItems: [PhotosPickerItem] = []
    @State var showPhotoPicker = false
    @State var showCameraPicker = false
    @State var showDocumentScanner = false
    @State var showFileImporter = false
    @State var showSlashCommandsManager = false
    @State var expandedDraft: ChatDraftState?
    @State var pendingSendAfterExpanded: PendingComposerSend?
    @State var slashSelectionIndex = 0
    @State var mentionSelectionIndex = 0
    @State var dismissedSlashText: String?
    @State var dismissedMentionText: String?
    @State var attachmentReview: DraftAttachmentReview?
    @State var composerTool: ComposerTool?
    @State var searchQueryAutoSync = false
    @Environment(AppEnvironment.self) private var injectedEnvironment: AppEnvironment?
    private var services: AppEnvironment { injectedEnvironment ?? .shared }
    var speech: SpeechService { services.speech }
    var preferences: AppPreferences { services.preferences }
    @State var dictationBaseText = ""
    @State var tokenEstimate: (chatID: UUID, estimate: TokenEstimator.Estimate)?
    @State var estimateRevision = UUID()
    @State var debouncedEstimateText = ""
    @State var isDropTargeted = false

    var usesCapabilityPopover: Bool {
        widthClass == .regular
    }

    var offersReplySuggestions: Bool {
        !writingFirst && !isGenerating
    }

    var inlineSuggestions: Bool {
        usesPhoneSingleComposer && !hasActiveStatusChips && !typeSize.isAccessibilitySize
    }

    private var constrainsColumnWidth: Bool {
        widthClass == .regular && !writingFirst
    }

    var body: some View {
        VStack(spacing: DS.Spacing.sm) {
            if offersReplySuggestions && !inlineSuggestions {
                ComposerSuggestionsView(conversation: conversation, draft: draft, inputFocus: inputFocus) { EmptyView() }
                    .id(conversation.id)
                    .padding(.horizontal, DS.Spacing.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if showSlashPopover {
                SlashCommandPopover(
                    query: draft.text,
                    selectedIndex: slashSelectionIndex,
                    onManageCustomCommands: {
                        inputFocus.wrappedValue = false
                        showSlashCommandsManager = true
                    },
                    onSelectCommand: { cmd in
                        applySlashCommand(cmd)
                    }
                )
            } else if showMentionPopover {
                mentionPopover
            }

            // Inline capability & attachment drawer (expanded via '+' on compact screens; iPad regular uses anchored popover)
            if isCapabilityDrawerOpen && !usesCapabilityPopover {
                AnyView(capabilityDrawer)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // Slim status strip: appears only when capabilities are active, group @ is needed, or draft estimate exists
            // The phone single composer renders these chips inside its own header row.
            if !usesPhoneSingleComposer,
               hasDraftContent || (hasActiveStatusChips && (isCapabilityDrawerOpen || (!writingFirst && conversation.readingVolumeID == nil))) {
                activeStatusStrip
            }

            if requestOptions.useSearch {
                searchQueryRow
            }

            if speech.isRecording {
                recordingBanner
            }

            if !usesPhoneSingleComposer, let quoted = draft.quotedText, !quoted.isEmpty {
                quotedPreviewBanner(quoted)
            }

            if draft.processingAttachments > 0 {
                ProgressView().accessibilityLabel("正在处理附件")
            }

            if !draft.attachments.isEmpty {
                pendingAttachments.padding(.horizontal, DS.Spacing.md)

                if draft.attachments.contains(where: { $0.kind == .image }) {
                    HStack(spacing: DS.Spacing.sm) {
                        Button {
                            attachmentReview = DraftAttachmentReview(sources: draft.attachments.filter { $0.kind == .image }, recognize: true)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text.viewfinder").font(.caption.weight(.semibold))
                                Text("本地 OCR 转文字（免识图 / 省 Token）")
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundStyle(theme.readableText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(theme.softFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(draft.processingAttachments > 0)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, DS.Spacing.md)
                }
            }

            if let visionWarning {
                Label(visionWarning, systemImage: "eye.trianglebadge.exclamationmark")
                    .font(.caption2)
                    .foregroundStyle(DS.StatusText.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
            }

            if !dismissedBudgetNotice,
               let eval = budgetEvaluation,
               (eval.level == .warning || eval.level == .exceeded) {
                HStack(spacing: 8) {
                    Button {
                        onOpenModelPicker()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: eval.level == .exceeded ? "exclamationmark.octagon.fill" : "gauge.with.dots.needle.67percent")
                                .font(.caption2)
                            Text(
                                eval.level == .exceeded
                                    ? String(localized: "已达本月预算上限（\(RequestLedger.costText(eval.spent, currency: eval.currency))）· 点此切换轻量模型")
                                    : String(localized: "已用本月预算 \(Int((eval.ratio * 100).rounded()))% · 剩余 \(RequestLedger.costText(eval.remaining, currency: eval.currency))")
                            )
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                        }
                        .foregroundStyle(eval.level == .exceeded ? DS.StatusText.error : DS.StatusText.warning)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)

                    Button {
                        dismissedBudgetNotice = true
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭预算提示")
                }
                .padding(.horizontal, 14)
                .accessibilityIdentifier("chatComposer.budgetBanner")
            }

            if !draft.isLoaded {
                draftRecoveryBanner
            }

            if isGenerating && isQueuedForNextTurn {
                queuedFollowUpBanner
            }

            // Main single-row minimal input bar (Floating Glass Pill Island)
            if usesPhoneSingleComposer {
                AnyView(phoneSingleComposer)
            } else if writingFirst {
                writingEditor
            } else {
                inputRow.padding(.horizontal, 8).padding(.vertical, 6)
                    .background {
                        if usesPhoneWorkspace && widthClass != .regular {
                            RoundedRectangle(cornerRadius: DS.Radius.xl)
                                .fill(DS.Surface.card)
                                .strokeBorder(DS.Surface.strongBorder)
                        } else {
                            Color.clear.dsFloatingIsland(cornerRadius: DS.Radius.island)
                        }
                    }
                    .padding(.horizontal, DS.Spacing.md)
                    .padding(.bottom, DS.Spacing.xs)
            }
        }
        .padding(.top, DS.Spacing.xs)
        .overlay {
            if isDropTargeted {
                dropHighlightOverlay
            }
        }
        .frame(maxWidth: constrainsColumnWidth ? 840 : nil)
        .frame(maxWidth: constrainsColumnWidth ? .infinity : nil)
        .onDrop(of: Self.supportedDropTypes, isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .onAppear {
            refreshMonthlyBudgetNotice()
            guard let entry = phoneEntry else { return }
            phoneEntry = nil
            switch entry {
            case .writing: inputFocus.wrappedValue = true
            case .attachments: isCapabilityDrawerOpen = true
            case .files: showFileImporter = true
            }
        }
        .onChange(of: isGenerating) { wasGen, isGen in
            if wasGen && !isGen {
                refreshMonthlyBudgetNotice()
            }
        }
        .onChange(of: preferences.monthlyBudgetLimit) { _, _ in
            dismissedBudgetNotice = false
            refreshMonthlyBudgetNotice()
        }
        .onChange(of: preferences.monthlyBudgetCurrency) { _, _ in
            refreshMonthlyBudgetNotice()
        }
        .onChange(of: draft.text) { _, newText in
            slashSelectionIndex = 0
            mentionSelectionIndex = 0
            if dismissedSlashText != newText { dismissedSlashText = nil }
            if dismissedMentionText != newText { dismissedMentionText = nil }
            if requestOptions.useSearch && searchQueryAutoSync {
                let suggestion = TavilySearchClient.suggestedManualQuery(newText)
                requestOptions.searchQuery = requestOptions.readsProviderPage && TavilySearchClient.explicitPageURL(suggestion) == nil
                    ? "" : suggestion
            }
        }
        .fullScreenCover(isPresented: Binding(get: { expandedDraft != nil },
                                              set: { if !$0 { expandedDraft = nil } }),
                         onDismiss: {
            if let submitted = pendingSendAfterExpanded {
                pendingSendAfterExpanded = nil
                guard scenePhase == .active, !(injectedEnvironment?.lockController ?? .shared).effectiveIsLocked(),
                      canSend, !isGenerating, !writingFirst || !needsModel,
                      submitted == PendingComposerSend(conversationID: conversation.id, draft: draft) else { return }
                speech.stopDictationIfActive()
                onSend()
            }
        }) {
            if let expandedDraft {
                ExpandedComposer(
                    draft: expandedDraft,
                    target: effectiveTarget,
                    canSendDirectly: !isGenerating && (!writingFirst || !needsModel),
                    onInsertContextDivider: onInsertContextDivider,
                    onSend: {
                        pendingSendAfterExpanded = PendingComposerSend(conversationID: conversation.id, draft: expandedDraft)
                    }
                )
            }
        }
        .onChange(of: conversation.id) { expandedDraft = nil }
        .onChange(of: requestOptions.useSearch) { _, enabled in
            if !enabled { searchQueryAutoSync = false }
        }
        .onChange(of: isGenerating) { _, generating in
            if generating && isCapabilityDrawerOpen {
                DS.Motion.withAccessibleAnimation(.snappy(duration: 0.2)) {
                    isCapabilityDrawerOpen = false
                }
            }
        }
        .onChange(of: canSend) { _, sendable in
            if !sendable && isQueuedForNextTurn {
                onCancelQueuedFollowUp?()
            }
        }
        .task(id: draft.text) {
            if Self.estimatesImmediately(draft.text) {
                debouncedEstimateText = draft.text
                return
            }
            try? await Task.sleep(for: .milliseconds(120))
            if !Task.isCancelled {
                debouncedEstimateText = draft.text
            }
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: max(1, AttachmentProcessor.maximumAttachmentCount - draft.attachments.count),
            matching: .images
        )
        .onChange(of: selectedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            let remainingSlots = max(0, AttachmentProcessor.maximumAttachmentCount - draft.attachments.count)
            let limitedItems = Array(newItems.prefix(remainingSlots))
            if limitedItems.count < newItems.count {
                draft.attachmentError = AttachmentError.limit.localizedDescription
            }
            guard !limitedItems.isEmpty else {
                selectedPhotoItems.removeAll()
                return
            }
            draft.processingAttachments += 1
            Task {
                defer { draft.processingAttachments -= 1 }
                for item in limitedItems {
                    if let imported = try? await item.loadTransferable(type: ImportedPhoto.self) {
                        let attachment = imported.attachment
                        await MainActor.run {
                            appendAttachment(attachment)
                        }
                    } else {
                        draft.attachmentError = String(localized: "无法读取图片，或图片超过 20 MB 限制。")
                    }
                }
                await MainActor.run {
                    selectedPhotoItems.removeAll()
                }
            }
        }
        .fullScreenCover(isPresented: $showCameraPicker) {
            CameraPickerView { image in
                draft.processingAttachments += 1
                Task {
                    defer { draft.processingAttachments -= 1 }
                    if let attachment = await Task.detached(operation: { AttachmentProcessor.processImage(image) }).value {
                        appendAttachment(attachment)
                    }
                }
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showDocumentScanner) {
            DocumentScannerView(
                remainingSlots: max(0, AttachmentProcessor.maximumAttachmentCount - draft.attachments.count),
                onScan: { pages in
                    for page in pages { appendAttachment(page) }
                },
                onError: { message in
                    draft.attachmentError = message
                }
            )
            .ignoresSafeArea()
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: Self.importableDocumentTypes,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                if draft.attachments.count + urls.count > AttachmentProcessor.maximumAttachmentCount {
                    draft.attachmentError = AttachmentError.limit.localizedDescription
                    return
                }
                draft.processingAttachments += 1
                Task {
                    defer { draft.processingAttachments -= 1 }
                    for url in urls {
                        do {
                            let att = try await Task.detached { try AttachmentProcessor.processFileURL(url) }.value
                            appendAttachment(att)
                        } catch {
                            draft.attachmentError = String(localized: "读取文件失败：\(error.localizedDescription)")
                        }
                    }
                }
            case .failure(let error):
                draft.attachmentError = error.localizedDescription
            }
        }
        .sheet(item: $composerTool, content: composerToolSheet)
        .sheet(isPresented: $showSlashCommandsManager) {
            NavigationStack {
                CustomSlashCommandsView { showSlashCommandsManager = false }
            }
        }
        .sheet(item: $attachmentReview) { review in
            DraftAttachmentReviewSheet(review: review) { format, text, coverage in
                guard draft.isLoaded, !draft.isDeleted else { throw DraftAttachmentReview.ReviewError.changed }
                let updated = try review.applying(format, text: text, coverage: coverage, to: draft.attachments)
                if updated != draft.attachments {
                    draft.attachments = updated
                    draft.save()
                }
            }
        }
        .alert("附件提示", isPresented: Binding(
            get: { draft.attachmentError != nil },
            set: { if !$0 { draft.attachmentError = nil } }
        )) {
            Button("确定", role: .cancel) { draft.attachmentError = nil }
        } message: {
            Text(draft.attachmentError ?? "")
        }
        .alert("语音输入提示", isPresented: Binding(
            get: { speech.speechError != nil },
            set: { if !$0 { speech.speechError = nil } }
        )) {
            Button("确定", role: .cancel) { speech.speechError = nil }
        } message: {
            Text(speech.speechError ?? "")
        }
        .onChange(of: externalDocumentScanTrigger) { _, newValue in
            guard newValue > 0 else { return }
            isCapabilityDrawerOpen = false
            if DocumentScannerView.isSupported {
                showDocumentScanner = true
            } else {
                draft.attachmentError = String(localized: "当前设备不支持文档相机扫描，可通过「相册」或「拍照」导入图片后点击本地 OCR 转文字。")
            }
        }
        .onChange(of: conversation.id) { oldID, newID in
            if Self.handleConversationSwitch(
                from: oldID,
                to: newID,
                speech: speech,
                dictationBaseText: &dictationBaseText
            ) {
                isCapabilityDrawerOpen = false
                debouncedEstimateText = draft.text
            }
        }
        .onDisappear {
            speech.stopDictationIfActive()
        }
    }
}
