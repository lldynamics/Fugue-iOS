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
        var searchQuery: String? = nil
        var mcpToolTitle: String? = nil
        var mcpToolDetail: String? = nil
        var mcpServerID: UUID? = nil
        let continuation: CheckedContinuation<WebpageApprovalDecision, Never>
        var host: String { url.host ?? url.absoluteString }
    }

    struct ActiveGeneration {
        let token: UUID
        let task: Task<Void, Never>
        let context: ModelContext
    }

    static func restrictedFriend(_ friend: BookFriend, in chat: Conversation) -> BookFriend {
        var restricted = friend
        if let limit = chat.readingChapterLimits[friend.bookID] {
            restricted.throughChapter = min(friend.throughChapter ?? limit, limit)
        }
        return restricted
    }

    static func replyMetadata(for assistant: ChatMessage, prior: [ChatMessage]) -> AssistanceMetadata {
        var meta = assistant.assistanceMetadata
        if let user = prior.last(where: { $0.role == .user }) {
            let scope = user.assistanceMetadata
            meta.omittedMemory = meta.omittedMemory || scope.omittedMemory
            if let selected = scope.selectedMemoryIDs {
                meta.selectedMemoryIDs = meta.selectedMemoryIDs?.intersection(selected) ?? selected
            }
        } else {
            meta.omittedMemory = true
        }
        return meta
    }

    struct BookTurn {
        let friend: BookFriend
        let question: String
        var memberID: UUID? = nil

        @MainActor func matches(_ chat: Conversation, target: ResolvedModelTarget?) -> Bool {
            guard let memberID else { return chat.activeBookFriend == friend }
            guard chat.isGroupMode, let member = chat.activeGroupMembers.first(where: { $0.id == memberID }) else { return false }
            return member.bookFriend.map { ChatEngine.restrictedFriend($0, in: chat) } == friend && member.target.id == target?.id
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
        var approvedKnowledgeIDs: Set<UUID>?
        var knowledgeChapterLimits: [UUID: Int]?
        var userProvidedURLs: Set<String> = []
        var approvedRecipientChecks: [String: @MainActor @Sendable () throws -> Void]?
        var validateReviewedHistory: (@MainActor @Sendable () throws -> Void)?
    }

    @ObservationIgnored var activeGenerations: [UUID: ActiveGeneration] = [:]
    @ObservationIgnored var activeTitleTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var activeTitleTokens: [UUID: UUID] = [:]
    @ObservationIgnored var activeSummaryTasks: [UUID: Task<Void, Never>] = [:]
    final class SummaryJob {
        var queued: ((_ drainThrough: UUID?) -> Void)?
    }
    @ObservationIgnored var activeSummaryJobs: [UUID: SummaryJob] = [:]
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
    @ObservationIgnored var approvedMCPServersByConversation: [UUID: [UUID: URL]] = [:]
    @ObservationIgnored let sessionStore: ConversationSessionStore
    @ObservationIgnored let toolCoordinator = ToolExecutionCoordinator()
    @ObservationIgnored let jobScheduler: PostTurnJobScheduler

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
        webpageApprovalHandler: (@MainActor (URL, UUID) async -> WebpageApprovalDecision)? = nil,
        sessionStore: ConversationSessionStore = .shared
    ) {
        self.persistNewTurn = persistNewTurn
        self.search = search
        self.hasCustomSearchHandler = hasCustomSearchHandler
        self.stream = stream
        self.webpageReader = webpageReader
        self.customWebpageApprovalHandler = webpageApprovalHandler
        self.sessionStore = sessionStore
        self.jobScheduler = PostTurnJobScheduler(sessionStore: sessionStore)
    }

    nonisolated private static func defaultSearch(_ query: String) async throws -> SearchEvidence {
        try AppCompliance.requireConsent()
        return try await WebSearchClient.search(query: query)
    }

    func isGenerating(in conversationID: UUID) -> Bool {
        sessionStore.existingSession(for: conversationID)?.isGenerating ?? activeConversationIDs.contains(conversationID)
    }

    func activeGroupSpeaker(in conversationID: UUID) -> String? {
        sessionStore.existingSession(for: conversationID)?.activeGroupSpeaker ?? activeGroupSpeakers[conversationID]
    }

    func stopGeneration(for conversationID: UUID) {
        cancelWebpageApprovals(in: conversationID)
        activeGenerations[conversationID]?.task.cancel()
        activeTitleTasks[conversationID]?.cancel()
        activeSummaryJobs.removeValue(forKey: conversationID)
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
        // Capture this generation's work before yielding. A resend can register new tasks once it unwinds.
        let prefix = "\(conversationID.uuidString):"
        let friendTasks = activeFriendMemoryTasks.compactMap { key, task in key.hasPrefix(prefix) ? task : nil }
        let tasks = [activeGenerations[conversationID]?.task, activeTitleTasks[conversationID],
                     activeSummaryTasks[conversationID]].compactMap { $0 } + friendTasks
        stopGeneration(for: conversationID)
        for task in tasks { await task.value }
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
            var seen = Set<String>()
            let arenaResolved = conversation.arenaTargets.compactMap { target -> ResolvedModelTarget? in
                guard seen.insert(target.id).inserted else { return nil }
                return AssistancePolicy.resolve(target, providers: providers)
            }
            guard arenaResolved.count >= 2 else { return nil }
            slotsTargets = arenaResolved.prefix(4).map { [$0] }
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
                MessagePresenceChange.recordDeletion(subtree.map(\.id), in: conversation)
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
                MessagePresenceChange.recordDeletion(sorted[index...].map(\.id), in: conversation)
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
        let titleSnapshotForAutoGen = approvedAutoTitle(for: conversation, providers: providers,
                                                        answerTargets: slotsTargets.flatMap { $0 }, plan: options.automaticAIPlan)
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
            conversation.recomputeSummary()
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
                context: context,
                automaticAIPlan: options.automaticAIPlan,
                approvedConnections: options.approvedGroupConnections
            )
            return .sent
        }

        let toolsToAttach: [LLMToolDefinition]
        if !isArena && kind == .answer && conversation.assistanceSettings.enableAgentTools {
            let omitKnowledge = options.omitKnowledge
            let hasSearchEngine = WebSearchClient.isConfigured
            let hasKB = !omitKnowledge && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty
            toolsToAttach = AgentToolRunner.definitions(
                hasTavilyKey: hasSearchEngine,
                hasKnowledgeBase: hasKB,
                mcpTools: MCPServerStore.shared.activeToolDefinitions()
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

        let incrementalAppend = original == nil && !shouldUseTree && !isArena && !conversation.isArenaMode
            && (priorBranchMessages.last?.createdAt ?? .distantPast) <= userMsg.createdAt
            && slots.count == 1
            && conversation.summarizeLinearAppend(user: userMsg, reply: slots[0].message, previousCount: priorBranchMessages.count)
        if !incrementalAppend { conversation.recomputeSummary() }
        guard saveNewTurn(in: context) else { return .saveFailed }
        sessionStore.existingSession(for: conversation.id)?.invalidateTimelineSnapshot()
        if incrementalAppend {
            SearchIndexer.shared.markMessagesChanged([userMsg.id, slots[0].message.id], conversationID: conversation.id, in: context.container)
        } else {
            SearchIndexer.shared.markConversationDirty(conversation.id, in: context.container)
        }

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
            expectedTitleForAutoGenerate: shouldAutoTitle ? titleSnapshotForAutoGen : nil,
            appendedReply: incrementalAppend ? slots[0].message : nil,
            automaticAIPlan: options.automaticAIPlan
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
}
