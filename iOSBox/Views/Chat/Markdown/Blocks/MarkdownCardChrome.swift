import SwiftUI
import UIKit

struct MarkdownCopyButton: View {
    let text: () -> String
    let idleTitle: String
    let iconOnly: Bool
    @State private var copiedAt: ContinuousClock.Instant?

    init(text: @autoclosure @escaping () -> String, idleTitle: String, iconOnly: Bool = false) {
        self.text = text
        self.idleTitle = idleTitle
        self.iconOnly = iconOnly
    }

    func chip(copied: Bool) -> MarkdownChromeChip {
        MarkdownChromeChip(
            icon: copied ? "checkmark" : "doc.on.doc",
            title: copied ? String(localized: "已复制") : idleTitle,
            foreground: copied ? DS.StatusText.success : DS.AccentTheme.graphite.readableText,
            fill: DS.Surface.card,
            font: .caption.weight(.semibold),
            iconOnly: iconOnly
        )
    }

    var body: some View {
        Button {
            UIPasteboard.general.string = text()
            AppPreferences.shared.triggerLightHaptic()
            DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.2)) {
                copiedAt = .now
            }
        } label: {
            chip(copied: copiedAt != nil)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .task(id: copiedAt) {
            guard let copiedAt else { return }
            do { try await Task.sleep(until: copiedAt.advanced(by: .seconds(1.8)), clock: .continuous) }
            catch { return }
            guard self.copiedAt == copiedAt else { return }
            DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.2)) {
                self.copiedAt = nil
            }
        }
    }
}

/// Small capsule used in code/table card headers. Keeps a 44pt hit area and
/// collapses to icon-only at accessibility text sizes so headers never wrap mid-word.
struct MarkdownChromeChip: View {
    let icon: String
    var title: String? = nil
    var foreground: Color = DS.Surface.inkSecondary
    var fill: Color = Color.primary.opacity(0.06)
    var font: Font = .caption2.weight(.semibold)
    var iconOnly = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let showsTitle = !iconOnly && title != nil && !dynamicTypeSize.isAccessibilitySize
        HStack(spacing: 4) {
            Image(systemName: icon)
            if showsTitle, let title {
                Text(verbatim: title).lineLimit(1).fixedSize()
            }
        }
        .font(font)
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
                .foregroundStyle(DS.Surface.inkSecondary)
            Spacer()
            MarkdownCopyButton(text: self.copyText, idleTitle: copyTitle)
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .background(Color.primary.opacity(0.05))
    }
}

/// Only update the fades when an edge enters or leaves the viewport.
struct MarkdownScrollEdges: Equatable {
    let leading: Bool
    let trailing: Bool

    init(offset: CGFloat = 0, content: CGFloat = 0, viewport: CGFloat = 0) {
        let overflow = max(0, content - viewport)
        leading = overflow > 1 && offset > 1
        trailing = overflow > 1 && offset < overflow - 1
    }
}

struct MarkdownHorizontalScroll<Content: View>: View {
    var centerWhenShort = false
    @ViewBuilder var content: () -> Content
    @State private var edges = MarkdownScrollEdges()

    var body: some View {
        ScrollView(.horizontal, content: content)
            .defaultScrollAnchor(centerWhenShort ? .center : .leading, for: .alignment)
            .onScrollGeometryChange(for: MarkdownScrollEdges.self) { geometry in
                MarkdownScrollEdges(offset: geometry.contentOffset.x, content: geometry.contentSize.width,
                                    viewport: geometry.containerSize.width)
            } action: { _, value in edges = value }
            .overlay(alignment: .leading) {
                if edges.leading { fade(toward: .leading) }
            }
            .overlay(alignment: .trailing) {
                if edges.trailing { fade(toward: .trailing) }
            }
    }

    private func fade(toward edge: UnitPoint) -> some View {
        LinearGradient(colors: [DS.Surface.subtle.opacity(0), DS.Surface.subtle.opacity(0.94)],
                       startPoint: edge == .leading ? .trailing : .leading, endPoint: edge)
            .frame(width: 20)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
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
