import SwiftData
import SwiftUI
import UIKit
import FugueCore
import FugueLLM

extension ChatDetailView {
    func openQuoteOrigin(_ origin: QuoteOrigin) {
        switch origin {
        case .book(let citation):
            let id = citation.volumeID
            guard (try? modelContext.fetch(FetchDescriptor<BookVolume>(predicate: #Predicate { $0.id == id })).first) != nil else {
                presentHistoryError(String(localized: "原始资料不在这台设备"))
                return
            }
            openCitation(citation)
        case .message(let chatID, let messageID):
            guard let source = try? modelContext.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == chatID })).first,
                  !source.isDeleted, source.messages.contains(where: { $0.id == messageID }) else {
                presentHistoryError(String(localized: "原始资料不在这台设备"))
                return
            }
            guard let workspaceNavigation else {
                presentHistoryError(String(localized: "请在主窗口打开这条资料的出处。"))
                return
            }
            saveDraft()
            workspaceNavigation.openConversation(id: chatID, messageID: messageID)
        }
    }

    func presentHistoryError(_ message: String) {
        infoAlert = ChatAlertItem(title: String(localized: "无法更新对话记录"), message: message)
    }

    var canManageLinkedFriend: Bool {
        !isLandingDraft && (conversation.canLinkAsFriend || conversation.assistanceSettings.linkedFriendName != nil)
    }

    var linkedFriendMenuTitle: String {
        conversation.assistanceSettings.linkedFriendName == nil
            ? String(localized: "设为好友")
            : String(localized: "取消好友关联")
    }

    var linkedFriendMenuSymbol: String {
        conversation.assistanceSettings.linkedFriendName == nil
            ? "person.crop.circle.badge.plus" : "person.crop.circle.badge.minus"
    }

    func editLinkedFriend() {
        if conversation.assistanceSettings.linkedFriendName != nil {
            saveLinkedFriendName(nil)
        } else {
            friendNameDraft = Conversation.isDefaultTitle(conversation.title) ? "" : conversation.title
            showLinkFriendAlert = true
        }
    }

    func saveLinkedFriendName(_ name: String?) {
        guard canManageLinkedFriend, conversation.modelContext === modelContext, !conversation.isDeleted,
              PersistenceController.canCommitUserData(in: modelContext),
              name == nil || LinkedConversationFriend.normalizedName(name) != nil else { return }
        let previous = conversation.assistanceSettings
        let previousUpdate = conversation.updatedAt
        conversation.setLinkedFriendName(name)
        guard previous != conversation.assistanceSettings else { return }
        conversation.updatedAt = .now
        do { try modelContext.save() }
        catch {
            conversation.assistanceSettings = previous
            conversation.updatedAt = previousUpdate
            presentHistoryError(error.localizedDescription)
        }
    }

    func loadDraft() { draft.load() }

    func saveDraft() { draft.flushForTransition() }

    func useModel(_ target: ResolvedModelTarget, exitGroup: Bool) throws {
        activateLandingDraft()
        try ModelSetup.use(target, in: conversation, context: modelContext, exitGroup: exitGroup)
        requestOptions.temporaryTarget = conversation.assistanceSettings.automaticRouting ? conversation.primaryTarget : nil
    }

    var canPickConnectedModel: Bool {
        !conversation.isGroupMode && providers.contains(where: \.hasConfiguredChatAPI)
    }

    func beginModelSetup() {
        activateLandingDraft()
        inputFocused = false
        saveDraft()
        if canPickConnectedModel { presentSheet(.model) }
        else { presentSheet(.modelSetup) }
    }

    private func automaticPlan(for answerTargets: [ResolvedModelTarget], omitMemory: Bool, includeAutoTitle: Bool = false, includePersonalMemory: Bool = false) -> AutomaticAIRecipientPlan {
        SendTargetPlanner.automaticAIRecipientPlan(
            in: conversation,
            providers: providers,
            answerTargets: answerTargets,
            omitMemory: omitMemory,
            includeAutoTitle: includeAutoTitle,
            includePersonalMemory: includePersonalMemory,
            memoryStore: chat.jobs.friendMemoryStore
        )
    }

    private func authorizeReplyAction(for message: ChatMessage, target: ResolvedModelTarget, continuing: Bool,
                                      action: @escaping (GenerationOptions) -> Void) {
        let prompt: TurnReviewPrompt
        do { prompt = try .reply(message, continuing: continuing, in: conversation) }
        catch { presentHistoryError(error.localizedDescription); return }
        let requiresVision = PromptAssembler.originalQuestion(for: message, in: activeMessages)?.attachments.contains { $0.kind == .image } == true
        guard !requiresVision || target.supportsVision else { sendBlockedReason = .noAvailableModel; return }
        let backups = SendTargetPlanner.replyFallbacks(for: message, after: target, in: conversation, providers: providers, requiresVision: requiresVision)
        let targets = [target] + backups
        let plan = automaticReplyPlan(message, answerTargets: targets)
        reviewTurn(prompt, answers: targets, automaticPlan: plan,
                   previousSearch: !continuing && message.assistanceMetadata.requiresManualSearchRetryNotice, isCurrent: {
            AssistancePolicy.resolve(target, providers: providers) == target &&
                (!continuing || SendTargetPlanner.replyTarget(message, in: conversation, providers: providers) == target) &&
                SendTargetPlanner.replyFallbacks(for: message, after: target, in: conversation, providers: providers, requiresVision: requiresVision) == backups &&
                automaticReplyPlan(message, answerTargets: targets) == plan
        }) { options, _ in action(options) }
    }

    func handleSend(forceReview: Bool = false) {
        guard draft.canSend, sendReview == nil, reviewedSend == nil else { return }
        activateLandingDraft()
        do { try AttachmentProcessor.validate(draft.attachments) }
        catch { draft.attachmentError = error.localizedDescription; return }

        var options = requestOptions.forSend(in: conversation, quote: draft.quotedText, quoteOrigin: draft.quoteOrigin, materials: draft.quotedMaterials)
        options.pickedMentions = draft.pickedMentions
        let manualQuery = options.searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
        let readsPage = manualQuery.flatMap(TavilySearchClient.explicitPageURL) != nil
        if requestOptions.readsProviderPage && !readsPage {
            infoAlert = ChatAlertItem(title: String(localized: "请填写网页网址"),
                                     message: String(localized: "请在「读取网址」中粘贴完整的公开 HTTPS 链接，或改用分享正文或 PDF。"))
            return
        }
        if readsPage && !WebSearchClient.isConfigured(engine: .tavily) {
            infoAlert = ChatAlertItem(title: String(localized: "还没配置 Tavily"),
                                     message: String(localized: "请在「设置 → 联网搜索」配置 Tavily，或从 Safari 分享正文或 PDF。网址未发送。"))
            return
        }
        if let query = options.searchQuery {
            let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard TavilySearchClient.validManualQuery(cleaned) else {
                sendBlockedReason = .invalidSearch
                return
            }
        }
        let text = draft.text
        let attachments = draft.attachments
        guard let plan = SendTargetPlanner.sendTargets(text: text, attachments: attachments, in: conversation,
                                                      providers: providers, override: options.overrideTarget) else {
            sendBlockedReason = .noAvailableModel
            return
        }
        guard plan.candidates.contains(where: { $0.contains(where: isReady) }) else { beginModelSetup(); return }
        if let replyID = options.retryReplyID, TurnRetry.question(in: activeMessages, replyID: replyID) == nil {
            requestOptions.retryReplyID = nil
            sendBlockedReason = .originalQuestionUnavailable
            return
        }
        let prompt: TurnReviewPrompt
        do { prompt = try .draft(text: text, attachments: attachments, options: options, in: conversation) }
        catch { presentHistoryError(error.localizedDescription); return }
        let targets = plan.candidates.flatMap { $0 }
        let title = titleDisclosureTarget(for: plan)
        let reviewedOptions = options
        let pageMode = requestOptions.readsProviderPage
        func currentPlan() -> AutomaticAIRecipientPlan {
            automaticPlan(for: targets.filter(isReady), omitMemory: reviewedOptions.omitMemory,
                          includeAutoTitle: title != nil,
                          includePersonalMemory: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        let automatic = currentPlan()
        reviewTurn(prompt, answers: targets, title: title, automaticPlan: automatic,
                   force: forceReview, route: plan.routeNotice, isCurrent: {
            var latestOptions = requestOptions.forSend(in: conversation, quote: draft.quotedText, quoteOrigin: draft.quoteOrigin, materials: draft.quotedMaterials)
            latestOptions.pickedMentions = draft.pickedMentions
            guard reviewedOptions == latestOptions, text == draft.text, attachments == draft.attachments,
                  requestOptions.readsProviderPage == pageMode,
                  let latest = SendTargetPlanner.sendTargets(text: text, attachments: attachments, in: conversation,
                                                             providers: providers, override: reviewedOptions.overrideTarget) else { return false }
            return latest.candidates == plan.candidates && titleDisclosureTarget(for: latest) == title &&
                latest.routeNotice == plan.routeNotice && automatic == currentPlan()
        }) { approved, _ in sendDraft(approved) }
    }

    func titleDisclosureTarget(for plan: SendTargetPlanner.SendTargets) -> ResolvedModelTarget? {
        if conversation.assistanceSettings.autoGenerateTitle,
           !conversation.messages.contains(where: { $0.role == .user }) {
            return SendTargetPlanner.titleTarget(in: conversation, providers: providers)
        }
        return nil
    }

    func authorize(_ targets: [ResolvedModelTarget], search: Bool = false, tools: Bool = false,
                           automaticPlan: AutomaticAIRecipientPlan? = nil,
                           pageReader: WebSearchDestination? = nil,
                           isCurrent: @escaping () -> Bool = { true },
                           send: @escaping () -> Void) {
        let reviewedTurns = ConversationTree.reviewSnapshot(in: conversation)
        let modelRecipients = recipients(for: targets)
        let shown = modelRecipients + (pageReader.map { [$0.displayName] } ?? [])
        let identities = recipientIdentities(for: targets)
        consent.perform(recipients: shown, search: search, tools: tools,
                        automaticRecipients: automaticPlan?.disclosures ?? [],
                        automaticScopes: automaticPlan?.supplementaryScopes ?? [],
                        isCurrent: { reviewedTurns == ConversationTree.reviewSnapshot(in: conversation) && recipientIdentities(for: targets) == identities && recipients(for: targets) == modelRecipients && isCurrent() }, send: send)
    }

    func recipientIdentities(for targets: [ResolvedModelTarget]) -> [[String]] {
        targets.map { target in
            guard let provider = providers.first(where: { $0.id == target.providerID && $0.isEnabled && !$0.isDeleted }) else { return [] }
            return [target.id, AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider)]
        }
    }

    func recipients(for targets: [ResolvedModelTarget]) -> [String] {
        targets.map { target in
            let provider = providers.first { $0.id == target.providerID }
            return AppCompliance.recipient(provider: provider?.name ?? target.providerName, model: target.modelDisplayName,
                                           baseURL: provider?.baseURL ?? "")
        }
    }

    func retry(_ message: ChatMessage, override: ResolvedModelTarget? = nil) {
        guard validateOriginalQuestion(for: message) else { return }
        let requested = override ?? SendTargetPlanner.replyTarget(message, in: conversation, providers: providers)
        guard let requested, let target = AssistancePolicy.resolve(requested, providers: providers) else {
            sendBlockedReason = .noAvailableModel
            return
        }
        authorizeReplyAction(for: message, target: target, continuing: false) { options in
            chat.turns.regenerate(assistantMessage: message, overrideTarget: target, in: conversation, providers: providers,
                                  context: modelContext, automaticAIPlan: options.automaticAIPlan,
                                  reviewedMemoryIDs: options.selectedMemoryIDs)
        }
    }

    private func validateOriginalQuestion(for message: ChatMessage) -> Bool {
        guard PromptAssembler.originalQuestion(for: message, in: activeMessages) != nil else {
            presentHistoryError(String(localized: "原问题已移除或不在上下文中。请先恢复原问题，或重新提问。"))
            return false
        }
        return true
    }

    func continueReply(_ message: ChatMessage) {
        guard validateOriginalQuestion(for: message) else { return }
        guard !message.assistanceMetadata.isExcludedFromContext else {
            presentHistoryError(String(localized: "请先将这条回复恢复到上下文，再续写。"))
            return
        }
        guard let target = SendTargetPlanner.replyTarget(message, in: conversation, providers: providers) else {
            sendBlockedReason = .noAvailableModel
            return
        }
        authorizeReplyAction(for: message, target: target, continuing: true) { options in
            isPinnedToBottom = true
            chat.turns.continueGeneration(assistantMessage: message, in: conversation, providers: providers,
                                          context: modelContext, automaticAIPlan: options.automaticAIPlan,
                                          reviewedMemoryIDs: options.selectedMemoryIDs)
        }
    }

    private func automaticReplyPlan(_ message: ChatMessage, answerTargets: [ResolvedModelTarget]) -> AutomaticAIRecipientPlan {
        guard !message.isSynthesis, let index = activeMessages.firstIndex(where: { $0.id == message.id }) else {
            return .init(conversationID: conversation.id, entries: [])
        }
        let metadata = SendTargetPlanner.replyMetadata(for: message, prior: Array(activeMessages[..<index]))
        return automaticPlan(for: answerTargets, omitMemory: metadata.omittedMemory)
    }

    func toggleSpeechWithOptionalCloud(for msg: ChatMessage) {
        if appEnvironment.speech.speakingMessageID == msg.id {
            appEnvironment.speech.stopSpeaking()
            return
        }
        guard !SpeechService.cleanForSpeech(msg.content).isEmpty else { return }
        let messageID = msg.id
        let messageContent = msg.content
        let personaID = msg.assistanceMetadata.groupMemberID
        ChatCloudTTSCoordinator.authorizeAndBuildTemplate(
            state: {
                ChatCloudTTSCoordinator.Configuration(
                    useCloudTTS: preferences.useCloudTTS,
                    providers: providers,
                    preferredProviderID: preferences.cloudTTSProviderID,
                    model: preferences.cloudTTSModel,
                    voice: preferences.cloudTTSVoice
                )
            },
            isMessageCurrent: { [weak msg] in
                guard let msg, ChatExecutionUtilities.isAlive(msg), msg.id == messageID,
                      msg.content == messageContent, msg.assistanceMetadata.groupMemberID == personaID,
                      let chat = msg.conversation, ChatExecutionUtilities.isAlive(chat) else { return false }
                return chat.id == conversation.id
            },
            gate: consent
        ) { template in
            let cloudSynthesizer: (@Sendable (String) async throws -> Data)?
            if let tpl = template {
                cloudSynthesizer = { [tpl] cleanedText in
                    try await CloudSpeechSynthesizer.synthesize(
                        CloudTTSRequest(
                            providerID: tpl.providerID, validateBeforeSending: tpl.validateBeforeSending,
                            baseURL: tpl.baseURL, apiKey: tpl.apiKey, apiKeys: tpl.apiKeys,
                            customHeaders: tpl.customHeaders, model: tpl.model, voice: tpl.voice, input: cleanedText
                        )
                    )
                }
            } else {
                cloudSynthesizer = nil
            }
            appEnvironment.speech.toggleSpeaking(
                messageID: messageID, text: messageContent, personaID: personaID,
                conversationID: conversation.id, cloudSynthesizer: cloudSynthesizer
            )
        }
    }

    func editAndResend(_ message: ChatMessage, text: String) {
        guard activeMessages.contains(where: { $0.id == message.id }) else { return }
        guard let plan = SendTargetPlanner.sendTargets(text: text, attachments: message.attachments, in: conversation, providers: providers) else {
            sendBlockedReason = .noAvailableModel
            return
        }
        let prompt: TurnReviewPrompt
        do { prompt = try .draft(text: text, attachments: message.attachments, options: .init(), in: conversation, replacing: message) }
        catch { presentHistoryError(error.localizedDescription); return }
        let answers = plan.candidates.flatMap { $0 }
        let shouldRetitle = conversation.assistanceSettings.autoGenerateTitle
            && message.id == activeMessages.first(where: { $0.role == .user })?.id
        let title = shouldRetitle ? SendTargetPlanner.titleTarget(in: conversation, providers: providers) : nil
        func currentPlan() -> AutomaticAIRecipientPlan {
            automaticPlan(for: answers.filter(isReady), omitMemory: prompt.options.omitMemory,
                          includeAutoTitle: shouldRetitle,
                          includePersonalMemory: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        let automatic = currentPlan()
        reviewTurn(prompt, answers: answers, title: title, automaticPlan: automatic, route: plan.routeNotice, isCurrent: {
            (!shouldRetitle || title == SendTargetPlanner.titleTarget(in: conversation, providers: providers))
                && plan.candidates == SendTargetPlanner.sendTargets(text: text, attachments: message.attachments, in: conversation, providers: providers)?.candidates
                && automatic == currentPlan()
        }) { approved, stillCurrent in
            isPinnedToBottom = true
            Task {
                let outcome = await chat.turns.editUserMessageAndResend(userMessage: message, newText: text, in: conversation,
                    providers: providers, context: modelContext, keepBranch: true, automaticAIPlan: automatic,
                    reviewedMemoryIDs: approved.selectedMemoryIDs, authorizationIsCurrent: stillCurrent)
                if outcome != .sent { sendBlockedReason = outcome }
            }
        }
    }

    func sendDraft(_ options: GenerationOptions) {
        guard draft.canSend, !sendingInterruption else { return }

        let outcome = chat.turns.sendUserMessage(
            text: draft.text,
            attachments: draft.attachments,
            in: conversation,
            providers: providers,
            context: modelContext,
            options: options,
            onKnowledgeFailure: draft.knowledgeFailureRecovery(in: conversation, sending: options)
        )
        handleSendOutcome(outcome, clearDraft: true)
    }

    func handleSendOutcome(_ outcome: SendOutcome, clearDraft: Bool) {
        let usedTarget = requestOptions.temporaryTarget ?? conversation.primaryTarget
        requestOptions.finishSend(outcome, draftUnchanged: clearDraft)
        switch outcome {
        case .sent:
            isPinnedToBottom = true
            if let usedTarget {
                preferences.recordRecentModel(usedTarget)
            }
            guard clearDraft else { return }
            draft.text = ""
            draft.attachments = []
            draft.quotedText = nil
            saveDraft()
        case .originalQuestionUnavailable:
            requestOptions.retryReplyID = nil
            sendBlockedReason = outcome
        case .noAvailableModel, .busy, .invalidSearch, .saveFailed:
            sendBlockedReason = outcome
        case .emptyInput:
            break
        }
    }

    var sendBlockedTitle: String {
        switch sendBlockedReason {
        case .noAvailableModel:
            return String(localized: "还没有可用的模型")
        default:
            return String(localized: "暂时无法发送")
        }
    }

    var sendBlockedMessage: String {
        switch sendBlockedReason {
        case .noAvailableModel:
            return conversation.assistanceSettings.automaticRouting
                ? String(localized: "请启用服务商和模型，并检查会话参数中的路由目标与识图能力。你输入的内容已保留。")
                : String(localized: "请先在「设置」页面启用服务商并添加模型。你输入的内容已保留。")
        case .busy:
            return String(localized: "上一条回复仍在生成或正在停止，请稍候再发送。你输入的内容已保留。")
        case .originalQuestionUnavailable:
            return String(localized: "原问题已变更，草稿已保留。请检查当前分支后再次发送。")
        case .invalidSearch:
            return SearchError.invalidQuery.localizedDescription
        case .saveFailed:
            return String(localized: "无法保存消息。请检查设备存储空间后重试。")
        default:
            return ""
        }
    }

    func clearAllMessages() async {
        await chat.stopAndWait(for: conversation.id)
        do {
            clearedHistory = try BackupService.clearMessages(in: conversation, context: modelContext)
            session.unsavedTurn = nil // The user explicitly cleared this conversation.
            SpotlightIndexService.shared.removeConversation(id: conversation.id)
            LiveActivityCoordinator.shared.dismissForDeletion(conversation.id)
        } catch { presentHistoryError(error.localizedDescription) }
    }
}
