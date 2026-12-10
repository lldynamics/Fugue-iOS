import SwiftUI
import UIKit

struct MessageRowView: View {
    let message: ChatMessage
    var isCompactCard: Bool = false
    var branchSiblings: [ChatMessage] = []
    var availableCompareTargets: [ResolvedModelTarget] = []
    var actions: MessageRowActions = .init()
    var conversationID: UUID = UUID()
    /// Inline "edit & resend" controls are shown on the latest prompt only; older prompts keep them in the long-press menu.
    var showsPromptActions: Bool = true

    var isReading: Bool { message.conversation?.readingVolumeID != nil }

    struct WorkshopLaunch: Identifiable {
        let id = UUID()
        let mode: LabMode
        let text: String
    }
    struct ClaimLaunch: Identifiable {
        let id = UUID()
        let text: String
        let version: ClaimCheckRecord.Version
    }
    @State var workshop: WorkshopLaunch?
    @State var editingImage: MessageAttachment?
    @State var checkingClaim: ClaimLaunch?
    @State var copiedToastText: String?
    @State var copyToastToken = UUID()
    @State var exportShareItem: ExportSharePayload?
    @State var exportErrorMessage: String?
    @State var previewImage: IdentifiableImage?
    @State var previewDocument: MessageAttachment?
    @State var showEditSheet = false
    @FocusState var editFieldFocused: Bool
    @State var showTextSelectionSheet = false
    @State var pendingSelectedQuote: String?
    @State var inlineSelection = ReplyTextSelection()
    @State var showExpandedMetrics = false
    @State var editDraftText = ""
    @State var speech = SpeechService.shared
    @State var preferences = AppPreferences.shared
    @Environment(AppEnvironment.self) var injectedAppEnvironment: AppEnvironment?
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.arenaReasoningExpanded) var arenaReasoningExpanded
    @Environment(\.arenaReasoningSelection) var arenaReasoningSelection
    @ScaledMetric(relativeTo: .body) var baseBodySize: CGFloat = 17

    var body: some View {
        if message.role == .system, message.assistanceMetadataData != nil, let notice = message.assistanceMetadata.sourceNotice {
            sourceCard(notice)
        } else if message.role == .system {
            systemDividerView
        } else if message.role == .user {
            userMessageView
        } else {
            assistantMessageView
        }
    }

    // MARK: - Feed Source Card

    func sourceCard(_ notice: GroupSourceNotice) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Label(notice.byline, systemImage: "dot.radiowaves.left.and.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(verbatim: notice.title)
                .font(.subheadline.weight(.semibold))
                .textSelection(.enabled)
            if let excerpt = notice.excerpt, !excerpt.isEmpty {
                Text(verbatim: excerpt)
                    .font(.callout)
                    .textSelection(.enabled)
            }
            if let date = notice.published {
                Text(date, format: .dateTime.year().month().day())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if (try? URLReader.validate(notice.url)) != nil {
                Link(destination: notice.url) {
                    Label("打开原文", systemImage: "arrow.up.right")
                }
                .font(.subheadline)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.subtle, padding: DS.Spacing.md)
        .contextMenu {
            if let onDeleteMessage = actions.onDeleteMessage {
                Button("删除此条消息", role: .destructive, action: onDeleteMessage)
            }
        }
    }

    // MARK: - System Context Divider

    var systemDividerView: some View {
        HStack(spacing: DS.Spacing.sm) {
            Rectangle()
                .fill(DS.Surface.hairline)
                .frame(height: 1)

            HStack(spacing: 5) {
                Image(systemName: "scissors")
                    .font(.caption2)
                Text(message.content.isEmpty ? String(localized: "已清除上文，以下开启新话题") : message.content)
                    .font(.caption2.weight(.medium))
                if let onDeleteMessage = actions.onDeleteMessage {
                    Button(role: .destructive) {
                        onDeleteMessage()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("删除此条消息")
                }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, DS.Spacing.xxs)
            .background(DS.Surface.subtle, in: Capsule())
            .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))

            Rectangle()
                .fill(DS.Surface.hairline)
                .frame(height: 1)
        }
        .padding(.vertical, DS.Spacing.xs)
    }
}
