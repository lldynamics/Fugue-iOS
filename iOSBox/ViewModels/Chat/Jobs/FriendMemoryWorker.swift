import Foundation
import FugueCore
import SwiftData

/// Stateless worker filtering friend-scoped dialogue and extracting persistent friend memories.
@MainActor
enum FriendMemoryWorker {
    /// Relevant messages in the active branch involving the user and this specific friend.
    static func relevantMessages(
        subject: FriendMemorySubject,
        in conversation: Conversation
    ) -> [ChatMessage] {
        let active = ConversationTree.activeMessages(in: conversation)
        let memberIDs = Set(conversation.groupMembers.filter {
            FriendMemoryStore.SubjectMatch.matches(member: $0, subject: subject)
        }.map(\.id))
        let needsPersona = conversation.activeBookFriend == nil && conversation.assistanceSettings.privatePersona != nil
        var question: ChatMessage?
        var result: [ChatMessage] = []
        var includedQuestion = false
        for message in PromptAssembler.eligiblePromptContext(active) {
            let meta = message.assistanceMetadata
            if message.role == .user {
                question = message
                includedQuestion = false
                continue
            }
            guard let question, !question.assistanceMetadata.omittedMemory, message.role == .assistant,
                  !meta.omittedMemory, !message.isStreaming, message.errorMessage?.isEmpty != false,
                  !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if conversation.isGroupMode {
                if let id = meta.groupMemberID {
                    guard memberIDs.contains(id) else { continue }
                } else {
                    guard let name = meta.groupMemberName,
                          FriendMemorySubject.normalizeCharacterName(name) == FriendMemorySubject.normalizeCharacterName(subject.characterName) else {
                        continue
                    }
                }
            } else if needsPersona && !meta.isPersonaSimulation {
                continue
            }
            if !includedQuestion { result.append(question); includedQuestion = true }
            result.append(message)
        }
        return result
    }

    static func performExtraction(
        for subject: FriendMemorySubject,
        in conversation: Conversation,
        relevantMessages: [ChatMessage],
        lastMessageID: UUID,
        force: Bool,
        providers: [ProviderConfig],
        context: ModelContext?,
        store: FriendMemoryStore,
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>,
        automaticRecipient: AutomaticAIRecipientPlan.Entry? = nil
    ) async throws -> Bool {
        guard ChatExecutionUtilities.isAlive(conversation) else { return false }
        let useOnDevice = OnDeviceAssistantService.shouldUseForUtilityTasks
        let cloudCandidate: (target: ResolvedModelTarget, provider: ProviderConfig)? = {
            guard let resolvedTarget = SendTargetPlanner.resolveFriendTarget(for: subject, in: conversation, providers: providers),
                  let provider = providers.first(where: { $0.id == resolvedTarget.providerID && $0.isEnabled && !$0.isDeleted }) else {
                return nil
            }
            let isLocalHost = NetworkLocation.isLocalOrPrivate(baseURL: provider.baseURL)
            guard force || automaticRecipient?.authorizes(resolvedTarget, provider: provider) == true else { return nil }
            guard provider.hasAuthentication || isLocalHost else { return nil }
            return (resolvedTarget, provider)
        }()
        if !useOnDevice && cloudCandidate == nil {
            if force {
                if let resolvedTarget = SendTargetPlanner.resolveFriendTarget(for: subject, in: conversation, providers: providers),
                   let provider = providers.first(where: { $0.id == resolvedTarget.providerID && $0.isEnabled && !$0.isDeleted }) {
                    throw LLMError.missingAPIKey(provider.name)
                }
                throw LLMError.unavailableModel
            }
            return false
        }

        try store.requireReadable()
        let originalRecord = store.records[subject.friendKey]
        let rec = store.record(for: subject)
        if !rec.isEnabled || (!force && (!rec.autoExtractEnabled || AppPreferences.shared.friendMemoryInterval == 0)) {
            return false
        }

        let windowMessages: [ChatMessage] = {
            if !force,
               let cp = rec.conversationCheckpoints[conversation.id],
               let prevIdx = relevantMessages.firstIndex(where: { $0.id == cp.lastProcessedMessageID }),
               prevIdx + 1 < relevantMessages.count {
                let start = max(0, prevIdx - 1)
                return Array(relevantMessages[start...].suffix(14))
            }
            return Array(relevantMessages.suffix(14))
        }()
        guard !windowMessages.isEmpty else { return false }

        let preferEnglish = GroupDiscussionCoordinator.prefersEnglishPrompts(in: windowMessages)
        let currentSummary = store.visibleSummary(for: subject) ?? ""
        let existingItems = store.visibleEntries(for: subject, includeDisabled: false).map(\.content)

        let transcript = windowMessages.map { msg -> String in
            let speaker = msg.role == .user ? "User" : subject.characterName
            let snippet = String(msg.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
            return "\(speaker): \(snippet)"
        }.joined(separator: "\n\n")

        let spoilerRule: String = {
            guard subject.kind == .bookFriend else { return "" }
            if let ch = subject.currentThroughChapter, (0..<BookManuscript.maximumChapters).contains(ch) {
                return preferEnglish
                    ? "\n- Spoiler boundary: the user has read up to chapter index \(ch + 1). Never infer or mention plot events beyond what appears in the dialogue above."
                    : "\n- 防剧透边界：用户当前仅读到第 \(ch + 1) 节，切勿推测或写入对话中未出现的后续情节。"
            }
            return ""
        }()

        let systemPrompt: String
        if preferEnglish {
            systemPrompt = """
            You maintain persistent relationship memory for "\(subject.characterName)" with the user.
            Update the shared memory incrementally from the recent dialogue and output ONLY valid JSON matching:
            {"relationship_summary":"1-2 sentences on rapport, ongoing topics, and where you left off","upsert_memories":["concise durable shared memory, user situation/preference, or promise (max 5 new items)"],"obsolete_memories":["exact existing memory text superseded by newer facts"]}
            Rules:
            - Keep existing memories in mind so you do NOT output duplicates; return [] for upsert_memories if nothing new is worth remembering long-term.
            - Write each item from "\(subject.characterName)"'s perspective of knowing the user (under 120 chars each).\(spoilerRule)
            - Output raw JSON only, no markdown fences.
            """
        } else {
            systemPrompt = """
            你负责维护好友「\(subject.characterName)」对用户的专属持续记忆。
            请结合已有记忆与最新对话增量提炼，并**仅输出合法 JSON**（不要代码块包裹），格式严格如下：
            {"relationship_summary":"1～2 句话概括你们的熟悉关系、共同关注点与上次聊到的脉络","upsert_memories":["值得长期记住的共同话题、用户近况偏好或约定（单次最多新增 5 条，每条不超过 80 字）"],"obsolete_memories":["已被新近况取代的旧记忆原文（无则留空数组）"]}
            规则：
            - 参考下方已有记忆避免重复输出相同内容；若本段寒暄无新增长期信息，`upsert_memories` 返回 `[]`。\(spoilerRule)
            - 只输出纯 JSON 对象。
            """
        }

        let existingJSON = (try? String(decoding: JSONEncoder().encode(existingItems), as: UTF8.self)) ?? "[]"
        let userPayload = """
        Existing relationship_summary: \(currentSummary.isEmpty ? "(none)" : currentSummary)
        Existing memories: \(existingJSON)

        Recent dialogue:
        \(transcript)
        """

        let convID = conversation.id
        let relevantSnapshot = RollingContextSummaryStore.prefixDigest(for: relevantMessages)

        if useOnDevice {
            do {
                try Task.checkCancellation()
                guard ChatExecutionUtilities.isAlive(conversation),
                      store.records[subject.friendKey] == originalRecord,
                      RollingContextSummaryStore.prefixDigest(for: Self.relevantMessages(subject: subject, in: conversation)) == relevantSnapshot else {
                    return false
                }
                let raw = try await OnDeviceAssistantService.extractFriendMemory(
                    systemPrompt: systemPrompt,
                    userPayload: userPayload
                )
                try Task.checkCancellation()
                guard ChatExecutionUtilities.isAlive(conversation),
                      store.records[subject.friendKey] == originalRecord,
                      RollingContextSummaryStore.prefixDigest(for: Self.relevantMessages(subject: subject, in: conversation)) == relevantSnapshot else {
                    return false
                }
                if let payload = FriendMemoryStore.parseExtractionPayload(from: raw) {
                    let checkpoint = FriendConversationCheckpoint(
                        lastProcessedMessageID: lastMessageID,
                        processedRelevantCount: relevantMessages.count,
                        updatedAt: Date()
                    )
                    let changed = store.applyExtraction(
                        payload,
                        for: subject,
                        conversationID: convID,
                        checkpoint: checkpoint
                    )
                    if !changed {
                        store.updateCheckpoint(checkpoint, conversationID: convID, for: subject)
                    }
                    return changed
                }
            } catch {
                if ChatExecutionUtilities.isCancellation(error) {
                    if force { throw error }
                    return false
                }
                if cloudCandidate == nil {
                    if force { throw error }
                    return false
                }
            }
        }

        guard let cloud = cloudCandidate else {
            if force { throw LLMError.unavailableModel }
            return false
        }
        let resolvedTarget = cloud.target
        let provider = cloud.provider

        let ledgerContext = context ?? conversation.modelContext
        let spec = provider.enabledModels.first { $0.id == resolvedTarget.modelID }
        let effectiveReasoning = (spec?.supportsReasoning == true) || ModelSpec.inferReasoningSupport(modelID: resolvedTarget.modelID)

        var request = LLMChatRequest(
            providerName: provider.name,
            protocolType: provider.protocolType,
            baseURL: provider.baseURL,
            apiKey: provider.apiKey,
            apiKeys: provider.extraAPIKeys,
            customHeaders: provider.resolvedCustomHeaders,
            modelID: resolvedTarget.modelID,
            supportsReasoning: effectiveReasoning,
            systemPrompt: systemPrompt,
            messages: [LLMPromptMessage(role: .user, content: userPayload)],
            temperature: effectiveReasoning ? nil : 0.2,
            topP: 1.0,
            maxOutputTokens: effectiveReasoning ? 2048 : 600,
            enableThinking: false,
            thinkingBudgetTokens: 1024,
            enablePromptCaching: false,
            idleTimeoutSeconds: provider.customIdleTimeout
        )

        let validateRecipient = provider.transmissionCheck(for: resolvedTarget.modelID)
        request.validateBeforeSending = { [weak conversation] in
            try validateRecipient()
            guard let conversation, ChatExecutionUtilities.isAlive(conversation) else { throw AppCompliance.RequestChanged() }
            if !force {
                let current = store.record(for: subject)
                guard current.isEnabled, current.autoExtractEnabled, AppPreferences.shared.friendMemoryInterval > 0,
                      let currentTarget = SendTargetPlanner.resolveFriendTarget(for: subject, in: conversation, providers: providers),
                      automaticRecipient?.authorizes(currentTarget, provider: provider) == true else {
                    throw AppCompliance.RequestChanged()
                }
            }
            guard store.records[subject.friendKey] == originalRecord,
                  RollingContextSummaryStore.prefixDigest(for: Self.relevantMessages(subject: subject, in: conversation)) == relevantSnapshot else {
                throw AppCompliance.RequestChanged()
            }
        }
        var record: RequestRecord?
        var started = ContinuousClock.now
        var collected = ""
        var abnormalFinish = false

        defer {
            if let ledgerContext, ledgerContext.hasChanges {
                try? ledgerContext.save()
            }
        }

        do {
            try Task.checkCancellation()
            try request.validateBeforeSending?()
            if let ledgerContext {
                let created = RequestRecord(
                    target: resolvedTarget,
                    spec: spec,
                    conversationID: convID,
                    messageID: lastMessageID,
                    kind: .friendMemoryExtraction
                )
                ledgerContext.insert(created)
                do {
                    try ledgerContext.save()
                    record = created
                } catch {
                    ledgerContext.delete(created)
                }
            }
            started = ContinuousClock.now
            for try await event in stream(request) {
                try Task.checkCancellation()
                let elapsed = ChatExecutionUtilities.milliseconds(started.duration(to: .now))
                record?.observe(event, elapsedMs: elapsed)
                switch event {
                case .retrying(let status):
                    if let ledgerContext, let current = record {
                        record = current.startRetry(
                            after: status,
                            elapsedMs: elapsed,
                            target: resolvedTarget,
                            spec: spec,
                            in: ledgerContext
                        )
                        try? ledgerContext.save()
                    }
                    started = .now
                    collected = ""
                    abnormalFinish = false
                case .contentDelta(let delta):
                    guard collected.utf8.count + delta.utf8.count <= 65_536 else {
                        throw LLMError.interruptedStream
                    }
                    collected += delta
                case .finished:
                    abnormalFinish = true
                case .toolCall:
                    throw LLMError.unavailableTool
                default:
                    break
                }
            }
            try Task.checkCancellation()
            try request.validateBeforeSending?()
        } catch {
            if let record {
                if case LLMError.httpError(let status, _) = error {
                    record.httpStatus = status
                }
                record.finish(
                    ChatExecutionUtilities.isCancellation(error) ? .cancelled : .failed,
                    elapsedMs: ChatExecutionUtilities.milliseconds(started.duration(to: .now))
                )
            }
            if force { throw error }
            return false
        }

        let cleaned = collected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !abnormalFinish, let payload = FriendMemoryStore.parseExtractionPayload(from: cleaned) else {
            record?.finish(abnormalFinish ? .incomplete : .failed, elapsedMs: ChatExecutionUtilities.milliseconds(started.duration(to: .now)))
            return false
        }
        record?.finish(.succeeded, elapsedMs: ChatExecutionUtilities.milliseconds(started.duration(to: .now)))

        guard (try? request.validateBeforeSending?()) != nil else { return false }
        let checkpoint = FriendConversationCheckpoint(
            lastProcessedMessageID: lastMessageID,
            processedRelevantCount: relevantMessages.count,
            updatedAt: Date()
        )
        let changed = store.applyExtraction(
            payload,
            for: subject,
            conversationID: convID,
            checkpoint: checkpoint
        )
        if !changed {
            store.updateCheckpoint(checkpoint, conversationID: convID, for: subject)
        }
        return changed
    }
}

extension FriendMemoryStore {
    enum SubjectMatch {
        static func matches(member: GroupMember, subject: FriendMemorySubject) -> Bool {
            guard let memberSubject = FriendMemorySubject.from(member: member) else { return false }
            return memberSubject.friendKey == subject.friendKey
        }
    }
}
