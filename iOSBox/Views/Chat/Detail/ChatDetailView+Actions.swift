import SwiftData
import SwiftUI
import UIKit

extension ChatDetailView {
    func openQuoteOrigin(_ origin: QuoteOrigin) {
        switch origin {
        case .book(let citation):
            let id = citation.volumeID
            guard (try? modelContext.fetch(FetchDescriptor<BookVolume>(predicate: #Predicate { $0.id == id })).first) != nil else {
                presentHistoryError(String(localized: "原始资料不在这台设备", table: "SavedLibrary"))
                return
            }
            openCitation(citation)
        case .message(let chatID, let messageID):
            guard let source = try? modelContext.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == chatID })).first,
                  !source.isDeleted, source.messages.contains(where: { $0.id == messageID }) else {
                presentHistoryError(String(localized: "原始资料不在这台设备", table: "SavedLibrary"))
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

    private var usesSingleChatTools: Bool {
        !conversation.isGroupMode && conversation.assistanceSettings.enableAgentTools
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

    private func authorizeReplyAction(for message: ChatMessage, target: ResolvedModelTarget, tools: Bool = false,
                                      action: @escaping (AutomaticAIRecipientPlan) -> Void) {
        let backups = SendTargetPlanner.replyFallbacks(for: message, after: target, in: conversation, providers: providers)
        let targets = [target] + backups
        let plan = automaticReplyPlan(message, answerTargets: targets)
        authorize(targets, tools: tools, automaticPlan: plan, isCurrent: {
            SendTargetPlanner.replyFallbacks(for: message, after: target, in: conversation, providers: providers) == backups &&
                automaticReplyPlan(message, answerTargets: targets) == plan
        }) {
            action(plan)
        }
    }

    func handleSend(showReview: Bool = true) {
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
                                                      providers: providers, override: options.overrideTarget, pickedMentions: options.pickedMentions) else {
            sendBlockedReason = .noAvailableModel
            return
        }
        guard plan.candidates.contains(where: { $0.contains(where: isReady) }) else { beginModelSetup(); return }
        let targets = disclosureTargets(for: plan)
        let requestOptionsSnapshot = options
        let automaticPlan = self.automaticPlan(
            for: plan.candidates.flatMap { $0 }.filter(isReady),
            omitMemory: options.omitMemory,
            includeAutoTitle: titleDisclosureTarget(for: plan) != nil,
            includePersonalMemory: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
        options.authorizedGroupMentions = plan.mentionOnly ? plan.groupMentions : nil
        let usesTools = usesSingleChatTools
        let usesSearch = options.searchQuery != nil || (usesTools && WebSearchClient.isConfigured)
        let searchConfigured = WebSearchClient.isConfigured(engine: readsPage ? .tavily : nil)
        let searchDestination = WebSearchClient.manualDestination(query: manualQuery)
        let pageModeSnapshot = requestOptions.readsProviderPage
        let reviewedTurns = ConversationTree.reviewSnapshot(in: conversation)
        let recipientSnapshot = recipientIdentities(for: targets)
        let settingsSnapshot = conversation.assistanceSettingsData
        func reviewMemories() -> [ChatSendReview.MemoryItem] {
            guard !options.omitMemory, conversation.assistanceSettings.usePersonalMemory else { return [] }
            let scope = conversation.assistanceSettings.scopedMemoryIDs
            guard let memories = try? PersonalMemory.entries(in: modelContext, allowedIDs: scope) else { return [] }
            let selected = options.selectedMemoryIDs ?? Set(PersonalMemory.suggested(memories, allowedIDs: scope, topic: text).map(\.id))
            return memories.map { .init(id: $0.id, content: $0.content, included: selected.contains($0.id)) }
        }
        let memorySnapshot = reviewMemories()
        let isCurrent = {
            var latestOptions = requestOptions.forSend(in: conversation, quote: draft.quotedText, quoteOrigin: draft.quoteOrigin, materials: draft.quotedMaterials)
            latestOptions.pickedMentions = draft.pickedMentions
            guard requestOptionsSnapshot == latestOptions,
                  text == draft.text, attachments == draft.attachments,
                  settingsSnapshot == conversation.assistanceSettingsData,
                  memorySnapshot == reviewMemories(),
                  recipientSnapshot == recipientIdentities(for: targets),
                  reviewedTurns == ConversationTree.reviewSnapshot(in: conversation),
                  requestOptions.readsProviderPage == pageModeSnapshot,
                  !usesSearch || WebSearchClient.isConfigured(engine: readsPage ? .tavily : nil) == searchConfigured,
                  !usesSearch || WebSearchClient.manualDestination(query: latestOptions.searchQuery) == searchDestination,
                  usesTools == usesSingleChatTools,
                  let latest = SendTargetPlanner.sendTargets(text: text, attachments: attachments, in: conversation,
                                                             providers: providers, override: options.overrideTarget,
                                                             pickedMentions: latestOptions.pickedMentions) else { return false }
            let currentAutomaticPlan = self.automaticPlan(
                for: latest.candidates.flatMap { $0 }.filter(isReady),
                omitMemory: options.omitMemory,
                includeAutoTitle: titleDisclosureTarget(for: latest) != nil,
                includePersonalMemory: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
            return automaticPlan == currentAutomaticPlan && disclosureTargets(for: latest) == targets && latest.mentionOnly == plan.mentionOnly
                && (!plan.mentionOnly || latest.groupMentions == plan.groupMentions)
        }
        let proceed: (Set<UUID>?) -> Void = { selected in
            guard isCurrent() else {
                infoAlert = ChatAlertItem(title: String(localized: "暂时无法发送"),
                                          message: AppCompliance.RequestChanged().localizedDescription)
                return
            }
            var approved = options
            approved.selectedMemoryIDs = selected ?? options.selectedMemoryIDs
            approved.automaticAIPlan = automaticPlan
            approved.approvedSearchDestination = searchDestination
            approved.searchDestinationWasReviewed = usesSearch
            authorize(targets, search: usesSearch, tools: usesTools, automaticPlan: automaticPlan,
                      pageReader: readsPage ? searchDestination : nil, isCurrent: isCurrent) {
                if conversation.isGroupMode {
                    approved.approvedGroupConnections = GroupConnectionSnapshot.snapshot(for: plan.candidates.flatMap { $0 }, providers: providers)
                }
                sendDraft(approved)
            }
        }
        if showReview, let review = makeSendReview(plan: plan, options: options, memories: memorySnapshot,
                                                 searchConfigured: searchConfigured, automaticPlan: automaticPlan, proceed: proceed) {
            inputFocused = false
            sendReview = review
        } else {
            proceed(nil)
        }
    }

    func makeSendReview(plan: SendTargetPlanner.SendTargets, options: GenerationOptions, memories: [ChatSendReview.MemoryItem],
                                searchConfigured: Bool,
                                automaticPlan: AutomaticAIRecipientPlan,
                                proceed: @escaping (Set<UUID>?) -> Void) -> ChatSendReview? {
        var knowledgeIDs = Set(options.omitKnowledge ? [] : conversation.assistanceSettings.knowledgeVolumeIDs)
        if let friend = conversation.activeBookFriend { knowledgeIDs.insert(friend.bookID) }
        let knowledgeCount = knowledgeIDs.count
        let estimateRequests = conversation.isGroupMode
        let nativeSearch = !conversation.isGroupMode && conversation.assistanceSettings.enableNativeGrounding
        let canSearchWithTools = searchConfigured && usesSingleChatTools
        guard canSearchWithTools || estimateRequests || memories.contains(where: \.included) || knowledgeCount > 0 ||
                !draft.attachments.isEmpty || options.searchQuery != nil || nativeSearch else { return nil }

        let title = titleDisclosureTarget(for: plan).map { recipients(for: [$0])[0] }
        let externalSearch = canSearchWithTools || (searchConfigured && options.searchQuery != nil)
        var searchRecipients: [String] = []
        if externalSearch {
            if let destination = WebSearchClient.manualDestination(query: options.searchQuery) {
                searchRecipients.append(destination.displayName)
            }
        } else if options.searchQuery != nil {
            searchRecipients.append(String(localized: "未配置外部搜索服务"))
        }
        if nativeSearch {
            searchRecipients.append(String(localized: "回答模型的原生联网"))
        }

        var requestCount: String?
        var estimateSelection: ((Set<UUID>) -> ChatSendReview.Costs)?
        if estimateRequests {
            let budgetNotice = reviewBudgetNotice()
            let text = draft.text, attachments = draft.attachments, quote = draft.quotedText
            let count: String
            if conversation.isGroupMode, let opening = chat.groups.groupOpening(.question(text, plan.groupMentions), in: conversation,
                providers: providers, prior: activeMessages, speakingMode: conversation.assistanceSettings.groupSpeakingMode) {
                count = String(localized: "本次最多 \(opening.maxTurns) 轮发言")
                let question = ChatMessage(role: .user, content: text, attachments: attachments)
                question.assistanceMetadata.quotedExcerpt = quote
                let history = activeMessages + [question]
                estimateSelection = { selected in
                    groupCosts(opening, history: history, omittedMemory: options.omitMemory, selected: selected, budgetNotice: budgetNotice)
                }
            } else {
                let targets = plan.candidates.compactMap { $0.first(where: isReady) }
                count = String(localized: "约 \(targets.count) 次模型请求")
                estimateSelection = { selected in
                    let estimates = targets.map { target in
                        TokenEstimator.estimateUpcomingInput(
                            conversation: conversation, providers: providers, draftText: text, attachments: attachments,
                            quotedText: quote, target: target, omitMemory: options.omitMemory,
                            omitKnowledge: options.omitKnowledge, selectedMemoryIDs: selected,
                            quotedMaterials: options.quotedMaterials, historySelection: options.historySelection,
                            retryReplyID: options.retryReplyID
                        )
                    }
                    let inputs = zip(targets, estimates).enumerated().map { index, pair in
                        ChatSendReview.InputEstimate(id: String(index), name: pair.0.modelDisplayName, cost: pair.1.estimatedCostText)
                    }
                    return .init(inputs: inputs, budgetNotice: budgetNotice(estimates))
                }
            }
            requestCount = [count, externalSearch ? String(localized: "最多 1 次外部搜索") : nil].compactMap { $0 }.joined(separator: " · ")
        }
        var seen = Set<String>()
        let answerRecipients = recipients(for: plan.candidates.flatMap { $0 }.filter(isReady)).filter { seen.insert($0).inserted }
        return ChatSendReview(answerRecipients: answerRecipients, titleRecipient: title, attachmentCount: draft.attachments.count,
                              knowledgeCount: knowledgeCount,
                              searchRecipient: searchRecipients.isEmpty ? nil : searchRecipients.joined(separator: " · "),
                              searchQuery: options.searchQuery, requestCount: requestCount, estimateSelection: estimateSelection,
                              adjustModels: {
                                  reviewedSend = { presentSheet(conversation.isGroupMode ? .groupSetup : .model) }
                                  sendReview = nil
                              }, memories: memories, automaticRecipients: automaticPlan.disclosures, send: proceed)
    }

    func groupCosts(_ opening: GroupOpening, history: [ChatMessage], omittedMemory: Bool,
                            selected: Set<UUID>?, budgetNotice: ([TokenEstimator.Estimate]) -> String?) -> ChatSendReview.Costs {
        let memory = PromptAssembler.prepareMemory(conversation: conversation, omitMemory: omittedMemory, selectedIDs: selected,
                                                   topic: PromptAssembler.bookQuestion(in: history), context: modelContext)
        let estimates = chat.groups.estimateGroupOpening(opening, history: history, in: conversation, providers: providers,
                                                         baseSystemPrompt: memory.systemPrompt, omitMemory: omittedMemory)
        let inputs = zip(opening.steps, estimates).map { step, estimate in
            ChatSendReview.InputEstimate(id: step.member.id.uuidString, name: step.member.displayLabel, cost: estimate.estimatedCostText)
        }
        return .init(inputs: inputs, budgetNotice: budgetNotice(estimates))
    }

    func reviewBudgetNotice() -> ([TokenEstimator.Estimate]) -> String? {
        guard preferences.monthlyBudgetLimit > 0,
              let month = Calendar.current.dateInterval(of: .month, for: Date()) else { return { _ in nil } }
        let start = month.start, end = month.end
        let currency = preferences.monthlyBudgetCurrency
        let descriptor = FetchDescriptor<RequestRecord>(predicate: #Predicate { $0.startedAt >= start && $0.startedAt < end })
        guard let records = try? modelContext.fetch(descriptor) else { return { _ in String(localized: "本月预算数据暂不可用。") } }
        let totals = RequestLedger.costs(records.filter { $0.kind != .webSearch })
        let spent = totals[currency] ?? 0
        let budgetLimit = preferences.monthlyBudgetLimit
        let alertRatio = preferences.monthlyBudgetAlertRatio
        return { estimates in
            let knownInput = estimates.compactMap(\.cost).filter { $0.currency == currency }.reduce(0) { $0 + $1.amount }
            let projected = MonthlyBudgetEvaluator.evaluate(spentByCurrency: [currency: spent + knownInput],
                limit: budgetLimit, currency: currency, alertRatio: alertRatio)
            let current = RequestLedger.costText(spent, currency: currency)
            let limit = RequestLedger.costText(projected.limit, currency: currency)
            let estimate = RequestLedger.costText(knownInput, currency: currency)
            var notice = String(localized: "本月已知费用 \(current) / \(limit)，本次已知同币种输入约 \(estimate)。")
            if projected.level == .exceeded { notice += " " + String(localized: "已达或预计达到预算上限。") }
            else if projected.level == .warning { notice += " " + String(localized: "已达或预计达到预算预警线。") }
            return notice
        }
    }

    func disclosureTargets(for plan: SendTargetPlanner.SendTargets) -> [ResolvedModelTarget] {
        var targets = plan.candidates.flatMap { $0 }
        if let title = titleDisclosureTarget(for: plan) { targets.append(title) }
        return targets
    }

    func titleDisclosureTarget(for plan: SendTargetPlanner.SendTargets) -> ResolvedModelTarget? {
        if !plan.mentionOnly, conversation.assistanceSettings.autoGenerateTitle,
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

    private func recipientIdentities(for targets: [ResolvedModelTarget]) -> [[String]] {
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

    func retry(_ message: ChatMessage, override: ResolvedModelTarget? = nil, acknowledgedSearch: Bool = false) {
        if message.assistanceMetadata.requiresManualSearchRetryNotice && !acknowledgedSearch {
            pendingSearchRetry = (message, override)
            return
        }
        let requested = override ?? SendTargetPlanner.replyTarget(message, in: conversation, providers: providers)
        guard let requested, let target = AssistancePolicy.resolve(requested, providers: providers) else {
            sendBlockedReason = .noAvailableModel
            return
        }
        let isGroupMsg = message.assistanceMetadata.groupMemberID != nil || conversation.isGroupMode
        let usesTools = message.comparisonGroupID == nil && !isGroupMsg && !message.isSynthesis && conversation.assistanceSettings.enableAgentTools
        authorizeReplyAction(for: message, target: target, tools: usesTools) { plan in
            chat.turns.regenerate(assistantMessage: message, overrideTarget: target, in: conversation, providers: providers,
                                  context: modelContext, automaticAIPlan: plan)
        }
    }

    func continueReply(_ message: ChatMessage) {
        guard !message.assistanceMetadata.isExcludedFromContext else {
            presentHistoryError(String(localized: "请先将这条回复恢复到上下文，再续写。"))
            return
        }
        guard let target = SendTargetPlanner.replyTarget(message, in: conversation, providers: providers) else {
            sendBlockedReason = .noAvailableModel
            return
        }
        authorizeReplyAction(for: message, target: target) { plan in
            isPinnedToBottom = true
            chat.turns.continueGeneration(assistantMessage: message, in: conversation, providers: providers,
                                          context: modelContext, automaticAIPlan: plan)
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
        if SpeechService.shared.speakingMessageID == msg.id {
            SpeechService.shared.stopSpeaking()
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
            gate: consent
        ) { [weak msg] template in
            guard msg?.isDeleted != true else { return }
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
            SpeechService.shared.toggleSpeaking(
                messageID: messageID, text: messageContent, personaID: personaID, cloudSynthesizer: cloudSynthesizer
            )
        }
    }

    func editAndResend(_ message: ChatMessage, text: String) {
        guard let index = activeMessages.firstIndex(where: { $0.id == message.id }) else { return }
        guard let plan = SendTargetPlanner.sendTargets(text: text, attachments: message.attachments, in: conversation, providers: providers) else {
            sendBlockedReason = .noAvailableModel
            return
        }
        let previousAnswer = activeMessages.dropFirst(index + 1).first { $0.role == .assistant }
        let answerTargets = plan.candidates.flatMap { $0 }
        var targets = answerTargets
        let omitMemory = message.assistanceMetadata.omittedMemory || previousAnswer?.assistanceMetadata.omittedMemory == true
        let shouldRetitle = !plan.mentionOnly && conversation.assistanceSettings.autoGenerateTitle
            && message.id == activeMessages.first(where: { $0.role == .user })?.id
        let automaticPlan = automaticPlan(for: answerTargets.filter(isReady), omitMemory: omitMemory, includeAutoTitle: shouldRetitle, includePersonalMemory: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if shouldRetitle, let title = SendTargetPlanner.titleTarget(in: conversation, providers: providers) { targets.append(title) }
        let reviewedTurns = ConversationTree.reviewSnapshot(in: conversation)
        let identities = recipientIdentities(for: targets)
        let reviewedSettings = conversation.assistanceSettingsData
        let stillCurrent = {
            reviewedTurns == ConversationTree.reviewSnapshot(in: conversation)
                && identities == recipientIdentities(for: targets)
                && reviewedSettings == conversation.assistanceSettingsData
                && (!shouldRetitle || targets.last == SendTargetPlanner.titleTarget(in: conversation, providers: providers))
                && plan.candidates == SendTargetPlanner.sendTargets(text: text, attachments: message.attachments, in: conversation, providers: providers)?.candidates
                && automaticPlan == self.automaticPlan(for: answerTargets.filter(isReady), omitMemory: omitMemory, includeAutoTitle: shouldRetitle, includePersonalMemory: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        authorize(targets, tools: usesSingleChatTools, automaticPlan: automaticPlan, isCurrent: stillCurrent) {
            isPinnedToBottom = true
            Task {
                let outcome = await chat.turns.editUserMessageAndResend(userMessage: message, newText: text, in: conversation,
                                                                         providers: providers, context: modelContext, keepBranch: true,
                                                                         authorizedGroupMentions: plan.mentionOnly ? plan.groupMentions : nil,
                                                                         automaticAIPlan: automaticPlan, authorizationIsCurrent: stillCurrent)
                if outcome != .sent { sendBlockedReason = outcome }
            }
        }
    }

    func sendDraft(_ options: GenerationOptions) {
        guard draft.canSend, !sendingInterruption else { return }
        if conversation.isGroupMode && session.isGenerating {
            let textSnapshot = draft.text
            let attachmentsSnapshot = draft.attachments
            sendingInterruption = true
            isPinnedToBottom = true
            Task {
                defer { sendingInterruption = false }
                let outcome = await chat.groups.bargeInGroupMessage(
                    text: textSnapshot,
                    attachments: attachmentsSnapshot,
                    in: conversation,
                    providers: providers,
                    context: modelContext,
                    options: options
                )
                let sameDraft = draft.text == textSnapshot && draft.attachments == attachmentsSnapshot
                    && draft.quotedText == options.quotedExcerpt && draft.quoteOrigin == options.quoteOrigin && draft.quotedMaterials == options.quotedMaterials && draft.pickedMentions == options.pickedMentions
                handleSendOutcome(outcome, clearDraft: sameDraft)
            }
            return
        }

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
                AppPreferences.shared.recordRecentModel(usedTarget)
            }
            guard clearDraft else { return }
            draft.text = ""
            draft.attachments = []
            draft.quotedText = nil
            saveDraft()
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
            if conversation.isGroupMode && conversation.assistanceSettings.groupSpeakingMode == .mentionOnly {
                return String(localized: "用 @ 点名至少一位可用的群成员。你输入的内容已保留。")
            }
            return conversation.assistanceSettings.automaticRouting
                ? String(localized: "请启用服务商和模型，并检查会话参数中的路由目标与识图能力。你输入的内容已保留。")
                : String(localized: "请先在「设置」页面启用服务商并添加模型。你输入的内容已保留。")
        case .busy:
            return String(localized: "上一条回复仍在生成或正在停止，请稍候再发送。你输入的内容已保留。")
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
