import SwiftUI

/// Top-level Markdown composition view rendering parsed blocks with citation routing,
/// text selection, and streaming incremental block caching.
struct MarkdownContentView: View {
    let text: String
    var isStreaming: Bool = false
    var textScale: CGFloat = 1
    var references = ReadingReferences()
    var onOpenCitation: ((ReadingCitation) -> Void)?
    var replySelection: ReplySelectionContext? = nil
    @Environment(\.openURL) private var openURL
    @State private var preferences = AppPreferences.shared
    @ScaledMetric(relativeTo: .body) private var baseBodySize: CGFloat = 17

    var body: some View {
        let blocks = isStreaming ? MarkdownBlockParser.parseStreaming(text) : MarkdownBlockParser.parseCached(text)
        let lastIndex = blocks.count - 1
        let effectiveBodySize = baseBodySize * preferences.fontScale * textScale
        let useSerif = preferences.literarySerifBody
        VStack(alignment: .leading, spacing: 11) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockView(
                    block: block,
                    isStreaming: isStreaming && index == lastIndex,
                    bodySize: effectiveBodySize,
                    useSerif: useSerif
                )
                .equatable()
            }
        }
        .textSelection(.enabled)
        .environment(\.replySelection, replySelection)
        .environment(\.readingReferences, references)
        .environment(\.openURL, OpenURLAction { url in
            if url.scheme?.lowercased() == ReadingReferences.linkScheme {
                guard let onOpenCitation, let source = references.source(for: url) else { return .discarded }
                onOpenCitation(source)
                return .handled
            }
            guard ReadingReferences.isAllowedExternalLink(url) else { return .discarded }
            openURL(url)
            return .handled
        })
    }
}
