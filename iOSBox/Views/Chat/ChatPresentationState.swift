import Foundation
import SwiftUI
import FugueCore

/// Consolidates all modal sheet routes presented from `ChatDetailView`.
enum ChatActiveSheet: Identifiable, Equatable {
    case options
    case inspector
    case model
    case settings
    case knowledge
    case originalBook
    case bookProgress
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
        case .knowledge: return "knowledge"
        case .originalBook: return "originalBook"
        case .bookProgress: return "bookProgress"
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

/// Consolidates message-row sheets hoisted to the enclosing timeline host so every row avoids mounting 10+ modal modifiers.
enum MessageRowSheet: Identifiable {
    case previewImage(IdentifiableImage)
    case previewDocument(MessageAttachment)
    case textSelection(id: UUID, text: String, onQuote: (@MainActor (String) -> Void)?)
    case editMessage(id: UUID, initialText: String, hasAttachments: Bool, onResend: @MainActor (String) -> Void)
    case workDocument(WorkDocument, message: ChatMessage)
    case workshop(id: UUID, text: String, action: ModelWorkshop.LocalAction)
    case collect(id: UUID, text: String)
    case shareImage(ChatMessage)
    case meetingReminders(ChatMessage)
    case practiceMaterial(LearningMaterial)
    case claimCheck(id: UUID, message: ChatMessage, text: String, version: ClaimCheckRecord.Version, sources: [ReadingCitation], onOpenCitation: (@MainActor (ReadingCitation) -> Void)?)
    case toolTimeline(message: ChatMessage, selectedCallID: String?, onRegenerate: (@MainActor () -> Void)?)
    case exportShare(ExportSharePayload)

    var id: String {
        switch self {
        case .previewImage(let img): return "img-\(img.id.uuidString)"
        case .previewDocument(let doc): return "doc-\(doc.id.uuidString)"
        case .textSelection(let id, _, _): return "sel-\(id.uuidString)"
        case .editMessage(let id, _, _, _): return "edit-\(id.uuidString)"
        case .workDocument(let doc, _): return "work-\(doc.id.uuidString)"
        case .collect(let id, _): return "collect-\(id.uuidString)"
        case .shareImage(let message): return "image-\(message.id.uuidString)"
        case .workshop(let id, _, _): return "shop-\(id.uuidString)"
        case .meetingReminders(let msg): return "meet-\(msg.id.uuidString)"
        case .practiceMaterial(let mat): return "prac-\(mat.id.uuidString)"
        case .claimCheck(let id, _, _, _, _, _): return "claim-\(id.uuidString)"
        case .toolTimeline(let msg, let callID, _): return "tool-\(msg.id.uuidString)-\(callID ?? "all")"
        case .exportShare(let payload): return "exp-\(payload.id.uuidString)"
        }
    }
}

/// Bundles optional message-level action callbacks to replace dozens of closure arguments on `MessageRowView`.
@MainActor
struct MessageRowActions {
    var onPresentSheet: (@MainActor (MessageRowSheet) -> Void)? = nil
    var onPresentAlert: (@MainActor (ChatAlertItem) -> Void)? = nil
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
