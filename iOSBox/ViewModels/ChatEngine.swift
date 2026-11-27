import Foundation
import SwiftData
import Observation
import UIKit

/// Result of attempting to send a user message. Callers should only clear the
/// composer when the outcome is `.sent`, so user input is never silently lost.
enum SendOutcome: Equatable {
    case sent
    case emptyInput
    case busy
    case noAvailableModel
    case invalidSearch
    case saveFailed
}

@MainActor
@Observable
final class ChatEngine {
    static let shared = ChatEngine()

    struct PendingWebpageApproval: Identifiable {
        let id: UUID
        let conversationID: UUID
        let url: URL
        let continuation: CheckedContinuation<WebpageApprovalDecision, Never>
        var host: String { url.host ?? url.absoluteString }
    }

    struct ActiveGeneration {
        let token: UUID
        let task: Task<Void, Never>
        let context: ModelContext
    }

    struct BookTurn {
        let friend: BookFriend
        let question: String
        var memberID: UUID? = nil

        @MainActor func matches(_ chat: Conversation, target: ResolvedModelTarget?) -> Bool {
            guard let memberID else { return chat.activeBookFriend == friend }
            guard chat.isGroupMode, let member = chat.activeGroupMembers.first(where: { $0.id == memberID }) else { return false }
            return member.bookFriend == friend && member.target.id == target?.id
        }
    }

    func bookQuestion(in messages: [ChatMessage]) -> String {
        guard let question = messages.last(where: { $0.role == .user && !$0.assistanceMetadata.isExcludedFromContext }) else { return "" }
        return Self.promptContent(question.content, quotedExcerpt: question.assistanceMetadata.quotedExcerpt)
    }

    struct StreamSlot {
        let message: ChatMessage
        let candidates: [ResolvedModelTarget]
        let kind: RequestKind
        var systemPromptOverride: String?
        var temperatureOverride: Double? = nil
        var appendToExisting: Bool = false
        var tools: [LLMToolDefinition] = []
        var groupSanitizer: GroupStreamSanitizer? = nil
        var bookTurn: BookTurn? = nil
        var knowledgeChapterLimits: [UUID: Int]?
        var userProvidedURLs: Set<String> = []
    }

    @ObservationIgnored var activeGenerations: [UUID: ActiveGeneration] = [:]
    @ObservationIgnored var activeTitleTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var activeSummaryTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var activeSummaryTokens: [UUID: UUID] = [:]
    @ObservationIgnored var activeFriendMemoryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var activeFriendMemoryTokens: [String: UUID] = [:]
    @ObservationIgnored var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored let search: @Sendable (String) async throws -> SearchEvidence
    @ObservationIgnored let hasCustomSearchHandler: Bool
    @ObservationIgnored let stream: @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>
    @ObservationIgnored let webpageReader: (@Sendable (URL) async throws -> ReadablePage)?
    @ObservationIgnored let persistNewTurn: (ModelContext) throws -> Void
    @ObservationIgnored var customWebpageApprovalHandler: (@MainActor (URL, UUID) async -> WebpageApprovalDecision)?
    @ObservationIgnored var approvedWebpageHostsByConversation: [UUID: Set<String>] = [:]

    /// Conversations whose generation has not fully unwound yet (including while stopping).
    var activeConversationIDs: Set<UUID> = []
    /// Live speaker indicator (`"🧑‍💻 毒舌架构师·老王"`) while a group member has the floor.
    var activeGroupSpeakers: [UUID: String] = [:]
    var pendingWebpageApprovals: [PendingWebpageApproval] = []
    var extractingFriendKeys: Set<String> = []
    @ObservationIgnored var friendMemoryStore: FriendMemoryStore = .shared

    convenience init(
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> = { LLMClient.streamChat($0) }
    ) {
        self.init(search: { try await Self.defaultSearch($0) }, hasCustomSearchHandler: false, stream: stream)
    }

    init(
        search: @escaping @Sendable (String) async throws -> SearchEvidence,
        hasCustomSearchHandler: Bool = true,
        persistNewTurn: @escaping (ModelContext) throws -> Void = { try $0.save() },
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> = { LLMClient.streamChat($0) },
        webpageReader: (@Sendable (URL) async throws -> ReadablePage)? = nil,
        webpageApprovalHandler: (@MainActor (URL, UUID) async -> WebpageApprovalDecision)? = nil
    ) {
        self.persistNewTurn = persistNewTurn
        self.search = search
        self.hasCustomSearchHandler = hasCustomSearchHandler
        self.stream = stream
        self.webpageReader = webpageReader
        self.customWebpageApprovalHandler = webpageApprovalHandler
    }

    nonisolated private static func defaultSearch(_ query: String) async throws -> SearchEvidence {
        try AppCompliance.requireConsent()
        let key = KeychainService.shared.loadSecret(account: TavilySearchClient.keychainAccount)
        return try await TavilySearchClient.search(query: query, apiKey: key)
    }

    func isGenerating(in conversationID: UUID) -> Bool {
        activeConversationIDs.contains(conversationID)
    }

    func activeGroupSpeaker(in conversationID: UUID) -> String? {
        activeGroupSpeakers[conversationID]
    }

    func stopGeneration(for conversationID: UUID) {
        cancelWebpageApprovals(in: conversationID)
        activeGenerations[conversationID]?.task.cancel()
        activeTitleTasks[conversationID]?.cancel()
        activeSummaryTokens.removeValue(forKey: conversationID)
        activeSummaryTasks.removeValue(forKey: conversationID)?.cancel()
        let prefix = "\(conversationID.uuidString):"
        for key in activeFriendMemoryTasks.keys where key.hasPrefix(prefix) {
            activeFriendMemoryTokens.removeValue(forKey: key)
            activeFriendMemoryTasks.removeValue(forKey: key)?.cancel()
            let friendKey = String(key.dropFirst(prefix.count))
            refreshExtractingFriendKey(friendKey)
        }
        updateBackgroundExecution()
    }

    func stopGenerationAndWait(for conversationID: UUID) async {
        cancelWebpageApprovals(in: conversationID)
        if let generation = activeGenerations[conversationID] {
            generation.task.cancel()
            await generation.task.value
        }
        if let titleTask = activeTitleTasks[conversationID] {
            titleTask.cancel()
            await titleTask.value
        }
        activeSummaryTokens.removeValue(forKey: conversationID)
        if let summaryTask = activeSummaryTasks.removeValue(forKey: conversationID) {
            summaryTask.cancel()
            await summaryTask.value
        }
        let prefix = "\(conversationID.uuidString):"
        let friendKeys = activeFriendMemoryTasks.keys.filter { $0.hasPrefix(prefix) }
        var tasksToAwait: [Task<Void, Never>] = []
        for key in friendKeys {
            activeFriendMemoryTokens.removeValue(forKey: key)
            if let task = activeFriendMemoryTasks.removeValue(forKey: key) {
                task.cancel()
                tasksToAwait.append(task)
            }
            refreshExtractingFriendKey(String(key.dropFirst(prefix.count)))
        }
        for task in tasksToAwait {
            await task.value
        }
        updateBackgroundExecution()
    }

    func availableTargets(from providers: [ProviderConfig]) -> [ResolvedModelTarget] {
        ProviderConfig.readyTargets(in: providers)
    }

    struct SendTargets {
        let candidates: [[ResolvedModelTarget]]
        let routeNotice: String?
        let groupMentions: GroupDiscussionCoordinator.MentionParseResult?
        let mentionOnly: Bool
    }

    /// Used by both the disclosure and the send path, including routing and fallback.
    func sendTargets(text: String, attachments: [MessageAttachment], in conversation: Conversation,
                     providers: [ProviderConfig], kind: RequestKind = .answer, override: ResolvedModelTarget? = nil,
                     pickedMentions: [PickedGroupMention] = [], forGroupAction: Bool = false) -> SendTargets? {
        let requiresVision = attachments.contains { $0.kind == .image }
        var routeNotice: String?
        var groupMentions: GroupDiscussionCoordinator.MentionParseResult?
        var mentionOnly = false
        let slotsTargets: [[ResolvedModelTarget]]

        if conversation.isGroupMode {
            let activeMembers = conversation.activeGroupMembers
            var members = activeMembers
            if !forGroupAction {
                let mentions = GroupDiscussionCoordinator.extractMentions(in: text, activeMembers: conversation.groupMembers,
                                                                          pickedMentions: pickedMentions)
                groupMentions = .init(mentionsAll: mentions.mentionsAll, members: mentions.members.filter {
                    !$0.isMuted && AssistancePolicy.resolve($0.target, providers: providers) != nil
                })
                mentionOnly = conversation.assistanceSettings.groupSpeakingMode == .mentionOnly
                if mentionOnly { members = groupMentions?.members ?? [] }
            }
            let groupResolved = members.compactMap { AssistancePolicy.resolve($0.target, providers: providers) }
            guard !groupResolved.isEmpty else { return nil }
            var unique: [ResolvedModelTarget] = []
            var seen = Set<String>()
            for t in groupResolved where seen.insert(t.id).inserted {
                unique.append(t)
            }
            slotsTargets = unique.map { [$0] }
        } else if conversation.isArenaMode {
            let arenaResolved = conversation.arenaTargets.compactMap { target in
                AssistancePolicy.resolve(target, providers: providers)
            }
            guard arenaResolved.count >= 2 else { return nil }
            slotsTargets = arenaResolved.map { [$0] }
        } else {
            let chosenPrimary: ResolvedModelTarget
            if let override {
                guard let resolved = AssistancePolicy.resolve(override, providers: providers, requiresVision: requiresVision) else {
                    return nil
                }
                chosenPrimary = resolved
                if resolved.id != conversation.primaryTarget?.id {
                    routeNotice = String(localized: "本次指定：\(resolved.providerName) · \(resolved.modelDisplayName)")
                }
            } else {
                guard let basePrimary = conversation.primaryTarget else { return nil }

                if kind != .shortcut && conversation.assistanceSettings.automaticRouting {
                    if let routed = AssistancePolicy.route(
                        primary: basePrimary,
                        settings: conversation.assistanceSettings,
                        text: text,
                        attachments: attachments,
                        providers: providers
                    ) {
                        if routed.id != basePrimary.id {
                            routeNotice = String(localized: "已按输入类型选择：\(routed.providerName) · \(routed.modelDisplayName)")
                        }
                        chosenPrimary = routed
                    } else {
                        let intendedTarget: ResolvedModelTarget
                        if requiresVision {
                            intendedTarget = conversation.assistanceSettings.imageTarget ?? basePrimary
                        } else if AssistancePolicy.isCode(text: text, attachments: attachments),
                                  let code = conversation.assistanceSettings.codeTarget {
                            intendedTarget = code
                        } else {
                            intendedTarget = basePrimary
                        }
                        let earlyBackups = AssistancePolicy.fallbacks(
                            after: intendedTarget,
                            settings: conversation.assistanceSettings,
                            providers: providers,
                            requiresVision: requiresVision
                        )
                        guard !earlyBackups.isEmpty else { return nil }
                        chosenPrimary = intendedTarget
                    }
                } else if let live = AssistancePolicy.resolve(basePrimary, providers: providers) {
                    chosenPrimary = live
                } else {
                    let earlyBackups = kind == .shortcut ? [] : AssistancePolicy.fallbacks(
                        after: basePrimary,
                        settings: conversation.assistanceSettings,
                        providers: providers,
                        requiresVision: requiresVision
                    )
                    guard !earlyBackups.isEmpty else { return nil }
                    chosenPrimary = basePrimary
                }
            }

            let backups = kind == .shortcut ? [] : AssistancePolicy.fallbacks(
                after: chosenPrimary,
                settings: conversation.assistanceSettings,
                providers: providers,
                requiresVision: requiresVision
            )
            slotsTargets = [[chosenPrimary] + backups]
        }
        return SendTargets(candidates: slotsTargets, routeNotice: routeNotice, groupMentions: groupMentions, mentionOnly: mentionOnly)
    }

    @discardableResult
    func sendUserMessage(
        text: String,
        attachments: [MessageAttachment],
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        kind: RequestKind = .answer,
        options: GenerationOptions = GenerationOptions()
    ) -> SendOutcome {
        sendUserMessageInternal(
            text: text,
            attachments: attachments,
            in: conversation,
            providers: providers,
            context: context,
            kind: kind,
            options: options
        )
    }

    func sendUserMessageInternal(
        text: String,
        attachments: [MessageAttachment],
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        kind: RequestKind,
        options: GenerationOptions,
        editing original: ChatMessage? = nil,
        keepBranch: Bool = false
    ) -> SendOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return .emptyInput }
        guard !isGenerating(in: conversation.id) else { return .busy }

        var validatedSearchQuery: String?
        if let rawSearch = options.searchQuery {
            let sq = rawSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sq.isEmpty, sq.count <= TavilySearchClient.maximumQueryCharacters else {
                return .invalidSearch
            }
            validatedSearchQuery = sq
        }

        guard let plan = sendTargets(text: text, attachments: attachments, in: conversation, providers: providers,
                                     kind: kind, override: options.overrideTarget, pickedMentions: options.pickedMentions),
              options.authorizedGroupMentions == nil || (plan.mentionOnly && options.authorizedGroupMentions == plan.groupMentions) else {
            return .noAvailableModel
        }
        guard PersistenceController.canCommitUserData(in: context) else { return .saveFailed }
        // Commit pre-existing edits first so rollback below affects only this turn.
        do {
            if context.hasChanges { try context.save() }
        } catch { return .saveFailed }

        var explicitParentID: UUID?
        if let original {
            if keepBranch {
                ConversationTree.ensureExplicitParentLinks(in: conversation)
                explicitParentID = original.parentMessageID ?? ConversationTree.virtualRootID
            } else if ConversationTree.usesTree(conversation) {
                let originalParent = original.parentMessageID ?? ConversationTree.virtualRootID
                let subtree = ConversationTree.descendantSubtree(from: original, in: conversation)
                guard !subtree.isEmpty else { return .emptyInput }
                let removedIDs = Set(subtree.map(\.id))
                conversation.messages.removeAll { removedIDs.contains($0.id) }
                for message in subtree {
                    context.delete(message)
                }
                explicitParentID = originalParent
                if let activeLeaf = conversation.activeLeafMessageID, removedIDs.contains(activeLeaf) {
                    conversation.activeLeafMessageID = originalParent == ConversationTree.virtualRootID ? nil : originalParent
                }
            } else {
                let sorted = ConversationTree.activeMessages(in: conversation)
                guard let index = sorted.firstIndex(where: { $0.id == original.id }) else { return .emptyInput }
                for message in sorted[index...] {
                    conversation.messages.removeAll { $0.id == message.id }
                    context.delete(message)
                }
            }
        }
        let slotsTargets = plan.candidates
        let isArena = slotsTargets.count > 1
        let routeNotice = plan.routeNotice
        if !isArena, options.overrideTarget == nil, conversation.primaryTarget == nil {
            conversation.primaryTarget = availableTargets(from: providers).first
        }

        let shouldUseTree = explicitParentID != nil || ConversationTree.usesTree(conversation)
        let resolvedParentID: UUID?
        if let explicitParentID {
            resolvedParentID = explicitParentID
        } else if shouldUseTree {
            resolvedParentID = ConversationTree.currentAnchorID(in: conversation) ?? ConversationTree.virtualRootID
        } else {
            resolvedParentID = nil
        }

        // Snapshot prior branch messages before appending when branching at an earlier parent.
        let priorBranchMessages: [ChatMessage]
        if let explicitParentID {
            if explicitParentID == ConversationTree.virtualRootID {
                priorBranchMessages = []
            } else {
                let savedLeaf = conversation.activeLeafMessageID
                conversation.activeLeafMessageID = explicitParentID
                priorBranchMessages = ConversationTree.activeMessages(in: conversation)
                conversation.activeLeafMessageID = savedLeaf
            }
        } else {
            priorBranchMessages = ConversationTree.activeMessages(in: conversation)
        }

        let nextSort = conversation.nextMessageSortIndex()
        let userMsg = ChatMessage(
            role: .user,
            content: trimmed,
            attachments: attachments,
            sortIndex: nextSort
        )
        if let quote = options.quotedExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty {
            var userMeta = AssistanceMetadata()
            userMeta.quotedExcerpt = String(quote.prefix(1200))
            userMsg.assistanceMetadata = userMeta
        }
        userMsg.assistanceMetadata.selectedMemoryIDs = options.selectedMemoryIDs
        userMsg.assistanceMetadata.omittedMemory = options.omitMemory
        if options.omitKnowledge { userMsg.assistanceMetadata.omittedKnowledge = true }
        userMsg.parentMessageID = resolvedParentID
        userMsg.conversation = conversation
        conversation.messages.append(userMsg)
        context.insert(userMsg)

        let isFirstUserTurnOnBranch = !priorBranchMessages.contains(where: { $0.role == .user })
        if isFirstUserTurnOnBranch && Conversation.isDefaultTitle(conversation.title) {
            conversation.title = Self.makeConversationTitle(from: trimmed, attachments: attachments)
        }
        let titleSnapshotForAutoGen = conversation.title
        conversation.updatedAt = Date()

        let historySnapshot = buildPromptHistory(
            messages: priorBranchMessages + [userMsg],
            limit: conversation.contextMessageLimit, conversation: conversation
        )
        if original != nil {
            invalidateStaleRollingSummaryIfNeeded(in: conversation, branchMessages: priorBranchMessages + [userMsg])
        }

        let memoryInfo = prepareMemory(
            conversation: conversation,
            omitMemory: options.omitMemory,
            selectedIDs: options.selectedMemoryIDs,
            topic: trimmed,
            context: context
        )

        if conversation.isGroupMode {
            if shouldUseTree {
                conversation.activeLeafMessageID = userMsg.id
            }
            guard saveNewTurn(in: context) else { return .saveFailed }
            let shouldAutoTitle = kind == .answer && !plan.mentionOnly
                && conversation.assistanceSettings.autoGenerateTitle
                && isFirstUserTurnOnBranch
            launchGroupRelaySession(
                mode: .afterUserMessage(
                    userMessage: userMsg,
                    priorMessages: priorBranchMessages,
                    searchQuery: validatedSearchQuery,
                    omitMemory: options.omitMemory,
                    memoryInfo: memoryInfo,
                    expectedTitleForAutoGenerate: shouldAutoTitle ? titleSnapshotForAutoGen : nil,
                    mentions: plan.groupMentions,
                    mentionOnly: plan.mentionOnly
                ),
                in: conversation,
                providers: providers,
                context: context
            )
            return .sent
        }

        let toolsToAttach: [LLMToolDefinition]
        if !isArena && kind == .answer && conversation.assistanceSettings.enableAgentTools {
            let omitKnowledge = options.omitKnowledge
            let hasSearchEngine = TavilySearchClient.isConfigured
            let hasKB = !omitKnowledge && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty
            toolsToAttach = AgentToolRunner.definitions(
                hasTavilyKey: hasSearchEngine,
                hasKnowledgeBase: hasKB
            )
        } else {
            toolsToAttach = []
        }

        let groupID: UUID? = slotsTargets.count > 1 ? UUID() : nil
        var slots: [StreamSlot] = []

        for (idx, candidateChain) in slotsTargets.enumerated() {
            let primaryTarget = candidateChain[0]
            let replyMsg = ChatMessage(
                role: .assistant,
                target: primaryTarget,
                comparisonGroupID: groupID,
                isSelectedInGroup: idx == 0,
                isStreaming: true,
                sortIndex: nextSort + 1 + idx
            )
            if shouldUseTree {
                replyMsg.parentMessageID = userMsg.id
            }
            var meta = AssistanceMetadata()
            meta.selectedMemoryIDs = options.selectedMemoryIDs
            meta.omittedKnowledge = options.omitKnowledge
            meta.omittedMemory = options.omitMemory && conversation.assistanceSettings.usePersonalMemory
            meta.memoryCount = memoryInfo.count
            meta.routeNotice = routeNotice
            meta.requestedSearchQuery = validatedSearchQuery
            if meta.hasPersistedContent {
                replyMsg.assistanceMetadata = meta
            }
            replyMsg.conversation = conversation
            conversation.messages.append(replyMsg)
            context.insert(replyMsg)
            slots.append(StreamSlot(
                message: replyMsg,
                candidates: candidateChain,
                kind: kind,
                systemPromptOverride: memoryInfo.systemPrompt,
                appendToExisting: false,
                tools: toolsToAttach,
                bookTurn: conversation.activeBookFriend.map { BookTurn(friend: $0, question: Self.promptContent(trimmed, quotedExcerpt: options.quotedExcerpt)) },
                userProvidedURLs: kind == .answer && original == nil
                    ? AgentToolRunner.extractUserProvidedURLs(from: [trimmed]) : []
            ))
        }

        if shouldUseTree, let firstReply = slots.first?.message {
            conversation.activeLeafMessageID = firstReply.id
        }

        guard saveNewTurn(in: context) else { return .saveFailed }

        let shouldAutoTitle = kind == .answer
            && conversation.assistanceSettings.autoGenerateTitle
            && isFirstUserTurnOnBranch

        launchStreamingTasks(
            slots: slots,
            historySnapshot: historySnapshot,
            searchQuery: validatedSearchQuery,
            conversation: conversation,
            providers: providers,
            context: context,
            expectedTitleForAutoGenerate: shouldAutoTitle ? titleSnapshotForAutoGen : nil
        )
        return .sent
    }

    func saveNewTurn(in context: ModelContext) -> Bool {
        do {
            context.processPendingChanges()
            try persistNewTurn(context)
            return true
        } catch {
            context.rollback()
            return false
        }
    }

    func insertContextDivider(in conversation: Conversation, context: ModelContext) {
        guard !isGenerating(in: conversation.id),
              PersistenceController.canCommitUserData(in: context) else { return }
        activeSummaryTokens.removeValue(forKey: conversation.id)
        activeSummaryTasks.removeValue(forKey: conversation.id)?.cancel()
        RollingContextSummaryStore.shared.clear(for: conversation.id)
        updateBackgroundExecution()
        let useTree = ConversationTree.usesTree(conversation)
        let parentID = useTree
            ? (ConversationTree.currentAnchorID(in: conversation) ?? ConversationTree.virtualRootID)
            : nil
        let nextSort = conversation.nextMessageSortIndex()
        let divider = ChatMessage(
            role: .system,
            content: String(localized: "已清除上文，以下开启新话题"),
            sortIndex: nextSort
        )
        var meta = AssistanceMetadata()
        meta.isContextDivider = true
        divider.assistanceMetadata = meta
        divider.parentMessageID = parentID
        divider.conversation = conversation
        conversation.messages.append(divider)
        context.insert(divider)
        if useTree {
            conversation.activeLeafMessageID = divider.id
        }
        conversation.updatedAt = Date()
        try? context.save()
    }

    func toggleContextExclusion(for message: ChatMessage, context: ModelContext) {
        var meta = message.assistanceMetadata
        meta.isExcludedFromContext.toggle()
        if meta.hasPersistedContent {
            message.assistanceMetadata = meta
        } else {
            message.assistanceMetadataData = nil
        }
        try? context.save()
    }

    func toggleBookmark(for message: ChatMessage, context: ModelContext) {
        var meta = message.assistanceMetadata
        meta.isBookmarked.toggle()
        meta.bookmarkUpdatedTimestamp = Date().timeIntervalSince1970
        let isBookmarkedNow = meta.isBookmarked
        if meta.hasPersistedContent {
            message.assistanceMetadata = meta
        } else {
            message.assistanceMetadataData = nil
        }
        try? context.save()
        if let conv = message.conversation {
            if !isBookmarkedNow {
                SpotlightIndexService.shared.removeMessage(conversationID: conv.id, messageID: message.id)
            }
            SpotlightIndexService.shared.indexConversation(conv)
        }
    }

    /// Updates an earlier user turn, optionally preserving the old branch as a sibling, and regenerates fresh answers.
    @discardableResult
    func editUserMessageAndResend(
        userMessage: ChatMessage,
        newText: String,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        keepBranch: Bool = false,
        authorizedGroupMentions: GroupDiscussionCoordinator.MentionParseResult? = nil
    ) async -> SendOutcome {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !userMessage.attachments.isEmpty else { return .emptyInput }
        await stopGenerationAndWait(for: conversation.id)

        let active = ConversationTree.activeMessages(in: conversation)
        guard let idx = active.firstIndex(where: { $0.id == userMessage.id }) else { return .emptyInput }

        let attachmentsSnapshot = userMessage.attachments
        let nextAssistantMeta = active[(idx + 1)...].first(where: { $0.role == .assistant })?.assistanceMetadata
        let preservedOptions = GenerationOptions(
            selectedMemoryIDs: userMessage.assistanceMetadata.selectedMemoryIDs ?? nextAssistantMeta?.selectedMemoryIDs,
            omitMemory: userMessage.assistanceMetadata.omittedMemory || nextAssistantMeta?.omittedMemory == true,
            omitKnowledge: userMessage.assistanceMetadata.omittedKnowledge || nextAssistantMeta?.omittedKnowledge == true,
            searchQuery: nextAssistantMeta?.requestedSearchQuery,
            quotedExcerpt: userMessage.assistanceMetadata.quotedExcerpt,
            authorizedGroupMentions: authorizedGroupMentions
        )

        return sendUserMessageInternal(
            text: trimmed,
            attachments: attachmentsSnapshot,
            in: conversation,
            providers: providers,
            context: context,
            kind: .answer,
            options: preservedOptions,
            editing: userMessage,
            keepBranch: keepBranch
        )
    }

    func deleteSingleMessage(
        _ message: ChatMessage,
        in conversation: Conversation,
        context: ModelContext
    ) async {
        if isGenerating(in: conversation.id) || activeTitleTasks[conversation.id] != nil || activeSummaryTasks[conversation.id] != nil {
            await stopGenerationAndWait(for: conversation.id)
        }
        let deletedID = message.id
        let convID = conversation.id
        ConversationTree.detachBeforeDeleting(message, in: conversation)
        conversation.messages.removeAll { $0.id == deletedID }
        context.delete(message)
        invalidateStaleRollingSummaryIfNeeded(in: conversation)
        conversation.updatedAt = Date()
        guard (try? context.save()) != nil else { return }
        let spotlight = SpotlightIndexService.shared
        spotlight.removeMessage(conversationID: convID, messageID: deletedID)
        spotlight.indexConversation(conversation)
    }

    func selectRevision(
        index targetIndex: Int,
        for assistantMessage: ChatMessage,
        context: ModelContext
    ) {
        guard !assistantMessage.isStreaming else { return }
        var meta = assistantMessage.assistanceMetadata
        if meta.activeRevisionIndex == nil,
           (!assistantMessage.content.isEmpty || !assistantMessage.reasoningContent.isEmpty || !assistantMessage.attachments.isEmpty) {
            meta.revisions.append(Self.snapshotRevision(of: assistantMessage))
        }
        guard meta.revisions.indices.contains(targetIndex) else { return }

        let chosen = meta.revisions[targetIndex]
        assistantMessage.applyRevision(chosen, metadata: &meta)

        if targetIndex == meta.revisions.count - 1 {
            meta.revisions.removeLast()
            meta.activeRevisionIndex = nil
        } else {
            meta.activeRevisionIndex = targetIndex
        }
        assistantMessage.assistanceMetadata = meta
        try? context.save()
    }

    func replyTarget(_ message: ChatMessage, in conversation: Conversation, providers: [ProviderConfig]) -> ResolvedModelTarget? {
        guard let id = message.providerID else {
            return conversation.primaryTarget.flatMap { AssistancePolicy.resolve($0, providers: providers) }
        }
        guard let provider = providers.first(where: { $0.id == id && $0.isEnabled && !$0.isDeleted }),
              let model = provider.enabledModels.first(where: { $0.id == message.modelID }) else { return nil }
        return provider.makeTarget(for: model)
    }

    func replyPersona(for message: ChatMessage, in conversation: Conversation, target: ResolvedModelTarget) -> GroupMember? {
        let meta = message.assistanceMetadata
        if let id = meta.groupMemberID, var member = conversation.groupMembers.first(where: { $0.id == id }) {
            // An alternate model may keep the public role and AI attribution, but receives none of the bound samples.
            if member.target.id != target.id {
                member.persona = member.isSimulatedPersona ? GroupPersona() : nil
                member.bookFriend = nil
            }
            if member.persona == nil, meta.isPersonaSimulation { member.persona = GroupPersona() }
            return member
        }
        guard let name = meta.groupMemberName, !name.isEmpty else { return nil }
        var historical = GroupMember(id: meta.groupMemberID ?? UUID(), name: name, title: meta.groupMemberTitle ?? "",
                                     avatarEmoji: meta.groupMemberEmoji ?? "🤖", accentHex: message.accentHex,
                                     rolePrompt: "", target: target)
        if meta.isPersonaSimulation { historical.persona = GroupPersona() }
        return historical
    }

    func titleTarget(in conversation: Conversation, providers: [ProviderConfig]) -> ResolvedModelTarget? {
        if let utility = AppPreferences.shared.resolvedUtilityTarget(in: providers) {
            return utility
        }
        let target = conversation.primaryTarget
            ?? conversation.activeGroupMembers.first?.target
            ?? conversation.arenaTargets.first
            ?? availableTargets(from: providers).first
        return target.flatMap { AssistancePolicy.resolve($0, providers: providers) }
    }

    func replyFallbacks(for message: ChatMessage, after target: ResolvedModelTarget, in conversation: Conversation,
                        providers: [ProviderConfig], requiresVision: Bool = false) -> [ResolvedModelTarget] {
        guard !conversation.isGroupMode, !conversation.isArenaMode, !message.isSynthesis,
              message.comparisonGroupID == nil, message.assistanceMetadata.groupMemberID == nil,
              message.assistanceMetadata.groupMemberName?.isEmpty != false else { return [] }
        return AssistancePolicy.fallbacks(after: target, settings: conversation.assistanceSettings,
                                          providers: providers, requiresVision: requiresVision)
    }

    func regenerate(
        assistantMessage: ChatMessage,
        overrideTarget: ResolvedModelTarget? = nil,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) {
        guard !isGenerating(in: conversation.id),
              PersistenceController.canCommitUserData(in: context) else { return }
        let requested = overrideTarget ?? replyTarget(assistantMessage, in: conversation, providers: providers)
        guard let requested, let resolvedTarget = AssistancePolicy.resolve(requested, providers: providers) else { return }
        if assistantMessage.isSynthesis, let gid = assistantMessage.comparisonGroupID {
            _ = synthesize(groupID: gid, target: resolvedTarget, in: conversation, providers: providers, context: context)
            return
        }

        let active = ConversationTree.activeMessages(in: conversation)
        guard let targetIdx = active.firstIndex(where: { $0.id == assistantMessage.id }) else { return }

        if let existingSummary = RollingContextSummaryStore.shared.summary(for: conversation.id) {
            let summaryIdx = active.firstIndex(where: { $0.id == existingSummary.lastCoveredMessageID })
            if summaryIdx == nil || targetIdx <= summaryIdx! {
                activeSummaryTokens.removeValue(forKey: conversation.id)
                activeSummaryTasks.removeValue(forKey: conversation.id)?.cancel()
                RollingContextSummaryStore.shared.clear(for: conversation.id)
                updateBackgroundExecution()
            }
        }

        let cutoffMessages = Array(active[..<targetIdx]).filter { msg in
            if let gid = assistantMessage.comparisonGroupID, msg.comparisonGroupID == gid {
                return false
            }
            return true
        }

        let prevMeta = assistantMessage.assistanceMetadata
        let groupPersona = replyPersona(for: assistantMessage, in: conversation, target: resolvedTarget)
        let preferEnglishGroup = groupPersona != nil
            ? GroupDiscussionCoordinator.prefersEnglishPrompts(in: cutoffMessages)
            : false
        var personaExcerpts: [PersonaExcerpt]?

        let historySnapshot: [LLMPromptMessage]
        if let groupPersona {
            historySnapshot = GroupDiscussionCoordinator.buildPromptHistory(
                messages: cutoffMessages,
                for: groupPersona,
                limit: conversation.contextMessageLimit,
                preferEnglish: preferEnglishGroup,
                recordReferences: { personaExcerpts = $0 }
            )
        } else {
            historySnapshot = buildPromptHistory(
                messages: cutoffMessages,
                limit: conversation.contextMessageLimit, conversation: conversation
            )
        }
        guard !historySnapshot.isEmpty else { return }

        var preservedRevisions = prevMeta.revisions
        if prevMeta.activeRevisionIndex == nil,
           (!assistantMessage.content.isEmpty || !assistantMessage.reasoningContent.isEmpty || !assistantMessage.attachments.isEmpty) {
            preservedRevisions.append(Self.snapshotRevision(of: assistantMessage))
        }

        let memoryInfo = prepareMemory(
            conversation: conversation,
            omitMemory: prevMeta.omittedMemory,
            selectedIDs: prevMeta.selectedMemoryIDs,
            topic: bookQuestion(in: cutoffMessages),
            context: context
        )

        let requiresVision = historySnapshot.last?.attachments.contains(where: { $0.kind == .image }) ?? false
        let isInArena = assistantMessage.comparisonGroupID != nil
        let backups = replyFallbacks(for: assistantMessage, after: resolvedTarget, in: conversation,
                                    providers: providers, requiresVision: requiresVision)

        let toolsToAttach: [LLMToolDefinition]
        if !isInArena && groupPersona == nil && conversation.assistanceSettings.enableAgentTools {
            let omitKnowledge = prevMeta.omittedKnowledge
            let hasSearchEngine = TavilySearchClient.isConfigured
            let hasKB = !omitKnowledge && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty
            toolsToAttach = AgentToolRunner.definitions(
                hasTavilyKey: hasSearchEngine,
                hasKnowledgeBase: hasKB
            )
        } else {
            toolsToAttach = []
        }

        assistantMessage.providerID = resolvedTarget.providerID
        assistantMessage.providerName = resolvedTarget.providerName
        assistantMessage.modelID = resolvedTarget.modelID
        assistantMessage.modelDisplayName = resolvedTarget.modelDisplayName
        assistantMessage.accentHex = groupPersona?.accentHex ?? resolvedTarget.accentHex
        assistantMessage.content = ""
        assistantMessage.reasoningContent = ""
        assistantMessage.attachments = []
        assistantMessage.errorMessage = nil
        assistantMessage.promptTokens = nil
        assistantMessage.completionTokens = nil
        assistantMessage.cachedTokens = nil
        assistantMessage.latencyMs = nil
        assistantMessage.thinkingDurationMs = nil
        assistantMessage.finishReason = nil
        assistantMessage.isStreaming = true

        var freshMeta = AssistanceMetadata()
        freshMeta.arenaDecisions = prevMeta.arenaDecisions
        freshMeta.selectedMemoryIDs = prevMeta.selectedMemoryIDs
        freshMeta.omittedMemory = prevMeta.omittedMemory
        freshMeta.omittedKnowledge = prevMeta.omittedKnowledge
        freshMeta.memoryCount = memoryInfo.count
        freshMeta.requestedSearchQuery = prevMeta.requestedSearchQuery
        freshMeta.isBookmarked = prevMeta.isBookmarked
        freshMeta.bookmarkUpdatedTimestamp = prevMeta.bookmarkUpdatedTimestamp
        freshMeta.isExcludedFromContext = prevMeta.isExcludedFromContext
        freshMeta.revisions = preservedRevisions
        freshMeta.activeRevisionIndex = nil
        freshMeta.personaExcerpts = personaExcerpts
        freshMeta.groupMemberID = prevMeta.groupMemberID
        freshMeta.groupMemberName = prevMeta.groupMemberName
        freshMeta.groupMemberTitle = prevMeta.groupMemberTitle
        freshMeta.groupMemberEmoji = prevMeta.groupMemberEmoji
        freshMeta.isPersonaSimulation = groupPersona?.isSimulatedPersona == true
        freshMeta.groupSpeechIntent = prevMeta.groupSpeechIntent
        freshMeta.groupReplyToMessageID = prevMeta.groupReplyToMessageID
        freshMeta.groupReplyToSpeaker = prevMeta.groupReplyToSpeaker
        freshMeta.groupReplyToExcerpt = prevMeta.groupReplyToExcerpt
        if freshMeta.hasPersistedContent {
            assistantMessage.assistanceMetadata = freshMeta
        } else {
            assistantMessage.assistanceMetadataData = nil
        }

        try? context.save()

        let effectiveSystemPrompt: String
        let tempOverride: Double?
        let sanitizer: GroupStreamSanitizer?
        if let groupPersona {
            effectiveSystemPrompt = GroupDiscussionCoordinator.buildSystemPrompt(
                for: groupPersona,
                activeMembers: conversation.activeGroupMembers.isEmpty ? [groupPersona] : conversation.activeGroupMembers,
                speechStyle: conversation.assistanceSettings.groupSpeechStyle,
                intent: prevMeta.groupSpeechIntent ?? .openPerspective,
                baseSystemPrompt: memoryInfo.systemPrompt,
                allowPass: false,
                preferEnglish: preferEnglishGroup
            )
            tempOverride = groupPersona.temperature
            sanitizer = GroupStreamSanitizer(
                speakerName: groupPersona.name,
                speakerDisplayLabel: groupPersona.displayLabel
            )
        } else {
            effectiveSystemPrompt = memoryInfo.systemPrompt
            tempOverride = nil
            sanitizer = nil
        }

        let slot = StreamSlot(
            message: assistantMessage,
            candidates: [resolvedTarget] + backups,
            kind: .regeneration,
            systemPromptOverride: effectiveSystemPrompt,
            temperatureOverride: tempOverride,
            tools: toolsToAttach,
            groupSanitizer: sanitizer,
            bookTurn: (groupPersona?.bookFriend ?? conversation.activeBookFriend).map {
                BookTurn(friend: $0, question: bookQuestion(in: cutoffMessages), memberID: groupPersona?.id)
            }
        )

        launchStreamingTasks(
            slots: [slot],
            historySnapshot: historySnapshot,
            searchQuery: prevMeta.requestedSearchQuery,
            conversation: conversation,
            providers: providers,
            context: context
        )
    }

    /// Continues generating seamlessly from a length-truncated assistant response without re-running from scratch.
    func continueGeneration(
        assistantMessage: ChatMessage,
        in conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext
    ) {
        guard !isGenerating(in: conversation.id),
              PersistenceController.canCommitUserData(in: context),
              !assistantMessage.isStreaming,
              !assistantMessage.content.isEmpty else {
            return
        }

        let active = ConversationTree.activeMessages(in: conversation)
        guard let targetIdx = active.firstIndex(where: { $0.id == assistantMessage.id }) else { return }

        let upToMessage = Array(active[...targetIdx]).filter { msg in
            if let gid = assistantMessage.comparisonGroupID, msg.comparisonGroupID == gid {
                return msg.id == assistantMessage.id
            }
            return true
        }

        guard let resolvedTarget = replyTarget(assistantMessage, in: conversation, providers: providers) else { return }

        let prevMeta = assistantMessage.assistanceMetadata
        let groupPersona = replyPersona(for: assistantMessage, in: conversation, target: resolvedTarget)
        let preferEnglishGroup = groupPersona != nil
            ? GroupDiscussionCoordinator.prefersEnglishPrompts(in: upToMessage)
            : false
        var personaExcerpts: [PersonaExcerpt]?

        let continuationCue = "Continue writing directly from the exact point where your previous message stopped. Do not repeat any text already written or add introductory remarks."
        let historySnapshot: [LLMPromptMessage]
        if let groupPersona {
            historySnapshot = GroupDiscussionCoordinator.buildPromptHistory(
                messages: upToMessage,
                for: groupPersona,
                limit: conversation.contextMessageLimit,
                trailingCueIfNeeded: continuationCue,
                preferEnglish: preferEnglishGroup,
                recordReferences: { personaExcerpts = $0 }
            )
        } else {
            var built = buildPromptHistory(
                messages: upToMessage,
                limit: conversation.contextMessageLimit, conversation: conversation
            )
            guard !built.isEmpty else { return }
            built.append(LLMPromptMessage(
                role: .user,
                content: continuationCue,
                attachments: []
            ))
            historySnapshot = built
        }
        guard !historySnapshot.isEmpty else { return }

        let memoryInfo = prepareMemory(
            conversation: conversation,
            omitMemory: prevMeta.omittedMemory,
            selectedIDs: prevMeta.selectedMemoryIDs,
            topic: bookQuestion(in: upToMessage),
            context: context
        )

        assistantMessage.errorMessage = nil
        if let personaExcerpts { assistantMessage.assistanceMetadata.appendPersonaExcerpts(personaExcerpts) }
        if prevMeta.claimChecks?.isEmpty == false {
            var meta = assistantMessage.assistanceMetadata
            if meta.activeRevisionIndex == nil { meta.revisions.append(Self.snapshotRevision(of: assistantMessage)) }
            meta.activeRevisionIndex = nil
            meta.claimChecks = nil
            assistantMessage.assistanceMetadata = meta
        }
        if groupPersona?.isSimulatedPersona == true { assistantMessage.assistanceMetadata.isPersonaSimulation = true }
        assistantMessage.finishReason = nil
        assistantMessage.isStreaming = true
        try? context.save()

        let effectiveSystemPrompt: String
        let tempOverride: Double?
        let sanitizer: GroupStreamSanitizer?
        if let groupPersona {
            effectiveSystemPrompt = GroupDiscussionCoordinator.buildSystemPrompt(
                for: groupPersona,
                activeMembers: conversation.activeGroupMembers.isEmpty ? [groupPersona] : conversation.activeGroupMembers,
                speechStyle: conversation.assistanceSettings.groupSpeechStyle,
                intent: prevMeta.groupSpeechIntent ?? .openPerspective,
                baseSystemPrompt: memoryInfo.systemPrompt,
                allowPass: false,
                preferEnglish: preferEnglishGroup
            )
            tempOverride = groupPersona.temperature
            sanitizer = GroupStreamSanitizer(
                speakerName: groupPersona.name,
                speakerDisplayLabel: groupPersona.displayLabel,
                isContinuation: true
            )
        } else {
            effectiveSystemPrompt = memoryInfo.systemPrompt
            tempOverride = nil
            sanitizer = nil
        }

        let continuationBackups = replyFallbacks(for: assistantMessage, after: resolvedTarget, in: conversation, providers: providers)

        let slot = StreamSlot(
            message: assistantMessage,
            candidates: [resolvedTarget] + continuationBackups,
            kind: .continuation,
            systemPromptOverride: effectiveSystemPrompt,
            temperatureOverride: tempOverride,
            appendToExisting: true,
            groupSanitizer: sanitizer,
            bookTurn: (groupPersona?.bookFriend ?? conversation.activeBookFriend).map {
                BookTurn(friend: $0, question: bookQuestion(in: upToMessage), memberID: groupPersona?.id)
            }
        )

        launchStreamingTasks(
            slots: [slot],
            historySnapshot: historySnapshot,
            searchQuery: nil,
            conversation: conversation,
            providers: providers,
            context: context
        )
    }

    @discardableResult
    func forkConversation(
        upTo message: ChatMessage,
        in conversation: Conversation,
        context: ModelContext
    ) -> Conversation {
        let active = ConversationTree.activeMessages(in: conversation)
        let prefixSlice: [ChatMessage]
        if let idx = active.firstIndex(where: { $0.id == message.id }) {
            prefixSlice = Array(active[...idx]).filter { candidate in
                if let gid = candidate.comparisonGroupID {
                    if candidate.id == message.id { return true }
                    if message.comparisonGroupID == gid { return false }
                    return candidate.isSelectedInGroup
                }
                return true
            }
        } else {
            prefixSlice = []
        }

        let forked = Conversation(
            title: String(localized: "\(conversation.title) · 分支"),
            isPinned: false,
            assistantID: conversation.assistantID,
            assistantEmoji: conversation.assistantEmoji,
            systemPrompt: conversation.systemPrompt,
            temperature: conversation.temperature,
            useCustomTemperature: conversation.useCustomTemperature,
            topP: conversation.topP,
            maxOutputTokens: conversation.maxOutputTokens,
            contextMessageLimit: conversation.contextMessageLimit,
            enableThinking: conversation.enableThinking,
            thinkingBudgetTokens: conversation.thinkingBudgetTokens,
            isArenaMode: false,
            primaryTarget: conversation.primaryTarget,
            arenaTargets: conversation.arenaTargets
        )
        forked.assistanceSettings = conversation.assistanceSettings
        forked.assistanceSettings.voicePractice = nil
        forked.folderTag = conversation.folderTag
        guard PersistenceController.canCommitUserData(in: context) else { return conversation }
        context.insert(forked)

        for (index, src) in prefixSlice.enumerated() {
            let copy = ChatMessage(
                role: src.role,
                content: src.content,
                reasoningContent: src.reasoningContent,
                attachments: src.attachments,
                comparisonGroupID: nil,
                isSelectedInGroup: true,
                isStreaming: false,
                sortIndex: index,
                createdAt: src.createdAt
            )
            copy.providerID = src.providerID
            copy.providerName = src.providerName
            copy.modelID = src.modelID
            copy.modelDisplayName = src.modelDisplayName
            copy.accentHex = src.accentHex
            copy.promptTokens = src.promptTokens
            copy.completionTokens = src.completionTokens
            copy.cachedTokens = src.cachedTokens
            copy.latencyMs = src.latencyMs
            copy.thinkingDurationMs = src.thinkingDurationMs
            copy.finishReason = src.finishReason
            if src.assistanceMetadataData != nil {
                var meta = src.assistanceMetadata
                meta.revisions = []
                meta.arenaDecisions = nil
                meta.activeRevisionIndex = nil
                if meta.hasPersistedContent {
                    copy.assistanceMetadata = meta
                }
            }
            copy.conversation = forked
            forked.messages.append(copy)
            context.insert(copy)
        }
        try? context.save()
        return forked
    }

    // MARK: - Lifecycle & Helpers

    static func outcomeStatus(of message: ChatMessage) -> RequestStatus {
        guard isAlive(message) else { return .interrupted }
        if let status = message.latestRequest?.status, status != .succeeded { return status }
        guard message.errorMessage == nil else { return .failed }
        return message.latestRequest?.status == .succeeded || !message.content.isEmpty || !message.attachments.isEmpty ? .succeeded : .failed
    }

    func finishGeneration(conversationID: UUID, token: UUID, statuses: [RequestStatus]) {
        guard activeGenerations[conversationID]?.token == token else { return }
        activeGenerations.removeValue(forKey: conversationID)
        activeConversationIDs.remove(conversationID)
        activeGroupSpeakers.removeValue(forKey: conversationID)
        LiveActivityCoordinator.shared.end(conversationID: conversationID, outcome: GenerationOutcome(statuses: statuses, stopped: Task.isCancelled))
        updateBackgroundExecution()
    }

    func invalidateStaleRollingSummaryIfNeeded(
        in conversation: Conversation,
        branchMessages: [ChatMessage]? = nil
    ) {
        guard let summary = RollingContextSummaryStore.shared.summary(for: conversation.id) else { return }
        let active = branchMessages ?? ConversationTree.activeMessages(in: conversation)
        let latestDividerID = active.last(where: { $0.assistanceMetadata.isContextDivider })?.id
        let collapsed = eligiblePromptContext(active)
        let dropped = RollingContextSummaryStore.droppedMessages(from: collapsed, limit: conversation.contextMessageLimit)
        if !RollingContextSummaryStore.isSummaryValid(summary, dropped: dropped, latestContextDividerID: latestDividerID) {
            activeSummaryTokens.removeValue(forKey: conversation.id)
            activeSummaryTasks.removeValue(forKey: conversation.id)?.cancel()
            RollingContextSummaryStore.shared.clear(for: conversation.id)
            updateBackgroundExecution()
        }
    }

    func updateBackgroundExecution() {
        if activeGenerations.isEmpty && activeTitleTasks.isEmpty && activeSummaryTasks.isEmpty && activeFriendMemoryTasks.isEmpty {
            endBackgroundTaskIfNeeded()
        } else if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "iOSBox.LLMStreaming") { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleBackgroundTimeExpired()
                }
            }
        }
    }

    private func handleBackgroundTimeExpired() {
        for generation in activeGenerations.values {
            try? generation.context.save()
            generation.task.cancel()
        }
        for titleTask in activeTitleTasks.values {
            titleTask.cancel()
        }
        activeSummaryTokens.removeAll()
        for summaryTask in activeSummaryTasks.values {
            summaryTask.cancel()
        }
        activeSummaryTasks.removeAll()
        activeFriendMemoryTokens.removeAll()
        for friendTask in activeFriendMemoryTasks.values {
            friendTask.cancel()
        }
        activeFriendMemoryTasks.removeAll()
        extractingFriendKeys.removeAll()
        endBackgroundTaskIfNeeded()
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    static func snapshotRevision(of message: ChatMessage) -> MessageRevision {
        MessageRevision(
            content: message.content,
            reasoningContent: message.reasoningContent,
            attachments: message.attachments,
            providerID: message.providerID,
            providerName: message.providerName,
            modelID: message.modelID,
            modelDisplayName: message.modelDisplayName,
            accentHex: message.accentHex,
            promptTokens: message.promptTokens,
            completionTokens: message.completionTokens,
            cachedTokens: message.cachedTokens,
            latencyMs: message.latencyMs,
            thinkingDurationMs: message.thinkingDurationMs,
            finishReason: message.finishReason,
            isPersonaSimulation: message.assistanceMetadata.isPersonaSimulation,
            bookReply: message.assistanceMetadata.bookReply,
            personaExcerpts: message.assistanceMetadata.personaExcerpts,
            privateSpeaker: message.assistanceMetadata.privateSpeaker,
            knowledgeEvidence: message.assistanceMetadata.knowledgeEvidence,
            claimChecks: message.assistanceMetadata.claimChecks,
            createdAt: Date()
        )
    }

    func prepareMemory(
        conversation: Conversation,
        omitMemory: Bool,
        selectedIDs: Set<UUID>? = nil,
        topic: String = "",
        context: ModelContext
    ) -> (systemPrompt: String, count: Int) {
        let base = conversation.systemPrompt
        guard conversation.assistanceSettings.usePersonalMemory, !omitMemory else {
            return (base, 0)
        }
        let scope = conversation.assistanceSettings.scopedMemoryIDs
        let allowed = selectedIDs.map { selection in scope.map(selection.intersection) ?? selection } ?? scope
        guard let prompt = try? PersonalMemory.prompt(in: context, allowedIDs: allowed, topic: topic), prompt.count > 0 else {
            return (base, 0)
        }
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let combined = trimmedBase.isEmpty ? prompt.text : (trimmedBase + "\n\n" + prompt.text)
        return (combined, prompt.count)
    }

    static func isAlive(_ model: some PersistentModel) -> Bool {
        model.modelContext != nil && !model.isDeleted
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000) + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    static let mediaTurnsToKeep = 2

    nonisolated static func promptContent(_ content: String, quotedExcerpt: String?, separator: String = "\n\n") -> String {
        guard let quote = quotedExcerpt, !quote.isEmpty else { return content }
        let quotedBlock = "> " + quote.replacingOccurrences(of: "\n", with: "\n> ")
        return content.isEmpty ? quotedBlock : quotedBlock + separator + content
    }

    func eligiblePromptContext(_ messages: [ChatMessage]) -> [ChatMessage] {
        let afterDivider: ArraySlice<ChatMessage>
        if let lastDividerIdx = messages.lastIndex(where: { $0.assistanceMetadata.isContextDivider }) {
            afterDivider = messages[messages.index(after: lastDividerIdx)...]
        } else {
            afterDivider = messages[...]
        }

        var collapsed: [ChatMessage] = []
        var processedGroups = Set<UUID>()
        let groups = Dictionary(grouping: afterDivider.filter { $0.comparisonGroupID != nil }, by: \.comparisonGroupID)
        let synthesisSources = Dictionary(grouping: messages.filter { $0.comparisonGroupID != nil }, by: \.comparisonGroupID)

        for msg in afterDivider {
            if msg.role == .system || msg.assistanceMetadata.isExcludedFromContext {
                continue
            }
            if let gid = msg.comparisonGroupID {
                guard !processedGroups.contains(gid) else { continue }
                processedGroups.insert(gid)
                let candidates = (groups[gid] ?? []).filter { candidate in
                    guard candidate.role != .system,
                          !candidate.assistanceMetadata.isExcludedFromContext,
                          (!candidate.content.isEmpty || !candidate.attachments.isEmpty) else { return false }
                    if candidate.isSynthesis {
                        return ArenaSynthesis.isCurrent(candidate, in: synthesisSources[gid] ?? [])
                    }
                    return true
                }
                if let winner = candidates.first(where: \.isSelectedInGroup) ?? candidates.first {
                    collapsed.append(winner)
                }
            } else {
                if msg.role == .assistant && msg.content.isEmpty && msg.attachments.isEmpty {
                    continue
                }
                collapsed.append(msg)
            }
        }
        return collapsed
    }

    func buildPromptHistory(messages: [ChatMessage], limit: Int, conversation: Conversation? = nil) -> [LLMPromptMessage] {
        let collapsed = eligiblePromptContext(messages)
        let sliced = PromptHistoryWindow.messages(collapsed, limit: limit, conversation: conversation,
                                                 dividerID: messages.last(where: { $0.assistanceMetadata.isContextDivider })?.id)

        var attachmentWindow = PromptHistoryAttachments(contextLimit: limit)
        var history: [LLMPromptMessage] = []
        for msg in sliced.reversed() {
            let attachments = attachmentWindow.attachments(for: msg)
            let effectiveContent = Self.promptContent(msg.content, quotedExcerpt: msg.role == .user ? msg.assistanceMetadata.quotedExcerpt : nil)
            history.append(LLMPromptMessage(role: msg.role, content: effectiveContent, attachments: attachments))
        }
        return history.reversed()
    }

    static func textOnlyVersion(of attachment: MessageAttachment) -> MessageAttachment {
        var copy = attachment
        copy.dataBase64 = nil
        if attachment.kind == .image {
            copy.kind = .document
            copy.extractedText = nil
        }
        return copy
    }

    static func makeConversationTitle(from text: String, attachments: [MessageAttachment]) -> String {
        let oneLine = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !oneLine.isEmpty {
            return oneLine.count > 22 ? String(oneLine.prefix(22)) + "…" : oneLine
        }
        if let first = attachments.first {
            return first.kind == .image ? String(localized: "识图：\(first.fileName)") : String(localized: "文档：\(first.fileName)")
        }
        return Conversation.defaultTitle
    }
}

/// Used newest-first, after branch selection, exclusions and the history limit have been applied.
@MainActor
struct PromptHistoryAttachments {
    let contextLimit: Int
    private var laterUserMessages = 0
    private var mediaTurnsKept = 0

    init(contextLimit: Int) {
        self.contextLimit = contextLimit
    }

    mutating func attachments(for message: ChatMessage) -> [MessageAttachment] {
        var attachments = message.attachments
        if attachments.contains(where: { $0.dataBase64 != nil }) {
            let limit = AppPreferences.shared.mediaMessageLimit
            let keepOriginal = limit == 0 ? (message.role == .user && laterUserMessages == 0) : mediaTurnsKept < limit
            if keepOriginal {
                mediaTurnsKept += 1
            } else {
                attachments = attachments.map(ChatEngine.textOnlyVersion)
            }
        }

        guard message.role == .user else { return attachments }
        defer { laterUserMessages += 1 }
        guard AppPreferences.shared.excerptHistoricalDocuments, contextLimit > 0, laterUserMessages >= 2 else { return attachments }
        return attachments.map { attachment in
            guard attachment.kind == .document, let text = attachment.extractedText,
                  text.utf8.count > 8_000, text.count > 8_000 else { return attachment }
            var excerpt = attachment
            excerpt.extractedText = text.prefix(3_000) + "\n\n[… historical attachment excerpt; middle omitted …]\n\n" + text.suffix(1_000)
            return excerpt
        }
    }
}
