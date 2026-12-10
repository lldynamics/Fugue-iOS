import Foundation
import FugueCore
import FugueLLM
import SwiftData

enum CoachTutorClient {
    typealias TutorTarget = CoachTutorTarget

    @MainActor
    static func resolveTutorTarget(
        preferredID: String?,
        providers: [ProviderConfig]
    ) -> CoachTutorTarget? {
        let readyProviders = providers.filter(\.isReadyForChat)
        let candidates: [(ResolvedModelTarget, ProviderConfig, ModelSpec)] = readyProviders.flatMap { provider in
            provider.enabledModels.map { spec in
                (provider.makeTarget(for: spec), provider, spec)
            }
        }
        guard !candidates.isEmpty else { return nil }
        if let preferredID, !preferredID.isEmpty {
            return candidates.first(where: { $0.0.id == preferredID })
        }
        if let defaultID = AppPreferences.shared.defaultTargetID,
           let hit = candidates.first(where: { $0.0.id == defaultID }) {
            return hit
        }
        return candidates.first
    }

    // MARK: - 1. Autonomous Daily Lesson Generation

    @MainActor
    static func generateDailyLesson(
        profile: EnglishLearnerProfile,
        memory: EnglishLearnerMemory,
        dayNumber: Int,
        recentTopics: [String],
        recentPractice: String?,
        customDirective: String? = nil,
        target: ResolvedModelTarget,
        provider: ProviderConfig,
        spec: ModelSpec,
        context: ModelContext
    ) async throws -> EnglishDailyLesson {
        let prompts = CoachTutorPrompts.dailyLessonPrompts(
            profile: profile,
            memory: memory,
            dayNumber: dayNumber,
            recentTopics: recentTopics,
            recentPractice: recentPractice,
            customDirective: customDirective
        )
        let raw = try await runCompletion(
            systemPrompt: prompts.system,
            messages: [LLMPromptMessage(role: .user, content: prompts.user)],
            temperature: 0.65,
            maxTokens: 2400,
            target: target,
            provider: provider,
            spec: spec,
            context: context
        )
        return try CoachTutorParsers.parseLessonJSON(raw, dayNumber: dayNumber)
    }

    // MARK: - 2. Shadowing Pronunciation & Intonation Coaching

    @MainActor
    static func coachShadowingAttempt(
        drill: EnglishShadowingDrill,
        spokenTranscript: String,
        missedWords: [String],
        fuzzyWords: [String],
        accent: EnglishAccentPreference,
        target: ResolvedModelTarget,
        provider: ProviderConfig,
        spec: ModelSpec,
        context: ModelContext
    ) async throws -> String {
        let prompts = CoachTutorPrompts.shadowingCoachingPrompts(
            drill: drill,
            spokenTranscript: spokenTranscript,
            missedWords: missedWords,
            fuzzyWords: fuzzyWords,
            accent: accent
        )
        let reply = try await runCompletion(
            systemPrompt: prompts.system,
            messages: [LLMPromptMessage(role: .user, content: prompts.user)],
            temperature: 0.4,
            maxTokens: 512,
            target: target,
            provider: provider,
            spec: spec,
            context: context
        )
        return PlainTextFormatter.format(reply).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 3. Live Roleplay Reply with Silent Native Recast

    @MainActor
    static func replyInRoleplay(
        lesson: EnglishDailyLesson,
        profile: EnglishLearnerProfile,
        memory: EnglishLearnerMemory,
        target: ResolvedModelTarget,
        provider: ProviderConfig,
        spec: ModelSpec,
        context: ModelContext
    ) async throws -> RoleplayExchangeResponse {
        let prompts = CoachTutorPrompts.roleplayReplyPrompts(lesson: lesson, profile: profile, memory: memory)
        let raw = try await runCompletion(
            systemPrompt: prompts.system,
            messages: prompts.messages,
            temperature: 0.55,
            maxTokens: 900,
            target: target,
            provider: provider,
            spec: spec,
            context: context,
            sessionID: lesson.id
        )
        return try CoachTutorParsers.parseRoleplayJSON(raw)
    }

    // MARK: - 4. Session Wrap-Up & Persistent Memory Consolidation

    @MainActor
    static func summarizeLessonForJournal(
        lesson: EnglishDailyLesson,
        profile _: EnglishLearnerProfile,
        memory: EnglishLearnerMemory,
        destination: CoachReviewDestination,
        context: ModelContext
    ) async throws -> (tutorSummary: String, updatedTutorNotes: String) {
        let prompts = CoachTutorPrompts.journalSummaryPrompts(lesson: lesson, memory: memory)
        let raw = try await runCompletion(
            systemPrompt: prompts.system,
            messages: [LLMPromptMessage(role: .user, content: prompts.user)],
            temperature: 0.4,
            maxTokens: 700,
            target: destination.tutor.target,
            provider: destination.tutor.provider,
            spec: destination.tutor.spec,
            context: context,
            sessionID: lesson.id,
            validateReview: { try destination.validate(.lessonJournal) }
        )
        return CoachTutorParsers.parseJournalSummaryJSON(
            raw,
            lessonTitle: lesson.title,
            fallbackNotes: memory.tutorNotes
        )
    }

    // MARK: - 5. Multi-Language Turn-Based Free Practice & Post-Call Batch Review

    @MainActor
    static func replyInFreePractice(
        session: CoachPracticeSession,
        target: ResolvedModelTarget,
        provider: ProviderConfig,
        spec: ModelSpec,
        context: ModelContext
    ) async throws -> RoleplayExchangeResponse {
        let prompts = CoachTutorPrompts.freePracticeReplyPrompts(session: session)
        let raw = try await runCompletion(
            systemPrompt: prompts.system,
            messages: prompts.messages,
            temperature: 0.55,
            maxTokens: 900,
            target: target,
            provider: provider,
            spec: spec,
            context: context,
            sessionID: session.id
        )
        return try CoachTutorParsers.parseRoleplayJSON(raw)
    }

    @MainActor
    static func reviewRealtimeTurns(
        language: String,
        level: EnglishProficiencyLevel,
        sceneTitle: String,
        turns: [EnglishRoleplayTurn],
        destination: CoachReviewDestination,
        context: ModelContext,
        sessionID: UUID? = nil
    ) async throws -> BatchSessionReviewResult {
        let selectedTurns = CoachTutorParsers.turnsAwaitingReview(in: turns)
        guard !selectedTurns.isEmpty else {
            return BatchSessionReviewResult(annotations: [], cards: [], summary: "")
        }

        let prompts = CoachTutorPrompts.batchReviewPrompts(
            language: language,
            level: level,
            sceneTitle: sceneTitle,
            selectedTurns: selectedTurns
        )
        let raw = try await runCompletion(
            systemPrompt: prompts.system,
            messages: [LLMPromptMessage(role: .user, content: prompts.user)],
            temperature: 0.35,
            maxTokens: 1400,
            target: destination.tutor.target,
            provider: destination.tutor.provider,
            spec: destination.tutor.spec,
            context: context,
            kind: .practiceReview,
            sessionID: sessionID,
            validateReview: { try destination.validate(.practiceReview) }
        )

        return CoachTutorParsers.parseBatchReviewJSON(raw, learnerTurns: selectedTurns, language: language)
    }

    // MARK: - Shared Completion & RequestLedger Pipeline

    @MainActor
    private static func runCompletion(
        systemPrompt: String,
        messages: [LLMPromptMessage],
        temperature: Double,
        maxTokens: Int,
        target: ResolvedModelTarget,
        provider: ProviderConfig,
        spec: ModelSpec,
        context: ModelContext,
        kind: RequestKind = .studyGeneration,
        sessionID: UUID? = nil,
        validateReview: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws -> String {
        let apiKey = provider.apiKey
        let isLocal = NetworkLocation.isLocalOrPrivate(baseURL: provider.baseURL)
        if !provider.hasAuthentication && !isLocal {
            throw LLMError.missingAPIKey(provider.name)
        }
        let validateTarget = provider.transmissionCheck(for: target.modelID)
        try validateTarget()
        try validateReview?()
        try AppCompliance.requireConsent()

        var request = LLMChatRequest(
            providerName: provider.name,
            protocolType: provider.protocolType,
            baseURL: provider.baseURL,
            apiKey: apiKey,
            apiKeys: provider.extraAPIKeys,
            customHeaders: provider.resolvedCustomHeaders,
            modelID: target.modelID,
            supportsReasoning: spec.supportsReasoning,
            systemPrompt: systemPrompt,
            messages: messages,
            temperature: temperature,
            topP: 1.0,
            maxOutputTokens: maxTokens,
            enableThinking: false,
            thinkingBudgetTokens: 1024,
            enablePromptCaching: true,
            idleTimeoutSeconds: provider.customIdleTimeout
        )
        request.chatGPTPlanToken = provider.planToken
        request.validateBeforeSending = {
            try validateTarget()
            try validateReview?()
            try AppCompliance.requireConsent()
        }

        guard let collected = try await ChatExecutionUtilities.collectLedgeredStream(
            request: request,
            target: target,
            spec: spec,
            conversationID: sessionID ?? UUID(),
            messageID: UUID(),
            kind: kind,
            ledgerContext: context,
            maxBytes: 1_048_576,
            allowAbnormalNonEmpty: true,
            preserveRawText: true,
            minimumElapsedMs: 1,
            rejectToolCalls: false,
            stream: { LLMTransportRuntime.shared.streamChat($0) },
            parse: { $0 }
        ) else {
            throw LLMError.emptyResponse
        }
        return collected
    }
}
