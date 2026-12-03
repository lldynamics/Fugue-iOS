import FugueCore
import SwiftUI

@Observable @MainActor
final class AIConsentGate {
    struct Request: Identifiable {
        let id = UUID()
        let recipients: String
        let includesWebSearch: Bool
        let includesTools: Bool
        let automaticRecipients: [String]
        let automaticScopes: Set<String>
        let isCurrent: () -> Bool
        let send: () -> Void
    }

    var pending: Request?
    var requestChanged = false
    private let defaults: UserDefaults

    init(defaults: UserDefaults = AppCompliance.consentDefaults) { self.defaults = defaults }

    func perform(recipients: [String], search: Bool = false, tools: Bool = false,
                 automaticRecipients: [String] = [], automaticScopes: Set<String> = [], forceConfirmation: Bool = false,
                 isCurrent: @escaping () -> Bool = { true }, send: @escaping () -> Void) {
        guard pending == nil else { return }
        guard isCurrent() else { requestChanged = true; return }
        if !forceConfirmation, AppCompliance.hasAcceptedAIDisclosure(defaults: defaults),
           AppCompliance.hasAcceptedAutomaticRecipients(automaticScopes, defaults: defaults) { send(); return }
        var seen = Set<String>()
        pending = Request(recipients: recipients.filter { seen.insert($0).inserted }.joined(separator: "\n"),
                          includesWebSearch: search, includesTools: tools,
                          automaticRecipients: automaticRecipients, automaticScopes: automaticScopes,
                          isCurrent: isCurrent, send: send)
    }

    func approve(_ id: UUID) {
        guard let request = pending, request.id == id else { return }
        guard request.isCurrent() else {
            pending = nil
            requestChanged = true
            return
        }
        pending = nil
        AppCompliance.setAcceptedAIDisclosure(true, defaults: defaults)
        AppCompliance.acceptAutomaticRecipients(request.automaticScopes, defaults: defaults)
        request.send()
    }
}

extension View {
    @MainActor func aiConsentSheet(_ gate: AIConsentGate) -> some View {
        @Bindable var gate = gate
        return sheet(item: $gate.pending) { request in
            AIDataConsentSheet(targetSummary: request.recipients, includesWebSearch: request.includesWebSearch,
                               includesTools: request.includesTools, automaticRecipients: request.automaticRecipients) { gate.approve(request.id) }
        }
        .alert("发送内容已更改", isPresented: $gate.requestChanged) {
            Button("好", role: .cancel) { gate.pending = nil }
        } message: { Text("请确认新的发送内容和接收方后再试。") }
    }
}
