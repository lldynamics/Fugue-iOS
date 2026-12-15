import Foundation
import FugueCore
import FugueLLM

/// Freezes the chosen text account for the consent sheet and rechecks it for every outbound attempt.
@MainActor
struct CoachReviewDestination {
    typealias Purpose = AutomaticAIRecipientPlan.Purpose
    let tutor: CoachTutorTarget
    let connection: String
    let recipient: String
    private let resolve: @MainActor () -> CoachTutorTarget?

    init?(resolving resolve: @escaping @MainActor () -> CoachTutorTarget?) {
        guard let tutor = resolve() else { return nil }
        self.resolve = resolve
        self.tutor = tutor
        connection = AutomaticAIRecipientPlan.Entry.connectionIdentity(for: tutor.provider)
        recipient = AppCompliance.recipient(provider: tutor.provider.name, model: tutor.target.modelDisplayName, baseURL: tutor.provider.baseURL)
    }

    func entry(_ purpose: Purpose) -> AutomaticAIRecipientPlan.Entry {
        .init(purpose: purpose, friendKey: nil, targetID: tutor.target.id, recipient: recipient, connection: connection, requiresConsent: true)
    }

    static func authorizeCall(
        gate: AIConsentGate, provider: ProviderConfig, modelID: String,
        review: Self?, includesJournal: Bool, forceConfirmation: Bool = false, isCurrent: @escaping () -> Bool, start: @escaping () -> Void
    ) {
        var recipients = RealtimeModelDiscoveryPicker.consentRecipients(for: provider, modelID: modelID, isCoaching: true)
        let microphone = LiveVoicePolicy.microphoneApproval(provider: provider, model: modelID, coaching: true)
        let credentialsCurrent = provider.credentialRevisionCheck()
        var entries: [AutomaticAIRecipientPlan.Entry] = [microphone]
        if let review {
            recipients.append(review.recipient)
            entries.append(review.entry(.practiceReview))
            if includesJournal { entries.append(review.entry(.lessonJournal)) }
        }
        gate.perform(recipients: recipients, automaticRecipients: entries.map(\.disclosure), automaticScopes: Set(entries.map(\.scope)),
                     forceConfirmation: forceConfirmation, isCurrent: {
                         microphone == LiveVoicePolicy.microphoneApproval(provider: provider, model: modelID, coaching: true)
                            && credentialsCurrent() && isCurrent() && (review?.isCurrent ?? true)
                     }, send: start)
    }

    var isCurrent: Bool {
        guard let current = resolve(), current.target.id == tutor.target.id else { return false }
        return AutomaticAIRecipientPlan.Entry.connectionIdentity(for: current.provider) == connection
    }

    func validate(_ purpose: Purpose, defaults: UserDefaults = AppCompliance.consentDefaults) throws {
        guard isCurrent else { throw AppCompliance.RequestChanged() }
        try AppCompliance.requireConsent(defaults: defaults)
        guard AppCompliance.hasAcceptedAutomaticRecipients([entry(purpose).scope], defaults: defaults) else {
            throw AppCompliance.ConsentRequired()
        }
    }
}
