import Foundation
import FugueCore
import SwiftData
import FugueLLM

/// One authorized extraction from the user's own text, captured at send time.
@MainActor
struct PersonalMemoryExtraction {
    private let source: ChatMessage
    private let conversation: Conversation
    private let text: String
    private let generation: UInt64
    private let backend: Backend

    private enum Backend {
        case onDevice
        case provider(ResolvedModelTarget, ProviderConfig, AutomaticAIRecipientPlan.Entry, @MainActor @Sendable () throws -> Void)
    }

    init?(message: ChatMessage, conversation: Conversation, kind: RequestKind, answerTargets: [ResolvedModelTarget],
          providers: [ProviderConfig], plan: AutomaticAIRecipientPlan?) {
        let preferences = AppPreferences.shared
        guard conversation.assistanceSettings.project == nil, preferences.automaticPersonalMemory, kind == .answer, message.role == .user,
              !message.assistanceMetadata.omittedMemory, !message.content.isEmpty else { return nil }
        if OnDeviceAssistantService.shouldUseForUtilityTasks {
            backend = .onDevice
        } else {
            guard let target = SendTargetPlanner.personalMemoryTarget(answerTargets: answerTargets, providers: providers),
                  let provider = providers.first(where: { $0.id == target.providerID }),
                  let entry = plan?.recipient(for: .personalMemory, in: conversation.id),
                  entry.authorizes(target, provider: provider) else { return nil }
            let checkConnection = provider.transmissionCheck(for: target.modelID)
            backend = .provider(target, provider, entry, {
                try checkConnection()
                guard SendTargetPlanner.personalMemoryTarget(answerTargets: answerTargets, providers: providers)?.id == target.id
                else { throw AppCompliance.RequestChanged() }
            })
        }
        self.conversation = conversation
        self.source = message
        self.text = String(message.content.prefix(6_000))
        self.generation = preferences.personalMemoryGeneration
    }

    var conversationID: UUID { conversation.id }

    private func validate() throws {
        try Task.checkCancellation()
        guard conversation.assistanceSettings.project == nil, AppPreferences.shared.automaticPersonalMemory, AppPreferences.shared.personalMemoryGeneration == generation,
              ChatExecutionUtilities.isAlive(conversation), ChatExecutionUtilities.isAlive(source),
              !source.assistanceMetadata.omittedMemory, source.content.prefix(6_000) == text,
              PromptAssembler.eligiblePromptContext(ConversationTree.activeMessages(in: conversation)).contains(where: { $0.id == source.id })
        else { throw AppCompliance.RequestChanged() }
    }

    func run(in context: ModelContext,
             stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>) async throws {
        try validate()
        guard PersistenceController.canCommitUserData(in: context) else { return }
        let descriptor = FetchDescriptor<PersonalMemory>()
        let existing = try context.fetch(descriptor).map(\.content)
        guard existing.count < PersonalMemory.maximumCount else { return }

        let candidates: [String]
        switch backend {
        case .onDevice:
            guard OnDeviceAssistantService.shouldUseForUtilityTasks else { return }
            candidates = try await OnDeviceAssistantService.extractPersonalMemoryCandidates(from: text, existingMemories: existing)
        case let .provider(target, provider, entry, check):
            let spec = provider.enabledModels.first { $0.id == target.modelID }
            let reasoning = spec?.supportsReasoning == true || ModelSpec.inferReasoningSupport(modelID: target.modelID)
            var request = LLMChatRequest(providerName: provider.name, protocolType: provider.protocolType,
                baseURL: provider.baseURL, apiKey: provider.apiKey, apiKeys: provider.extraAPIKeys,
                customHeaders: provider.resolvedCustomHeaders, modelID: target.modelID, supportsReasoning: reasoning,
                systemPrompt: OnDeviceAssistantService.personalMemoryInstructions, messages: [.init(role: .user, content: text)],
                temperature: reasoning ? nil : 0.2, topP: 1, maxOutputTokens: reasoning ? 2048 : 512,
                enableThinking: false, thinkingBudgetTokens: 1024, idleTimeoutSeconds: provider.customIdleTimeout)
            request.chatGPTPlanToken = provider.planToken
            request.validateBeforeSending = {
                try validate()
                try check()
                guard !OnDeviceAssistantService.shouldUseForUtilityTasks, entry.authorizes(target, provider: provider)
                else { throw AppCompliance.RequestChanged() }
            }
            candidates = try await ChatExecutionUtilities.collectLedgeredStream(
                request: request, target: target, spec: spec, conversationID: conversation.id, messageID: source.id,
                kind: .personalMemoryExtraction, ledgerContext: ModelContext(context.container), requireLedgerPersistence: true,
                maxBytes: 16_384, revalidateAfterStream: true, stream: stream
            ) { OnDeviceAssistantService.personalMemoryCandidates(from: $0, excluding: existing) } ?? []
        }

        try validate()
        guard !candidates.isEmpty else { return }
        // Re-read after inference. Another chat, sync or a manual edit may have filled the remaining slots.
        let transaction = ModelContext(context.container)
        let current = try transaction.fetch(descriptor)
        let known = Set(current.map { $0.content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let additions = candidates.filter { !known.contains($0.lowercased()) }.prefix(max(0, PersonalMemory.maximumCount - current.count))
        guard !additions.isEmpty else { return }
        for fact in additions { transaction.insert(PersonalMemory(content: fact)) }
        try transaction.save()
        context.processPendingChanges()
        CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
    }
}
