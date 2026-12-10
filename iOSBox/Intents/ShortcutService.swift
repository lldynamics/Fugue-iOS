import Foundation
import SwiftData

@MainActor
enum ShortcutService {
    struct AppLockedError: LocalizedError, Equatable {
        var errorDescription: String? {
            String(localized: "「夜奔」已开启隐私锁，请先打开应用并完成解锁后再运行此快捷指令。")
        }
    }

    static func isAppLocked(
        preferences suppliedPreferences: AppPreferences? = nil,
        lockController suppliedLockController: AppLockController? = nil
    ) -> Bool {
        let preferences = suppliedPreferences ?? .shared
        let lockController = suppliedLockController ?? .shared
        return lockController.effectiveIsLocked(preferences: preferences)
    }

    static func requireUnlocked(
        preferences suppliedPreferences: AppPreferences? = nil,
        lockController suppliedLockController: AppLockController? = nil
    ) throws {
        if isAppLocked(preferences: suppliedPreferences, lockController: suppliedLockController) {
            throw AppLockedError()
        }
    }

    struct LockAuthorization: Equatable {
        let generation: UInt64
        let sharedEpoch: String?
    }

    static func lockAuthorization(
        preferences: AppPreferences? = nil,
        lockController: AppLockController? = nil
    ) throws -> LockAuthorization {
        let controller = lockController ?? .shared
        try requireUnlocked(preferences: preferences, lockController: controller)
        return LockAuthorization(generation: controller.lockGeneration, sharedEpoch: SystemEntryLocation.authorizationEpoch)
    }

    static func requireUnlocked(
        since authorization: LockAuthorization,
        preferences: AppPreferences? = nil,
        lockController: AppLockController? = nil
    ) throws {
        let controller = lockController ?? .shared
        try requireUnlocked(preferences: preferences, lockController: controller)
        guard authorization.generation == controller.lockGeneration,
              authorization.sharedEpoch == SystemEntryLocation.authorizationEpoch else { throw AppLockedError() }
    }

    static func completeForegroundHandoff(to conversationID: UUID) async throws {
        let lock = AppLockController.shared
        SystemEntryRouter.shared.setLocked(lock.evaluatePendingLockIfNeeded())
        if isAppLocked(lockController: lock) {
            if !lock.isAuthenticating {
                _ = await lock.authenticate()
            } else {
                while lock.isAuthenticating {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        SystemEntryRouter.shared.setLocked(lock.isLocked)
        try requireUnlocked(lockController: lock)
        if let routeURL = URL(string: "iosbox://conversation/\(conversationID.uuidString)") {
            _ = SystemEntryRouter.shared.route(routeURL)
        }
    }

    static func recipient(for modelID: String, context suppliedContext: ModelContext? = nil) throws -> String {
        try recipientSnapshot(for: modelID, context: suppliedContext).label
    }

    static func recipientSnapshot(for modelID: String, context suppliedContext: ModelContext? = nil) throws -> (label: String, identity: [String]) {
        let context = suppliedContext ?? AppRuntime.persistence.container.mainContext
        let providers = try context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))
        guard let target = ProviderConfig.readyTargets(in: providers).first(where: { $0.id == modelID }),
              let provider = providers.first(where: { $0.id == target.providerID }) else { throw SystemEntryError.noModel }
        return (AppCompliance.recipient(provider: provider.name, model: target.modelDisplayName, baseURL: provider.baseURL),
                [target.id, provider.credentialID.uuidString, provider.protocolRaw, provider.baseURL])
    }

    static func start(text: String, modelID: String, image: MessageAttachment? = nil,
                      context suppliedContext: ModelContext? = nil,
                      chat suppliedChat: ChatRuntime? = nil,
                      consentDefaults: UserDefaults = AppCompliance.consentDefaults,
                      preferences suppliedPreferences: AppPreferences? = nil,
                      lockController suppliedLockController: AppLockController? = nil) throws -> Conversation {
        try startConversation(
            modelID: modelID, image: image, options: GenerationOptions(),
            context: suppliedContext, chat: suppliedChat, consentDefaults: consentDefaults,
            preferences: suppliedPreferences, lockController: suppliedLockController,
            prepare: { _, _ in (Conversation(primaryTarget: nil), text) }
        )
    }

    static func resolveSkillModelID(
        preferredModelID: String?,
        requiresVision: Bool,
        context suppliedContext: ModelContext? = nil
    ) throws -> String {
        let context = suppliedContext ?? AppRuntime.persistence.container.mainContext
        let providers = try context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))
        let ready = ProviderConfig.readyTargets(in: providers)
        if let preferredModelID {
            guard let matched = ready.first(where: { $0.id == preferredModelID }) else { throw LLMError.unavailableModel }
            if requiresVision && !matched.supportsVision {
                throw LLMError.apiError(String(localized: "所选模型未启用识图能力，请选择支持图片的模型。"))
            }
            return matched.id
        }
        if let defaultID = AppPreferences.shared.defaultTargetID,
           let defaultTarget = ready.first(where: { $0.id == defaultID }),
           (!requiresVision || defaultTarget.supportsVision) {
            return defaultTarget.id
        }
        if requiresVision, let visionTarget = ready.first(where: \.supportsVision) {
            return visionTarget.id
        }
        guard let firstReady = ready.first else {
            throw SystemEntryError.noModel
        }
        if requiresVision && !firstReady.supportsVision {
            throw LLMError.apiError(String(localized: "所选模型未启用识图能力，请选择支持图片的模型。"))
        }
        return firstReady.id
    }

    struct BoundBook: Equatable {
        let id: UUID
        let title: String
    }

    static func boundBooks(for skill: SkillPresetEntity, context: ModelContext) throws -> [BoundBook] {
        guard skill.id.hasPrefix("preset:"), let id = UUID(uuidString: String(skill.id.dropFirst(7))),
              let preset = try context.fetch(FetchDescriptor<AssistantPreset>(predicate: #Predicate { $0.id == id })).first
        else { return [] }
        return try preset.knowledgeVolumeIDs.compactMap { id in
            try BookLibrary.find(id, in: context).map { BoundBook(id: id, title: $0.title) }
        }
    }

    static func startSkill(
        skill: SkillPresetEntity,
        rawInput: String,
        modelID: String,
        image: MessageAttachment? = nil,
        approvedBooks: [BoundBook] = [],
        context suppliedContext: ModelContext? = nil,
        chat suppliedChat: ChatRuntime? = nil,
        consentDefaults: UserDefaults = AppCompliance.consentDefaults,
        preferences suppliedPreferences: AppPreferences? = nil,
        lockController suppliedLockController: AppLockController? = nil
    ) throws -> Conversation {
        try startConversation(
            modelID: modelID,
            image: image,
            options: GenerationOptions(omitMemory: true, omitKnowledge: approvedBooks.isEmpty),
            context: suppliedContext,
            chat: suppliedChat,
            consentDefaults: consentDefaults,
            preferences: suppliedPreferences,
            lockController: suppliedLockController
        ) { target, context in
            let trimmedInput = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedInput.isEmpty || image != nil else { throw SystemEntryError.invalidInput }
            let composedText: String = if !skill.userPrefix.isEmpty {
                trimmedInput.isEmpty ? skill.userPrefix : (skill.userPrefix + trimmedInput)
            } else if trimmedInput.isEmpty && image != nil {
                String(localized: "请按当前助手设定分析这张图片。")
            } else {
                trimmedInput
            }
            guard composedText.count <= URLReader.maximumCharacters,
                  !composedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || image != nil else {
                throw SystemEntryError.invalidInput
            }
            let conversation = Conversation(title: skill.name, primaryTarget: target)
            if skill.id.hasPrefix("preset:"),
               let presetUUID = UUID(uuidString: String(skill.id.dropFirst("preset:".count))) {
                let presets = try context.fetch(FetchDescriptor<AssistantPreset>())
                if let preset = presets.first(where: { $0.id == presetUUID }) {
                    conversation.applyPreset(preset)
                }
            } else if !skill.systemPrompt.isEmpty {
                conversation.systemPrompt = skill.systemPrompt
            }
            if !approvedBooks.isEmpty {
                guard try boundBooks(for: skill, context: context) == approvedBooks else { throw AppCompliance.RequestChanged() }
                conversation.assistanceSettings.knowledgeVolumeIDs = approvedBooks.map(\.id)
            }
            return (conversation, composedText)
        }
    }

    private static func startConversation(
        modelID: String,
        image: MessageAttachment?,
        options: GenerationOptions,
        context suppliedContext: ModelContext?,
        chat suppliedChat: ChatRuntime?,
        consentDefaults: UserDefaults,
        preferences suppliedPreferences: AppPreferences?,
        lockController suppliedLockController: AppLockController?,
        prepare: (ResolvedModelTarget, ModelContext) throws -> (conversation: Conversation, messageText: String)
    ) throws -> Conversation {
        try requireUnlocked(preferences: suppliedPreferences, lockController: suppliedLockController)
        let context = suppliedContext ?? AppRuntime.persistence.container.mainContext
        let chat = suppliedChat ?? AppEnvironment.shared.chat
        let providers = try context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))
        guard let target = ProviderConfig.readyTargets(in: providers).first(where: { $0.id == modelID }) else {
            throw SystemEntryError.noModel
        }
        if image != nil && !target.supportsVision {
            throw LLMError.apiError(String(localized: "所选模型未启用识图能力，请选择支持图片的模型。"))
        }
        let (conversation, composedText) = try prepare(target, context)
        guard composedText.count <= URLReader.maximumCharacters,
              !composedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || image != nil else {
            throw SystemEntryError.invalidInput
        }
        try AppCompliance.requireConsent(defaults: consentDefaults)
        conversation.primaryTarget = target
        conversation.useCustomTemperature = false
        context.insert(conversation)
        try context.save()
        let outcome = chat.turns.sendUserMessage(
            text: composedText,
            attachments: image.map { [$0] } ?? [],
            in: conversation,
            providers: providers,
            context: context,
            kind: .shortcut,
            options: options
        )
        guard outcome == .sent else {
            context.delete(conversation)
            try context.save()
            if outcome == .saveFailed { throw SystemEntryError.storage }
            if outcome == .noAvailableModel { throw SystemEntryError.noModel }
            throw SystemEntryError.invalidInput
        }
        do { try context.save() }
        catch { chat.stop(for: conversation.id); throw error }
        return conversation
    }

    @MainActor struct Turn {
        let conversation: Conversation
        let messageID: UUID
        let generation: UUID
        let chat: ChatRuntime

        init(_ conversation: Conversation, chat suppliedChat: ChatRuntime? = nil) throws {
            let resolvedChat = suppliedChat ?? AppEnvironment.shared.chat
            guard let generation = resolvedChat.sessions.activeGenerationToken(for: conversation.id),
                  let reply = conversation.sortedMessages.last, reply.role == .assistant else { throw LLMError.emptyResponse }
            self.conversation = conversation
            self.messageID = reply.id
            self.generation = generation
            self.chat = resolvedChat
        }

        func stopIfCurrent() async {
            guard chat.sessions.activeGenerationToken(for: conversation.id) == generation else { return }
            await chat.stopAndWait(for: conversation.id)
        }
    }

    static func answer(for turn: Turn, within timeout: Duration,
                       chat suppliedChat: ChatRuntime? = nil) async throws -> String? {
        let chat = suppliedChat ?? turn.chat
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let conversation = turn.conversation
        while chat.sessions.activeGenerationToken(for: conversation.id) == turn.generation {
            try requireUnlocked()
            try Task.checkCancellation()
            if ContinuousClock.now >= deadline { return nil }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        try requireUnlocked()
        guard !conversation.isDeleted, conversation.modelContext != nil,
              let message = conversation.messages.first(where: { $0.id == turn.messageID }),
              !message.isDeleted, !message.isStreaming, message.role == .assistant,
              message.latestRequest?.kind == .shortcut else { throw LLMError.emptyResponse }
        if let error = message.errorMessage { throw LLMError.apiError(error) }
        if let status = message.latestRequest?.status, status != .succeeded && status != .incomplete {
            throw LLMError.apiError(String(localized: "请求已中止，已收到的内容保存在「夜奔」对话中。"))
        }
        guard !message.content.isEmpty else { throw LLMError.emptyResponse }
        return message.content + (message.finishReasonValue.map { "\n\n" + $0.userNotice } ?? "")
    }
}
