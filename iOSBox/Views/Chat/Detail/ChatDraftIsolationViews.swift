import SwiftUI
import FugueCore

/// Isolates `@Observable` `draft.text` / `draft.attachments` tracking inside the model picker button
/// so typing in the composer does not invalidate `ChatDetailView.body` or diff the message timeline.
struct ChatRoutedModelPickerButton: View {
    let conversation: Conversation
    let draft: ChatDraftState
    let providers: [ProviderConfig]
    let temporaryTarget: ResolvedModelTarget?
    let conversationTitle: String?
    let needsAPIKeyBanner: Bool
    let canPickConnectedModel: Bool
    let isGenerating: Bool
    let action: () -> Void

    private var routedTarget: ResolvedModelTarget? {
        let settings = conversation.assistanceSettings
        guard !conversation.isGroupMode, temporaryTarget == nil,
              settings.automaticRouting, let primary = conversation.primaryTarget else { return nil }
        return AssistancePolicy.route(
            primary: primary,
            settings: settings,
            text: draft.text,
            attachments: draft.attachments,
            providers: providers
        )
    }

    var body: some View {
        let target = temporaryTarget ?? routedTarget ?? conversation.primaryTarget
        let actionTitle = canPickConnectedModel ? String(localized: "选择模型") : String(localized: "连接模型")
        ChatModelPickerButton(
            conversationTitle: conversationTitle,
            modelName: needsAPIKeyBanner ? actionTitle : (target?.modelDisplayName ?? actionTitle),
            action: action
        )
        .disabled(isGenerating)
    }
}

/// Isolates `routedTarget` calculation inside the composer wrapper so keystroke-driven
/// routing updates stay scoped to the composer bar rather than re-evaluating the timeline.
struct ChatComposerHost: View {
    let conversation: Conversation
    let draft: ChatDraftState
    let providers: [ProviderConfig]
    let isGenerating: Bool
    @Binding var requestOptions: ComposerRequestOptions
    let onOpenModelPicker: () -> Void
    let onOpenOptions: () -> Void
    let onManageKnowledge: () -> Void
    var onOpenQuoteOrigin: ((QuoteOrigin) -> Void)? = nil
    let onOpenLiveCall: (() -> Void)?
    let onOpenAudioTranscription: () -> Void
    let externalDocumentScanTrigger: Int
    let writingFirst: Bool
    let needsModel: Bool
    let canChooseModel: Bool
    var inputFocus: FocusState<Bool>.Binding
    @Binding var phoneEntry: PhoneComposeEntry?
    let onInsertContextDivider: () -> Void
    var isQueuedForNextTurn: Bool = false
    var onQueueFollowUp: (() -> Void)? = nil
    var onCancelQueuedFollowUp: (() -> Void)? = nil
    let onSend: () -> Void
    let onReview: () -> Void
    let onStop: () -> Void

    private var routedTarget: ResolvedModelTarget? {
        let settings = conversation.assistanceSettings
        guard !conversation.isGroupMode, requestOptions.temporaryTarget == nil,
              settings.automaticRouting, let primary = conversation.primaryTarget else { return nil }
        return AssistancePolicy.route(
            primary: primary,
            settings: settings,
            text: draft.text,
            attachments: draft.attachments,
            providers: providers
        )
    }

    var body: some View {
        ComposerBarView(
            conversation: conversation,
            draft: draft,
            providers: providers,
            routedTarget: routedTarget,
            isGenerating: isGenerating,
            requestOptions: $requestOptions,
            onOpenModelPicker: onOpenModelPicker,
            onOpenOptions: onOpenOptions,
            onManageKnowledge: onManageKnowledge,
            onOpenQuoteOrigin: onOpenQuoteOrigin,
            onOpenLiveCall: onOpenLiveCall,
            onOpenAudioTranscription: onOpenAudioTranscription,
            externalDocumentScanTrigger: externalDocumentScanTrigger,
            writingFirst: writingFirst,
            needsModel: needsModel,
            canChooseModel: canChooseModel,
            inputFocus: inputFocus,
            phoneEntry: $phoneEntry,
            onInsertContextDivider: onInsertContextDivider,
            isQueuedForNextTurn: isQueuedForNextTurn,
            onQueueFollowUp: onQueueFollowUp,
            onCancelQueuedFollowUp: onCancelQueuedFollowUp,
            onSend: onSend,
            onReview: onReview,
            onStop: onStop
        )
    }
}

/// Zero-size observer view that tracks `draft.text`, `draft.attachments`, `draft.processingAttachments`,
/// and `draft.persistenceError` outside `ChatDetailView.body` so keystrokes never re-render the timeline.
struct ChatDraftObserverHost: View {
    let draft: ChatDraftState
    let activateLandingDraft: () -> Void
    let saveDraft: () -> Void
    let loadDraft: () -> Void

    var body: some View {
        Color.clear
            .onChange(of: draft.processingAttachments) { _, count in
                if count > 0 { activateLandingDraft() }
            }
            .onChange(of: draft.attachments) { _, items in
                if !items.isEmpty { activateLandingDraft() }
            }
            .onChange(of: draft.text) { _, _ in
                activateLandingDraft()
                draft.scheduleAutosave()
            }
            .alert(
                draft.isLoaded ? String(localized: "草稿保存失败") : String(localized: "草稿读取失败"),
                isPresented: Binding(
                    get: { draft.persistenceError != nil },
                    set: { if !$0 { draft.persistenceError = nil } }
                )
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
            } message: {
                Text(draft.persistenceError ?? "")
            }
    }
}
