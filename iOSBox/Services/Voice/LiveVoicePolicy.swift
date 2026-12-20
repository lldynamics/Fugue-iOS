import Foundation
import FugueCore
import FugueLLM

/// One realtime voice transcript turn synchronized across UI, persistence, and practice lessons.
struct LiveVoiceLine: Identifiable, Equatable, Sendable {
    var id = UUID()
    let role: MessageRole
    var text: String
    var itemOrder: Int? = nil
    var startedAt = Date()
    var interrupted = false
    var isFinal = false

    var isConfirmed: Bool { isFinal && !interrupted }
}

/// Stateless provider capability and recipient-approval policy for realtime voice sessions.
@MainActor
enum LiveVoicePolicy {
    static let chatTranscriptionModel = RealtimeVoiceHostPolicy.openAIChatTranscriptionModel
    static let practiceTranscriptionModel = RealtimeVoiceHostPolicy.openAIPracticeTranscriptionModel

    static func backend(for provider: ProviderConfig) -> RealtimeVoiceBackend? {
        RealtimeVoiceHostPolicy.backend(protocolType: provider.protocolType, baseURL: provider.baseURL)
    }

    static func isOpenAI(_ provider: ProviderConfig) -> Bool {
        backend(for: provider) == .openAI
    }

    static func isGemini(_ provider: ProviderConfig) -> Bool {
        backend(for: provider) == .gemini
    }

    static func supports(_ provider: ProviderConfig) -> Bool {
        provider.hasConfiguredChatAPI && !provider.apiKey.isEmpty && backend(for: provider) != nil
    }

    static func microphoneApproval(provider: ProviderConfig, model: String, coaching: Bool) -> AutomaticAIRecipientPlan.Entry {
        let mode = coaching ? "practice" : "chat"
        return .init(
            purpose: .realtimeMicrophone,
            friendKey: nil,
            targetID: "\(mode):\(model)",
            recipient: AppCompliance.recipient(provider: provider.name, model: model, baseURL: provider.baseURL),
            connection: AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider),
            requiresConsent: true
        )
    }
}
