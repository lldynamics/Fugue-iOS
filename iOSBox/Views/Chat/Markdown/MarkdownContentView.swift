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
            // A finished paragraph needs no collection diff. Keep streaming blocks
            // in the same ForEach as new paragraphs arrive.
            if !isStreaming, blocks.count == 1, case .paragraph = blocks[0] {
                MarkdownBlockView(block: blocks[0], bodySize: effectiveBodySize, useSerif: useSerif)
                    .equatable()
            } else {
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

/// Prepare only the nearby, finished replies in the current iPad timeline window.
/// The worker receives strings, never SwiftData objects or live streaming buffers.
enum MarkdownHistoryPreparation {
    @MainActor
    static func sources(in entries: ArraySlice<ChatMessage>, through anchor: UUID?) -> [String] {
        let end = anchor.flatMap { id in entries.firstIndex { $0.id == id } }.map { $0 + 1 } ?? entries.endIndex
        var sources: [String] = []
        for message in entries[..<end].suffix(24).reversed() where message.role == .assistant && !message.isStreaming {
            let text = message.content
            guard text.utf8.count <= 32_768,
                  text.contains("$$") || text.contains("\\[") || text.contains("```") || text.contains("~~~") || text.contains("|") && text.contains("---") else { continue }
            sources.append(text)
            if sources.count == 4 { break }
        }
        return sources
    }

    static func prepare(_ sources: [String], bodySize: CGFloat, colorScheme: ColorScheme) async {
        guard !sources.isEmpty, !Task.isCancelled else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask(priority: .utility) {
                var remaining = 8
                for source in sources {
                    guard !Task.isCancelled, remaining > 0 else { return }
                    for block in MarkdownBlockParser.parseCached(source) {
                        guard !Task.isCancelled, remaining > 0 else { return }
                        switch block {
                        case .mathBlock(let tex):
                            _ = MathRenderer.render(latex: tex, fontSize: max(15, bodySize * 1.12),
                                                    colorScheme: colorScheme, displayStyle: true)
                        case .codeBlock(let language, let code):
                            let visible = CodeBlockLines(code).collapsedCode
                            guard visible.utf8.count <= 8_192 else { continue }
                            _ = SyntaxHighlighter.highlight(code: visible, language: language)
                        default:
                            continue
                        }
                        remaining -= 1
                    }
                }
            }
        }
    }
}
