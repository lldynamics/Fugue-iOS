import SwiftUI

/// Recent activity and unfinished writing are independent; a blank landing draft is neither.
@MainActor
struct ConversationHomeResume {
    let recentConversation: Conversation?
    let latestDraft: Conversation?

    var recentHasDraft: Bool {
        guard let recentConversation else { return false }
        return latestDraft?.id == recentConversation.id
    }

    var standaloneDraft: Conversation? { recentHasDraft ? nil : latestDraft }

    var featuredIDs: Set<UUID> {
        Set([recentConversation?.id, latestDraft?.id].compactMap { $0 })
    }

    static func resolve(
        from conversations: [Conversation], excluding studyID: UUID?, draftDates: [UUID: Date]
    ) -> Self {
        let eligible = conversations.lazy.filter { !$0.isDeleted && $0.id != studyID }
        let draft = eligible.filter { draftDates[$0.id] != nil }.max {
            draftDates[$0.id, default: .distantPast] < draftDates[$1.id, default: .distantPast]
        }
        let recent = eligible.filter { $0.messageCount > 0 }.max { $0.updatedAt < $1.updatedAt }
        return Self(recentConversation: recent, latestDraft: draft)
    }
}

/// Shared card look for the home screen's resume / study entries so they read as one group.
private struct HomeEntryCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.sm)
            .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .contentShape(Rectangle())
    }
}

extension View {
    func homeEntryCard() -> some View { modifier(HomeEntryCardModifier()) }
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

    var body: some View {
        Button(action: action) {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: kind.isStandaloneDraft ? "pencil.line" : "clock.arrow.circlepath")
                    .foregroundStyle(theme.readableText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    if kind.isStandaloneDraft {
                        Text("待续草稿").font(.headline)
                        Text(verbatim: summary ?? conversation.title).font(.subheadline).lineLimit(2)
                    } else {
                        Text("继续最近对话", tableName: "ConversationHome").font(.headline)
                        Text(verbatim: conversation.title).font(.subheadline).lineLimit(2)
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
