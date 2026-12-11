import SwiftUI
import UIKit

struct MarkdownCopyButton: View {
    let text: String
    let idleTitle: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.2)) {
                copied = true
            }
            Task {
                try? await Task.sleep(for: .seconds(1.8))
                await MainActor.run {
                    DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.2)) {
                        copied = false
                    }
                }
            }
        } label: {
            MarkdownChromeChip(
                icon: copied ? "checkmark" : "doc.on.doc",
                title: copied ? String(localized: "已复制") : idleTitle,
                foreground: copied ? DS.StatusText.success : .secondary
            )
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}

/// Small capsule used in code/table card headers. Keeps a 44pt hit area and
/// collapses to icon-only at accessibility text sizes so headers never wrap mid-word.
struct MarkdownChromeChip: View {
    let icon: String
    var title: String? = nil
    var foreground: Color = .secondary
    var fill: Color = Color.primary.opacity(0.06)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let showsTitle = title != nil && !dynamicTypeSize.isAccessibilitySize
        HStack(spacing: 4) {
            Image(systemName: icon)
            if showsTitle, let title {
                Text(verbatim: title).lineLimit(1).fixedSize()
            }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(foreground)
        .padding(.horizontal, showsTitle ? 8 : 7)
        .padding(.vertical, 4)
        .background(fill, in: Capsule())
        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: title ?? ""))
    }
}

struct MarkdownCardHeader: View {
    let title: String
    let copyText: String
    let copyTitle: String

    var body: some View {
        HStack {
            Text(title)
                .font(.caption.monospaced().weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            MarkdownCopyButton(text: copyText, idleTitle: copyTitle)
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .background(Color.primary.opacity(0.05))
    }
}

extension View {
    func markdownCardStyle() -> some View {
        self
            .background(DS.Surface.subtle)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
            )
    }
}
