import SwiftUI
import UIKit
import FugueLLM

private struct ReadingReferencesKey: EnvironmentKey {
    static let defaultValue = ReadingReferences()
}

extension EnvironmentValues {
    @Entry var replySelection: ReplySelectionContext? = nil

    var readingReferences: ReadingReferences {
        get { self[ReadingReferencesKey.self] }
        set { self[ReadingReferencesKey.self] = newValue }
    }
}

/// Renders inline Markdown prose with citation link resolution, reply text selection,
/// and off-main-thread inline LaTeX math bitmap compositing.
struct InlineMarkdownText: View {
    let raw: String
    var cacheable: Bool = true
    var size: CGFloat?
    var serif = false
    var spacing: CGFloat = 0
    var weight: UIFont.Weight = .regular
    var color: UIColor = .label
    @Environment(\.replySelection) private var selection
    @Environment(\.readingReferences) private var references
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var mathRevision = 0

    private var effectiveMathFontSize: CGFloat {
        if let size { return size }
        let base = UIFont.preferredFont(
            forTextStyle: .body,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        ).pointSize
        return base * AppPreferences.shared.fontScale
    }

    var body: some View {
        let segments = InlineMathParser.split(raw)
        if segments.count == 1, case .text(let only) = segments[0] {
            let attributed = attributedText(only)
            if attributed.runs.count == 1, let url = attributed.runs.first?.link, references.source(for: url) != nil {
                Link(destination: url) { Text(verbatim: String(attributed.characters)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .textSelection(.disabled)
            } else if let size, let selection, !(attributed.runs.count == 1 && attributed.runs.first?.link != nil) {
                SelectableReplyText(attributed, size: size, serif: serif, lineSpacing: spacing,
                                    weight: weight, color: color, followUp: selection)
            } else { Text(attributed) }
        } else {
            let mathSize = effectiveMathFontSize
            let missingFormulas: [(String, Bool)] = cacheable
                ? segments.compactMap { segment in
                    guard case .math(let tex, let display) = segment else { return nil }
                    return MathRenderer.cached(
                        latex: tex,
                        fontSize: mathSize,
                        colorScheme: colorScheme,
                        displayStyle: display
                    ) == nil ? (tex, display) : nil
                }
                : []
            let taskKey = "\(raw)|\(mathSize)|\(colorScheme == .dark ? "d" : "l")|\(cacheable)"
            let _ = mathRevision
            composedText(segments, fontSize: mathSize)
                .task(id: taskKey) {
                    guard !missingFormulas.isEmpty else { return }
                    let scheme = colorScheme
                    await Task.detached(priority: .userInitiated) {
                        for (tex, display) in missingFormulas {
                            if Task.isCancelled { return }
                            _ = MathRenderer.render(
                                latex: tex,
                                fontSize: mathSize,
                                colorScheme: scheme,
                                displayStyle: display
                            )
                        }
                    }.value
                    guard !Task.isCancelled else { return }
                    mathRevision &+= 1
                }
        }
    }

    private func composedText(_ segments: [InlineMathSegment], fontSize: CGFloat) -> Text {
        segments.reduce(Text(verbatim: "")) { partial, segment in
            switch segment {
            case .text(let text):
                return partial + markdownText(text)
            case .math(let tex, let display):
                if cacheable,
                   let hit = MathRenderer.cached(latex: tex, fontSize: fontSize, colorScheme: colorScheme, displayStyle: display),
                   let rendered = hit {
                    return partial + Text(Image(uiImage: rendered.image)).baselineOffset(-rendered.descent)
                }
                return partial + Text(verbatim: display ? "$$\(tex)$$" : "$\(tex)$")
            }
        }
    }

    private func markdownText(_ raw: String) -> Text {
        Text(attributedText(raw))
    }

    private func attributedText(_ raw: String) -> AttributedString {
        let attributed = InlineMarkdownCache.attributedString(for: raw, cacheable: cacheable) ?? AttributedString(raw)
        return references.sources.isEmpty
            ? ReadingReferences.sanitizingLinks(in: attributed)
            : references.linkingMarkers(in: attributed)
    }
}

private extension UIContentSizeCategory {
    init(_ size: DynamicTypeSize) {
        switch size {
        case .xSmall: self = .extraSmall
        case .small: self = .small
        case .medium: self = .medium
        case .large: self = .large
        case .xLarge: self = .extraLarge
        case .xxLarge: self = .extraExtraLarge
        case .xxxLarge: self = .extraExtraExtraLarge
        case .accessibility1: self = .accessibilityMedium
        case .accessibility2: self = .accessibilityLarge
        case .accessibility3: self = .accessibilityExtraLarge
        case .accessibility4: self = .accessibilityExtraExtraLarge
        case .accessibility5: self = .accessibilityExtraExtraExtraLarge
        @unknown default: self = .large
        }
    }
}
