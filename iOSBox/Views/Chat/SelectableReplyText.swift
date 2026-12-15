import SwiftUI
import UIKit
import FugueLLM

@MainActor
final class ReplyTextSelection {
    weak var activeView: UITextView?

    var text: String? {
        guard let view = activeView, let range = view.selectedTextRange, !range.isEmpty else { return nil }
        return view.text(in: range)
    }
}

struct ReplySelectionContext {
    let selection: ReplyTextSelection
    let quote: (String) -> Void
}

extension EnvironmentValues {
    @Entry var replyTextReserve: ReplyTextReserve? = nil
}

/// Owned by one timeline. Only unused, empty views are held here. Once a
/// paragraph takes a view, its text, selection and delegate stay with that row.
@MainActor
final class ReplyTextReserve {
    private var views: [UITextView] = []
    private(set) var hasPrepared = false

    func prepare() async {
        // Spread one screen of blank views over idle time after the initial scroll.
        for _ in views.count..<4 {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            guard !Task.isCancelled, views.count < 4 else { return }
            views.append(SelectableReplyText.makeBlankView())
            hasPrepared = true
        }
    }

    func take() -> UITextView? { views.popLast() }
}

struct SelectableReplyText: UIViewRepresentable {
    let content: AttributedString
    let size: CGFloat
    let serif: Bool
    let lineSpacing: CGFloat
    var weight: UIFont.Weight = .regular
    var color: UIColor = .label
    let followUp: ReplySelectionContext
    @Environment(\.openURL) private var openURL
    @Environment(\.replyTextReserve) private var reserve

    init(_ content: AttributedString, size: CGFloat, serif: Bool, lineSpacing: CGFloat,
         weight: UIFont.Weight, color: UIColor, followUp: ReplySelectionContext) {
        self.content = content
        self.size = size
        self.serif = serif
        self.lineSpacing = lineSpacing
        self.weight = weight
        self.color = color
        self.followUp = followUp
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = reserve?.take() ?? Self.makeBlankView()
        view.delegate = context.coordinator
        return view
    }

    fileprivate static func makeBlankView() -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.isEditable = false
        view.isScrollEnabled = false
        // The timeline scrolls this paragraph and supplies its safe-area insets.
        view.showsVerticalScrollIndicator = false
        view.showsHorizontalScrollIndicator = false
        view.automaticallyAdjustsScrollIndicatorInsets = false
        view.contentInsetAdjustmentBehavior = .never
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityIdentifier = "reply.paragraph"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let previous = context.coordinator.parent
        context.coordinator.parent = self
        guard view.attributedText.length == 0 || previous.content != content || previous.size != size ||
                previous.serif != serif || previous.lineSpacing != lineSpacing || previous.weight != weight ||
                previous.color != color else { return }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        let descriptor = serif ? (base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor) : base.fontDescriptor
        let styled = NSMutableAttributedString()
        for run in content.runs {
            let intent = run.inlinePresentationIntent ?? []
            let font = intent.contains(.code) ? UIFont.monospacedSystemFont(ofSize: size, weight: weight) : UIFont(descriptor: descriptor, size: size)
            var traits = font.fontDescriptor.symbolicTraits
            if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
            if intent.contains(.emphasized) { traits.insert(.traitItalic) }
            let renderedFont = font.fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: size) } ?? font
            var attributes: [NSAttributedString.Key: Any] = [.font: renderedFont, .foregroundColor: color, .paragraphStyle: paragraph]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let url = run.link,
               url.scheme?.lowercased() == ReadingReferences.linkScheme || ReadingReferences.isAllowedExternalLink(url) {
                attributes[.link] = url
            }
            styled.append(NSAttributedString(string: String(content[run.range].characters), attributes: attributes))
        }
        context.coordinator.replaceText(styled, in: view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return context.coordinator.measuredSize(of: uiView, width: width)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: SelectableReplyText
        private var measuredTraits: UITraitCollection?
        private var sizes: [(width: CGFloat, size: CGSize)] = []

        init(_ parent: SelectableReplyText) { self.parent = parent }

        func replaceText(_ text: NSAttributedString, in view: UITextView) {
            sizes.removeAll(keepingCapacity: true)
            view.attributedText = text
        }

        // SwiftUI can propose the same widths repeatedly during split-view layout.
        // Keep measurements local to this read-only paragraph, never across replies.
        func measuredSize(of uiView: UITextView, width: CGFloat) -> CGSize {
            let traits = uiView.traitCollection
            if measuredTraits != traits {
                measuredTraits = traits
                sizes.removeAll(keepingCapacity: true)
            }
            if let hit = sizes.first(where: { $0.width == width }) { return hit.size }
            let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
            if sizes.count == 4 { sizes.removeFirst() }
            sizes.append((width, size))
            return size
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            if textView.selectedRange.length > 0 {
                parent.followUp.selection.activeView = textView
            } else if parent.followUp.selection.activeView === textView {
                parent.followUp.selection.activeView = nil
            }
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard range.length > 0, let selected = Range(range, in: textView.text) else { return nil }
            let quote = String(textView.text[selected])
            let followUp = UIAction(title: String(localized: "追问"), image: UIImage(systemName: "quote.opening")) { [weak self] _ in
                self?.parent.followUp.quote(quote)
            }
            return UIMenu(children: [followUp] + suggestedActions)
        }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content else { return defaultAction }
            guard url.scheme?.lowercased() == ReadingReferences.linkScheme || ReadingReferences.isAllowedExternalLink(url) else {
                return nil
            }
            return UIAction { [weak self] _ in self?.parent.openURL(url) }
        }

        func textView(
            _ textView: UITextView,
            menuConfigurationFor textItem: UITextItem,
            defaultMenu: UIMenu
        ) -> UITextItem.MenuConfiguration? {
            if case .link(let url) = textItem.content {
                guard ReadingReferences.isAllowedExternalLink(url) else {
                    return nil
                }
            }
            return .init(menu: defaultMenu)
        }
    }
}
