import SwiftData
import SwiftUI
import UIKit

extension ChatDetailView {
    func presentSheet(_ sheet: ChatActiveSheet) {
        pendingSheetDismissAction = nil
        sheetHandoff.present(sheet)
    }

    func dismissActiveSheet(then action: (() -> Void)? = nil) {
        if sheetHandoff.active != nil || sheetHandoff.isPresentingOrDismissing {
            pendingSheetDismissAction = action
            sheetHandoff.beginDismissal()
        } else {
            action?()
        }
    }

    func handleActiveSheetDismiss() {
        if sheetHandoff.handleDismiss() == nil {
            let action = pendingSheetDismissAction
            pendingSheetDismissAction = nil
            action?()
        }
    }

    func handleReaderCoverDismiss() {
        let action = pendingReaderCoverDismissAction
        pendingReaderCoverDismissAction = nil
        action?()
    }

    static func mergingComposerDraft(existing: String, incoming: String) -> String {
        let cleanIncoming = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanIncoming.isEmpty else { return existing }
        guard !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return cleanIncoming
        }
        let withoutTrailingWhitespace = existing.replacingOccurrences(
            of: "\\s+$",
            with: "",
            options: .regularExpression
        )
        return "\(withoutTrailingWhitespace)\n\n\(cleanIncoming)"
    }

    private var adaptiveSheetDetents: Set<PresentationDetent> {
        horizontalSizeClass == .regular ? [.large] : [.medium, .large]
    }

    @ViewBuilder
    func sheetContent(for sheet: ChatActiveSheet) -> some View {
        switch sheet {
        case .options:
            ComposerOptionsSheet(
                conversation: conversation,
                options: $requestOptions,
                targets: availableTargets,
                onOpenSettings: { presentSheet(.settings) }
            )
            .presentationDetents([.large])

        case .inspector:
            ChatContextInspectorSheet(
                conversation: conversation,
                providers: providers,
                omitKnowledgeOnce: $requestOptions.omitKnowledge,
                onOpenModelPicker: {
                    beginModelSetup()
                },
                onOpenKnowledgePicker: {
                    presentSheet(.knowledge)
                },
                onOpenFullSettings: {
                    presentSheet(.settings)
                },
                onOpenCitation: { citation in
                    openCitation(citation)
                }
            )
            .presentationDetents(adaptiveSheetDetents)

        case .model, .arena:
            ModelPickerSheet(
                mode: sheet == .model ? .single : .arenaMulti,
                directory: modelDirectory,
                conversation: conversation, draftText: draft.text, draftAttachments: draft.attachments
            ) { target in
                try useModel(target, exitGroup: true)
            }
            .presentationDetents([.large])
            .presentationSizing(.page)

        case .scheduledTasks:
            NavigationStack {
                ScheduledGroupsSettings(destinationConversationID: conversation.id, destinationTitle: conversation.title)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("完成") { dismissActiveSheet() }
                        }
                    }
            }
            .presentationSizing(.page)

        case .settings:
            ChatSettingsSheet(conversation: conversation)
                .presentationDetents(adaptiveSheetDetents)
                .presentationSizing(.page)

        case .knowledge:
            KnowledgeBindingSheet(selectedVolumeIDs: Binding(
                get: { conversation.assistanceSettings.knowledgeVolumeIDs },
                set: {
                    conversation.assistanceSettings.knowledgeVolumeIDs = $0
                    if $0.isEmpty { requestOptions.omitKnowledge = false }
                    try? modelContext.save()
                }
            ))
            .presentationSizing(.form)

        case .groupSetup:
            GroupSetupSheet(
                existingConversation: conversation,
                providers: providers,
                presets: presets
            )
            .presentationSizing(.page)

        case .originalBook:
            if let id = citationVolumeID ?? conversation.readingVolumeID {
                readerNavigation(for: id) { dismissActiveSheet() }
                    .presentationDetents(adaptiveSheetDetents)
                    .presentationSizing(.page)
                    .presentationDragIndicator(.visible)
            }

        case .bookProgress:
            if let friend = conversation.activeBookFriend {
                BookReadingProgressSheet(chat: conversation, friend: friend, onOpen: openBookConversation)
            }

        case .bookInvitation:
            if let friend = conversation.activeBookFriend {
                BookInvitationSheet(friend: friend, onOpen: openBookConversation)
            }

        case .questionDirectory:
            QuestionDirectorySheet(conversation: conversation) { messageID in pendingScrollMessageID = messageID }

        case .search:
            ConversationSearchSheet(
                conversation: conversation, messages: activeMessages,
                anchor: isPinnedToBottom ? nil : timelineReadingPosition.messageID
            ) { messageID in
                pendingScrollMessageID = messageID
            }
            .presentationDetents(adaptiveSheetDetents)

        case .modelSetup:
            FirstModelSetupSheet { target in
                do { try useModel(target, exitGroup: false) }
                catch { presentHistoryError(error.localizedDescription) }
            }

        case .liveCall:
            ConversationVoiceView(chat: conversation, omitMemory: requestOptions.omitMemory) { voice in
                conversationTimeline(voice: voice)
            }
            .id(conversation.id)
            .presentationDetents([.large])
            .presentationSizing(.page)

        case .audioTranscription:
            AudioTranscriptionSheet(providers: providers) { transcript, sourceLabel, mode in
                let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { return }
                activateLandingDraft()
                if mode == .insertRaw {
                    draft.text = Self.mergingComposerDraft(existing: draft.text, incoming: clean)
                    saveDraft()
                    return
                }
                let prompt = MeetingMinutesPromptBuilder.buildPrompt(
                    transcript: clean,
                    sourceLabel: sourceLabel,
                    mode: mode
                )
                guard !prompt.isEmpty else { return }
                draft.text = Self.mergingComposerDraft(existing: draft.text, incoming: prompt)
                saveDraft()
                dismissActiveSheet {
                    handleSend()
                }
            }
            .presentationSizing(.page)

        case .synthesis(let groupID):
            SynthesisPickerSheet(
                conversation: conversation,
                groupID: groupID,
                providers: providers
            )
            .presentationDetents(adaptiveSheetDetents)

        case .conversationExport:
            ConversationExportSheet(conversation: conversation)
                .presentationDetents([.large])
                .presentationSizing(.page)

        case .friendMemory:
            FriendMemorySheet(
                subjects: FriendMemorySubject.subjects(in: conversation),
                conversation: conversation
            )
            .presentationDetents([.large])
            .presentationSizing(.page)
        }
    }
}

struct SheetHandoffState<Route: Equatable> {
    var active: Route? {
        didSet {
            if active != nil {
                isPresentingOrDismissing = true
            }
        }
    }
    private(set) var deferred: Route?
    private(set) var isPresentingOrDismissing = false

    mutating func present(_ route: Route) {
        if active == nil && !isPresentingOrDismissing {
            deferred = nil
            active = route
            isPresentingOrDismissing = true
            return
        }
        if active == route && deferred == nil {
            return
        }
        deferred = route
        active = nil
        isPresentingOrDismissing = true
    }

    mutating func beginDismissal() {
        deferred = nil
        if active != nil {
            active = nil
            isPresentingOrDismissing = true
        }
    }

    @discardableResult
    mutating func handleDismiss() -> Route? {
        if let next = deferred {
            deferred = nil
            active = next
            isPresentingOrDismissing = true
            return next
        }
        isPresentingOrDismissing = false
        return nil
    }
}

@MainActor
enum ModalPresentationGate {
    static func hasActiveOrDismissingModalInWindow() -> Bool {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene,
                  windowScene.activationState == .foregroundActive || windowScene.activationState == .foregroundInactive else {
                continue
            }
            for window in windowScene.windows where !window.isHidden {
                if window.rootViewController?.presentedViewController != nil {
                    return true
                }
            }
        }
        return false
    }

    static func performWhenClear(
        extraCheck: @escaping @MainActor () -> Bool = { false },
        action: @escaping @MainActor () -> Void
    ) {
        if !extraCheck() && !hasActiveOrDismissingModalInWindow() {
            action()
            return
        }
        Task { @MainActor in
            for _ in 0..<60 {
                guard !Task.isCancelled else { return }
                if !extraCheck() && !hasActiveOrDismissingModalInWindow() {
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard !Task.isCancelled else { return }
            await Task.yield()
            action()
        }
    }
}

@MainActor
enum ChatCloudTTSCoordinator {
    struct Configuration {
        var useCloudTTS: Bool
        var providers: [ProviderConfig]
        var preferredProviderID: UUID?
        var model: String
        var voice: String
    }

    static func resolveCompatibleProvider(
        in providers: [ProviderConfig],
        preferredID: UUID?
    ) -> ProviderConfig? {
        guard let provider = AudioEndpointPolicy.resolveAudioProvider(
            in: providers,
            preferredID: preferredID,
            capability: .speech
        ),
        AudioEndpointPolicy.supportsOpenAIAudioSpeech(baseURL: provider.baseURL) else {
            return nil
        }
        return provider
    }

    static func effectiveModel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "tts-1" : trimmed
    }

    static func effectiveVoice(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "alloy" : trimmed
    }

    static func recipient(for provider: ProviderConfig, model: String) -> String {
        AppCompliance.recipient(
            provider: provider.name,
            model: effectiveModel(model),
            baseURL: provider.baseURL
        )
    }

    static func authorizeAndBuildTemplate(
        state: @escaping () -> Configuration,
        gate: AIConsentGate,
        completion: @escaping (CloudTTSRequest?) -> Void
    ) {
        let initial = state()
        guard initial.useCloudTTS,
              let provider = resolveCompatibleProvider(in: initial.providers, preferredID: initial.preferredProviderID) else {
            completion(nil)
            return
        }
        let expectedAddress = provider.baseURL
        let expectedAccount = provider.credentialID
        let expectedProtocol = provider.protocolRaw
        let expectedProviderID = provider.id
        let expectedModel = effectiveModel(initial.model)
        let expectedRecipient = recipient(for: provider, model: expectedModel)
        let approval = AutomaticAIRecipientPlan.Entry(
            purpose: .cloudSpeechPlayback, friendKey: nil, targetID: expectedModel, recipient: expectedRecipient,
            connection: AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider), requiresConsent: true
        )

        gate.perform(
            recipients: [expectedRecipient],
            automaticRecipients: [approval.disclosure],
            automaticScopes: [approval.scope],
            isCurrent: {
                let current = state()
                guard current.useCloudTTS,
                      effectiveModel(current.model) == expectedModel,
                      let latest = resolveCompatibleProvider(in: current.providers, preferredID: current.preferredProviderID) else {
                    return false
                }
                return latest.id == expectedProviderID && latest.baseURL == expectedAddress && latest.credentialID == expectedAccount
                    && latest.protocolRaw == expectedProtocol && recipient(for: latest, model: expectedModel) == expectedRecipient
                    && AutomaticAIRecipientPlan.Entry.connectionIdentity(for: latest) == approval.connection
            },
            send: {
                let current = state()
                guard current.useCloudTTS,
                      let latest = resolveCompatibleProvider(in: current.providers, preferredID: current.preferredProviderID) else {
                    completion(nil)
                    return
                }
                let validate = latest.transmissionCheck()
                completion(
                    CloudTTSRequest(
                        providerID: latest.id, validateBeforeSending: {
                            try validate()
                            try AppCompliance.requireConsent()
                            guard AppCompliance.hasAcceptedAutomaticRecipients([approval.scope]) else { throw AppCompliance.ConsentRequired() }
                        },
                        baseURL: latest.baseURL,
                        apiKey: latest.apiKey,
                        apiKeys: latest.extraAPIKeys,
                        customHeaders: latest.resolvedCustomHeaders,
                        model: effectiveModel(current.model),
                        voice: effectiveVoice(current.voice),
                        input: ""
                    )
                )
            }
        )
    }
}
