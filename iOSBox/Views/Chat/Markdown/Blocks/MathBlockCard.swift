import SwiftUI
import UIKit

struct MathBlockCard: View {
    let tex: String
    var isStreaming: Bool = false
    var fontSize: CGFloat = 19
    @Environment(\.colorScheme) private var colorScheme
    @State private var asyncRendered: MathRenderer.Rendered?
    @State private var asyncKey = ""

    private var renderKey: String {
        "\(tex)|\(fontSize)|\(colorScheme == .dark ? "d" : "l")|\(isStreaming)"
    }

    private var resolvedRendered: MathRenderer.Rendered? {
        guard !isStreaming else { return nil }
        if let hit = MathRenderer.cached(latex: tex, fontSize: fontSize, colorScheme: colorScheme, displayStyle: true) {
            return hit
        }
        return asyncKey == renderKey ? asyncRendered : nil
    }

    var body: some View {
        Group {
            if let rendered = resolvedRendered {
                ScrollView(.horizontal, showsIndicators: false) {
                    Image(uiImage: rendered.image)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 2)
                }
                .contextMenu {
                    Button {
                        UIPasteboard.general.string = tex
                    } label: {
                        Label("复制 LaTeX 源码", systemImage: "doc.on.doc")
                    }
                }
                .accessibilityElement()
                .accessibilityLabel(String(localized: "公式：\(tex)"))
            } else {
                sourceCard
            }
        }
        .task(id: renderKey) {
            guard !isStreaming else { return }
            if MathRenderer.cached(latex: tex, fontSize: fontSize, colorScheme: colorScheme, displayStyle: true) != nil {
                return
            }
            let key = renderKey
            let rendered = await MathRenderer.renderAsync(
                latex: tex,
                fontSize: fontSize,
                colorScheme: colorScheme,
                displayStyle: true
            )
            guard !Task.isCancelled else { return }
            asyncKey = key
            asyncRendered = rendered
        }
    }

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            MarkdownCardHeader(title: String(localized: "公式 · LaTeX"), copyText: tex, copyTitle: String(localized: "复制公式"))
            Divider().opacity(0.4)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: tex)
                    .font(.callout.monospaced())
                    .padding(12)
                    .textSelection(.enabled)
            }
        }
        .markdownCardStyle()
        .accessibilityLabel(String(localized: "公式：\(tex)"))
    }
}
