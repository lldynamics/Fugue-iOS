import SwiftUI
import FugueCore

/// Recent activity and unfinished writing are independent; a blank landing draft is neither.
@MainActor
struct ConversationHomeResume {
    let recentConversation: Conversation?
    let latestDraft: Conversation?
    private let drafts: [(conversation: Conversation, date: Date)]

    var draftCount: Int { drafts.count }
    var needsDraftPicker: Bool { draftCount > 1 || (draftCount > 0 && latestDraft == nil) }

    /// Keep the common home refresh linear. Only sort when opening the picker.
    var orderedDrafts: [Conversation] {
        drafts.sorted { $0.date > $1.date }.map(\.conversation)
    }

    var recentHasDraft: Bool {
        guard let recentConversation else { return false }
        return drafts.contains { $0.conversation.id == recentConversation.id }
    }

    var standaloneDraft: Conversation? { latestDraft?.id == recentConversation?.id ? nil : latestDraft }

    /// The phone features the draft first and keeps recent activity inside the list.
    var standaloneRecent: Conversation? { recentConversation?.id == latestDraft?.id ? nil : recentConversation }

    var featuredIDs: Set<UUID> {
        Set([recentConversation?.id, latestDraft?.id].compactMap { $0 })
    }

    static func resolve(
        from conversations: [Conversation], excluding studyID: UUID?, draftDates: [UUID: Date]
    ) -> Self {
        // Learning is featured separately, but every unfinished answer belongs in All Drafts.
        let eligible = conversations.lazy.filter { !$0.isDeleted }
        var drafts: [(conversation: Conversation, date: Date)] = []
        for chat in eligible {
            if let date = draftDates[chat.id] { drafts.append((chat, date)) }
        }
        let draft = drafts.lazy.filter { $0.conversation.id != studyID && $0.conversation.modeRaw != "study" }
            .max { $0.date < $1.date }
        let recent = eligible.filter { $0.id != studyID && $0.modeRaw != "study" && $0.messageCount > 0 }
            .max { $0.updatedAt < $1.updatedAt }
        return Self(recentConversation: recent, latestDraft: draft?.conversation, drafts: drafts)
    }
}

/// Shared card look for the home screen's resume / study entries so they read as one group.
private struct HomeEntryCardModifier: ViewModifier {
    let emphasized: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, emphasized ? DS.Spacing.sm : 0)
            .background(emphasized ? DS.Surface.card : .clear, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                    .strokeBorder(emphasized ? DS.Surface.hairline : .clear, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .contentShape(Rectangle())
    }
}

extension View {
    func homeEntryCard(emphasized: Bool = true) -> some View {
        modifier(HomeEntryCardModifier(emphasized: emphasized))
    }
}

struct ConversationHomeResumeButton: View {
    enum Kind {
        case recent(hasDraft: Bool)
        case draft

        var isStandaloneDraft: Bool {
            if case .draft = self { return true }
            return false
        }

        var showsDraft: Bool {
            switch self {
            case .recent(let hasDraft): hasDraft
            case .draft: true
            }
        }
    }

    let conversation: Conversation
    let kind: Kind
    let summary: String?
    let theme: DS.AccentTheme
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: kind.isStandaloneDraft ? "pencil.line" : "clock.arrow.circlepath")
                    .foregroundStyle(theme.readableText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    if kind.isStandaloneDraft {
                        Text("待续草稿")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.readableText)
                        Text(verbatim: summary ?? conversation.title)
                            .font(.headline)
                            .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                        if summary != nil, !Conversation.isDefaultTitle(conversation.title), summary != conversation.title {
                            Text(verbatim: conversation.title)
                                .font(.subheadline)
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                        }
                    } else {
                        Text("继续最近对话", tableName: "ConversationHome").font(.headline)
                        HStack(spacing: DS.Spacing.xs) {
                            Text(verbatim: conversation.title).font(.subheadline).lineLimit(2)
                            if conversation.isGroupMode {
                                DSBadge(text: "群聊", style: .accent(theme))
                            }
                        }
                        if kind.showsDraft {
                            Text("待续草稿").font(.caption).foregroundStyle(DS.Surface.inkSecondary)
                            if let summary {
                                Text(verbatim: summary).font(.caption).lineLimit(2)
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .homeEntryCard()
        }
        .buttonStyle(.plain)
        .accessibilityHint(kind.showsDraft ? Text("接着写") : Text("对话"))
    }
}
