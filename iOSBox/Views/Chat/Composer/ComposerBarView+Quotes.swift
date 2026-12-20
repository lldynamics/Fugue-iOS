import SwiftData
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import FuguePersistence

extension ComposerBarView {
    func inlineQuoteRow(_ quoted: String) -> some View {
        quoteBanner(quoted, inline: true)
    }

    func quotedPreviewBanner(_ quoted: String) -> some View {
        quoteBanner(quoted, inline: false)
    }

    private func quoteBanner(_ quoted: String, inline: Bool) -> some View {
        HStack(spacing: 0) {
            if let items = draft.quotedMaterials {
                Button { presentComposerTool(.materials) } label: {
                    Label("组合引用（\(items.count)）", systemImage: "rectangle.stack")
                        .lineLimit(1).frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                }
                .accessibilityIdentifier("chatComposer.quotes")
            } else {
                ComposerQuotePreview(
                    quoted: quoted, origin: draft.quoteOrigin,
                    match: draft.quotePreviewRange, collapsed: draft.hasText
                )
            }
            if let origin = draft.quoteOrigin, let open = onOpenQuoteOrigin {
                Button { open(origin) } label: {
                    Image(systemName: "arrow.up.right.square")
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                }
                .buttonStyle(ComposerPressStyle())
                .accessibilityLabel("查看出处")
                .accessibilityIdentifier("chatComposer.quote.source")
            }
            Button {
                draft.quotedText = nil
                draft.save()
                preferences.triggerSelectionHaptic()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(inline ? .footnote : .caption)
                    .foregroundStyle(.secondary)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ComposerPressStyle())
            .accessibilityLabel("移除引用")
        }
        .padding(.leading, DS.Spacing.md)
        .padding(.vertical, DS.Spacing.xxs)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(theme.tintColor.opacity(0.7))
                .frame(width: 3)
                .padding(.vertical, DS.Spacing.xs)
                .accessibilityHidden(true)
        }
        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        .padding(.horizontal, inline ? DS.Spacing.xs : DS.Spacing.md)
        .padding(.top, inline ? DS.Spacing.xxs : 0)
    }
}

/// Only reorder a known book heading. A draft may contain a bounded excerpt or an
/// annotation, so never substitute the unbounded original for what will be sent.
struct ComposerQuoteSummary {
    let excerpt: String
    let source: String?

    init(quoted: String, origin: QuoteOrigin?) {
        if case .book(let citation) = origin {
            let label = [citation.documentTitle, citation.chapter].filter { !$0.isEmpty }.joined(separator: " · ")
            let savedHeading = "《\(SavedLibraryItem.quoteHeading(label))》"
            for (heading, separator) in [(citation.quoteHeading, "\n"), (savedHeading, " ")] {
                let prefix = heading + separator
                guard quoted.hasPrefix(prefix) else { continue }
                let content = quoted.dropFirst(prefix.count).drop(while: \.isWhitespace)
                if !content.isEmpty {
                    excerpt = String(content)
                    source = heading
                    return
                }
            }
        }
        excerpt = quoted
        source = nil
    }

    var spokenText: String { source.map { excerpt + "\n" + $0 } ?? excerpt }

    /// Start near the search hit, even if preceding paragraphs contain hard line breaks.
    /// A stale range must never produce text from outside the draft or split a grapheme.
    func preview(match: NSRange?, compact: Bool) -> AttributedString {
        func singleLine(_ text: Substring) -> String {
            String(text.map { $0.isNewline ? " " : $0 })
        }
        guard source != nil, let match, match.location >= 0, match.length > 0,
              match.location <= excerpt.utf16.count, match.length <= excerpt.utf16.count - match.location,
              let range = Range(match, in: excerpt),
              let lower = range.lowerBound.samePosition(in: excerpt),
              let upper = range.upperBound.samePosition(in: excerpt)
        else { return AttributedString(singleLine(excerpt[...])) }
        let prefix = excerpt[..<lower].suffix(compact ? 2 : 6)
        let lead = (prefix.startIndex == excerpt.startIndex ? "" : "…") + singleLine(prefix)
        let keyword = singleLine(excerpt[lower..<upper])
        return SearchExcerpt(
            before: lead, match: keyword, after: singleLine(excerpt[upper...]),
            highlightTerms: [keyword]
        ).highlighted
    }
}

private struct ComposerQuotePreview: View {
    let quoted: String
    let origin: QuoteOrigin?
    let match: NSRange?
    let collapsed: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showingQuote = false

    var body: some View {
        let summary = ComposerQuoteSummary(quoted: quoted, origin: origin)
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.preview(match: match, compact: collapsed || typeSize.isAccessibilitySize))
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .lineLimit(collapsed && !typeSize.isAccessibilitySize ? 1 : 2)
                    .accessibilityLabel(Text(verbatim: summary.spokenText))
                    .accessibilityIdentifier("chatComposer.quote")
                if let source = summary.source {
                    Text(verbatim: source)
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { showingQuote = true }

            Button { showingQuote = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.footnote)
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ComposerPressStyle())
            .accessibilityLabel("查看完整引用")
            .accessibilityIdentifier("chatComposer.quote.expand")
        }
        .sheet(isPresented: $showingQuote) {
            NavigationStack {
                ScrollView {
                    Text(verbatim: quoted)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .accessibilityIdentifier("chatComposer.quote.fullText")
                }
                .background(DS.Surface.canvas)
                .navigationTitle("查看完整引用")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showingQuote = false }
                            .accessibilityIdentifier("chatComposer.quote.done")
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
}
