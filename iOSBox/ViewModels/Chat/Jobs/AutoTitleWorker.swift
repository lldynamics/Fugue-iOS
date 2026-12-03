import Foundation
import FugueCore
import SwiftData

struct AutoTitleApproval {
    let previousTitle: String
    let target: ResolvedModelTarget?
    let validate: (@MainActor @Sendable () throws -> Void)?
    var recipient: AutomaticAIRecipientPlan.Entry?
    var usesOnDevice: Bool = false
    var allowCloudFallback: Bool = true
}

/// Stateless worker for generating and atomically committing smart conversation titles.
@MainActor
enum AutoTitleWorker {
    static func approval(for conversation: Conversation, providers: [ProviderConfig]) -> AutoTitleApproval? {
        guard conversation.assistanceSettings.autoGenerateTitle else { return nil }
        let cloudTarget = SendTargetPlanner.titleTarget(in: conversation, providers: providers)
        let cloudProvider = cloudTarget.flatMap { target in providers.first(where: { $0.id == target.providerID }) }
        let cloudValidate = cloudTarget.flatMap { target in cloudProvider?.transmissionCheck(for: target.modelID) }
        if OnDeviceAssistantService.shouldUseForUtilityTasks {
            return AutoTitleApproval(
                previousTitle: conversation.title,
                target: cloudTarget,
                validate: cloudValidate,
                usesOnDevice: true,
                allowCloudFallback: cloudTarget != nil && cloudProvider != nil
            )
        }
        guard let target = cloudTarget, let validate = cloudValidate else { return nil }
        return AutoTitleApproval(previousTitle: conversation.title, target: target, validate: validate)
    }

    static func approvedAutoTitle(
        for conversation: Conversation,
        providers: [ProviderConfig],
        answerTargets: [ResolvedModelTarget],
        plan: AutomaticAIRecipientPlan?
    ) -> AutoTitleApproval? {
        guard var approval = approval(for: conversation, providers: providers) else { return nil }
        let answerProviders = Set(answerTargets.filter { target in
            providers.contains { $0.id == target.providerID && $0.isReadyForChat && $0.enabledModels.contains { $0.id == target.modelID } }
        }.map(\.providerID))
        if approval.usesOnDevice {
            if let target = approval.target,
               let provider = providers.first(where: { $0.id == target.providerID }) {
                if answerProviders == [provider.id] {
                    approval.allowCloudFallback = true
                } else if let entry = plan?.recipient(for: .automaticTitle, in: conversation.id),
                          entry.requiresConsent,
                          entry.authorizes(target, provider: provider) {
                    approval.recipient = entry
                    approval.allowCloudFallback = true
                } else {
                    approval.allowCloudFallback = false
                }
            } else {
                approval.allowCloudFallback = false
            }
            return approval
        }
        guard let target = approval.target,
              let provider = providers.first(where: { $0.id == target.providerID }) else { return nil }
        if answerProviders == [provider.id] { return approval }
        guard let entry = plan?.recipient(for: .automaticTitle, in: conversation.id), entry.requiresConsent,
              entry.authorizes(target, provider: provider) else { return nil }
        approval.recipient = entry
        return approval
    }

    @discardableResult
    static func generateSmartTitle(
        for conversation: Conversation,
        providers: [ProviderConfig],
        context: ModelContext,
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>,
        expectedUnchangedTitle: String? = nil,
        automaticApproval: AutoTitleApproval? = nil
    ) async -> String? {
        guard ChatExecutionUtilities.isAlive(conversation), !Task.isCancelled,
              expectedUnchangedTitle == nil || expectedUnchangedTitle == conversation.title else { return nil }
        let visible = PromptAssembler.eligiblePromptContext(ConversationTree.activeMessages(in: conversation))
            .filter { !$0.content.isEmpty }
        guard let firstUser = visible.first(where: { $0.role == .user }),
              let firstAssistant = visible.first(where: { $0.role == .assistant }) else {
            return nil
        }

        let userExcerpt = String(firstUser.content.prefix(400))
        let assistantExcerpt = String(firstAssistant.content.prefix(500))

        func commitGeneratedTitle(_ bounded: String) -> String? {
            guard ChatExecutionUtilities.isAlive(conversation) else { return nil }
            if let expectedUnchangedTitle, conversation.title != expectedUnchangedTitle {
                return nil
            }
            let current = PromptAssembler.eligiblePromptContext(ConversationTree.activeMessages(in: conversation))
                .filter { !$0.content.isEmpty }
            guard current.first(where: { $0.role == .user })?.id == firstUser.id,
                  current.first(where: { $0.role == .assistant })?.id == firstAssistant.id,
                  String(firstUser.content.prefix(400)) == userExcerpt,
                  String(firstAssistant.content.prefix(500)) == assistantExcerpt else {
                return nil
            }
            let previousTitle = conversation.title
            let previousEdits = conversation.backupState.organizationEdits
            conversation.rename(to: bounded)
            do { try context.save() } catch {
                conversation.title = previousTitle
                conversation.backupState.organizationEdits = previousEdits
                return nil
            }
            SpotlightIndexService.shared.indexConversation(conversation)
            SearchIndexer.shared.markMessagesChanged([], conversationID: conversation.id, in: context.container)
            return bounded
        }

        if OnDeviceAssistantService.shouldUseForUtilityTasks,
           automaticApproval == nil || automaticApproval?.usesOnDevice == true {
            do {
                if let automaticApproval {
                    guard conversation.assistanceSettings.autoGenerateTitle,
                          expectedUnchangedTitle == nil || conversation.title == expectedUnchangedTitle else { return nil }
                    _ = automaticApproval
                }
                let localTitle = try await OnDeviceAssistantService.generateTitle(
                    userExcerpt: userExcerpt,
                    assistantExcerpt: assistantExcerpt
                )
                try Task.checkCancellation()
                if let saved = commitGeneratedTitle(localTitle) {
                    return saved
                }
                return nil
            } catch {
                if ChatExecutionUtilities.isCancellation(error) { return nil }
                if automaticApproval?.allowCloudFallback == false { return nil }
            }
        }

        let target = SendTargetPlanner.titleTarget(in: conversation, providers: providers)
        guard let target,
              let provider = providers.first(where: { $0.id == target.providerID && $0.isEnabled }) else {
            return nil
        }
        if let automaticApproval {
            guard automaticApproval.allowCloudFallback,
                  conversation.assistanceSettings.autoGenerateTitle, automaticApproval.target == target,
                  (try? automaticApproval.validate?()) != nil else { return nil }
            if let recipient = automaticApproval.recipient, !recipient.authorizes(target, provider: provider) { return nil }
        }
        let apiKey = provider.apiKey
        let extraKeys = provider.extraAPIKeys
        let isLocalHost = NetworkLocation.isLocalOrPrivate(baseURL: provider.baseURL)
        guard provider.hasAuthentication || isLocalHost else { return nil }

        let spec = provider.enabledModels.first { $0.id == target.modelID }
        let effectiveReasoning = (spec?.supportsReasoning == true) || ModelSpec.inferReasoningSupport(modelID: target.modelID)
        var request = LLMChatRequest(
            providerName: provider.name,
            protocolType: provider.protocolType,
            baseURL: provider.baseURL,
            apiKey: apiKey,
            apiKeys: extraKeys,
            customHeaders: provider.resolvedCustomHeaders,
            modelID: target.modelID,
            supportsReasoning: effectiveReasoning,
            systemPrompt: "Summarize the conversation topic into a concise plain-text title (max 14 characters in Chinese or 6 words in English). Output only the title without quotes or trailing punctuation.",
            messages: [
                LLMPromptMessage(role: .user, content: "User: \(userExcerpt)\n\nAssistant: \(assistantExcerpt)")
            ],
            temperature: effectiveReasoning ? nil : 0.2,
            topP: 1.0,
            maxOutputTokens: effectiveReasoning ? 1024 : 48,
            enableThinking: false,
            thinkingBudgetTokens: 1024,
            enablePromptCaching: false,
            idleTimeoutSeconds: provider.customIdleTimeout
        )

        let validateRecipient = provider.transmissionCheck(for: target.modelID)
        request.validateBeforeSending = { [weak conversation, weak provider] in
            try validateRecipient()
            guard let conversation, ChatExecutionUtilities.isAlive(conversation) else { throw AppCompliance.RequestChanged() }
            if let automaticApproval {
                try automaticApproval.validate?()
                guard automaticApproval.allowCloudFallback,
                      conversation.assistanceSettings.autoGenerateTitle,
                      SendTargetPlanner.titleTarget(in: conversation, providers: providers) == automaticApproval.target else {
                    throw AppCompliance.RequestChanged()
                }
                if let entry = automaticApproval.recipient {
                    guard let provider, entry.authorizes(target, provider: provider) else { throw AppCompliance.RequestChanged() }
                }
            }
            let current = PromptAssembler.eligiblePromptContext(ConversationTree.activeMessages(in: conversation))
                .filter { !$0.content.isEmpty }
            guard current.first(where: { $0.role == .user })?.id == firstUser.id,
                  current.first(where: { $0.role == .assistant })?.id == firstAssistant.id,
                  String(firstUser.content.prefix(400)) == userExcerpt,
                  String(firstAssistant.content.prefix(500)) == assistantExcerpt else {
                throw AppCompliance.RequestChanged()
            }
        }
        var record = RequestRecord(
            target: target,
            spec: spec,
            conversationID: conversation.id,
            messageID: firstUser.id,
            kind: .titleGeneration
        )
        context.insert(record)
        do { try context.save() } catch { context.delete(record); return nil }
        var started = ContinuousClock.now
        var rawTitle = ""
        var abnormalFinish = false
        defer { if context.hasChanges { try? context.save() } }
        do {
            try Task.checkCancellation()
            try request.validateBeforeSending?()
            for try await event in stream(request) {
                try Task.checkCancellation()
                let elapsed = ChatExecutionUtilities.milliseconds(started.duration(to: .now))
                record.observe(event, elapsedMs: elapsed)
                switch event {
                case .retrying(let status):
                    record = record.startRetry(after: status, elapsedMs: elapsed, target: target, spec: spec, in: context)
                    started = .now
                    rawTitle = ""
                    abnormalFinish = false
                    try context.save()
                case .contentDelta(let delta):
                    rawTitle.append(delta)
                case .finished:
                    abnormalFinish = true
                case .toolCall:
                    throw LLMError.unavailableTool
                default:
                    break
                }
            }
            try Task.checkCancellation()
        } catch {
            if case LLMError.httpError(let status, _) = error { record.httpStatus = status }
            record.finish(
                ChatExecutionUtilities.isCancellation(error) ? .cancelled : .failed,
                elapsedMs: ChatExecutionUtilities.milliseconds(started.duration(to: .now))
            )
            return nil
        }

        let cleaned = rawTitle
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'「」《》。.!")))
        let status: RequestStatus = abnormalFinish ? .incomplete : (cleaned.isEmpty ? .failed : .succeeded)
        record.finish(status, elapsedMs: ChatExecutionUtilities.milliseconds(started.duration(to: .now)))
        guard status == .succeeded, ChatExecutionUtilities.isAlive(conversation) else { return nil }
        if let expectedUnchangedTitle, conversation.title != expectedUnchangedTitle {
            return nil
        }
        let bounded = String(cleaned.prefix(32))
        return commitGeneratedTitle(bounded)
    }
}
