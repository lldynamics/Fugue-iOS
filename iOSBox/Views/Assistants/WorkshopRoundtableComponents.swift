import SwiftUI

enum WorkshopStageLayout {
    static let padGridColumns: [GridItem] = [
        GridItem(.adaptive(minimum: 290, maximum: 420), spacing: DS.Spacing.lg, alignment: .top)
    ]
}

struct WorkshopEmojiTile: View {
    let emoji: String
    let fontSize: CGFloat
    let size: CGFloat
    let theme: DS.AccentTheme

    var body: some View {
        AssistantEmojiIcon(emoji: emoji, font: .system(size: fontSize))
            .frame(width: size, height: size)
            .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
    }
}

struct WorkshopPillButton: View {
    let title: LocalizedStringKey
    var systemImage: String? = nil
    var verticalPadding: CGFloat = 7
    var useCapsuleHitShape: Bool = false
    let theme: DS.AccentTheme
    let accessibilityLabel: Text
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption2)
                }
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, verticalPadding)
            .foregroundStyle(.primary)
            .background(theme.softFill, in: Capsule())
            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
            .modifier(CapsuleOrRectContentShape(useCapsule: useCapsuleHitShape))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct CapsuleOrRectContentShape: ViewModifier {
    let useCapsule: Bool

    func body(content: Content) -> some View {
        if useCapsule {
            content.contentShape(Capsule())
        } else {
            content.contentShape(Rectangle())
        }
    }
}
