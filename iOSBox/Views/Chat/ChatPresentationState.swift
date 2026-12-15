import Foundation
import SwiftUI

/// Consolidates all modal sheet routes presented from `ChatDetailView`.
enum ChatActiveSheet: Identifiable, Equatable {
    case options
    case inspector
    case model
    case settings
    case groupSetup
    case knowledge
    case originalBook
    case bookProgress
    case bookInvitation
    case search
    case questionDirectory
    case stageSummary(marking: UUID?, selection: String?)
    case modelSetup
    case liveCall
    case audioTranscription
    case conversationExport
    case friendMemory
    case scheduledTasks

    var id: String {
        switch self {
        case .options: return "options"
        case .inspector: return "inspector"
        case .model: return "model"
        case .settings: return "settings"
        case .groupSetup: return "groupSetup"
        case .knowledge: return "knowledge"
        case .originalBook: return "originalBook"
        case .bookProgress: return "bookProgress"
        case .bookInvitation: return "bookInvitation"
        case .search: return "search"
        case .questionDirectory: return "questionDirectory"
        case .stageSummary: return "stageSummary"
        case .modelSetup: return "modelSetup"
        case .liveCall: return "liveCall"
        case .audioTranscription: return "audioTranscription"
        case .conversationExport: return "conversationExport"
        case .friendMemory: return "friendMemory"
        case .scheduledTasks: return "scheduledTasks"
        }
    }
}

/// Consolidates informational alerts presented from `ChatDetailView`.
struct ChatAlertItem: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// Bundles optional message-level action callbacks to replace dozens of closure arguments on `MessageRowView`.
@MainActor
struct MessageRowActions {
    var onOpenQuoteOrigin: (@MainActor (QuoteOrigin) -> Void)? = nil
    var onOpenCitation: (@MainActor (ReadingCitation) -> Void)? = nil
    var onSwitchBranch: (@MainActor (ChatMessage) -> Void)? = nil
    var onSelectRevision: (@MainActor (Int) -> Void)? = nil
    var onRegenerate: (@MainActor () -> Void)? = nil
    var onRegenerateWithCurrentModel: (@MainActor () -> Void)? = nil
    var onRegenerateWithOverride: (@MainActor (ResolvedModelTarget) -> Void)? = nil
    var onContinueGeneration: (@MainActor () -> Void)? = nil
    var onEditAndResend: (@MainActor (String) -> Void)? = nil
    var onQuote: (@MainActor (String) -> Void)? = nil
    var onToggleBookmark: (@MainActor () -> Void)? = nil
    var onMarkStageConclusion: (@MainActor (String?) -> Void)? = nil
    var onToggleExcludeFromContext: (@MainActor () -> Void)? = nil
    var onForkConversation: (@MainActor () -> Void)? = nil
    var onMentionMember: (@MainActor (UUID) -> Void)? = nil
    var onDeleteMessage: (@MainActor () -> Void)? = nil
    var onToggleSpeak: (@MainActor () -> Void)? = nil
}
