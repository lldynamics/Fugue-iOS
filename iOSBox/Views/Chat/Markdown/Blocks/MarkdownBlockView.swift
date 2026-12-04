import SwiftUI

struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock
    var isStreaming: Bool = false
    var bodySize: CGFloat = 17
    var useSerif: Bool = true

    var body: some View {
        let bodyFont = DS.Typography.prose(size: bodySize, serif: useSerif)
        switch block {
        case .heading(let level, let content):
            InlineMarkdownText(raw: content, cacheable: !isStreaming, size: headingSize(level), serif: useSerif, weight: .bold)
                .font(DS.Typography.prose(size: headingSize(level), serif: useSerif))
                .fontWeight(.bold)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, level == 1 ? 7 : 4)
                .accessibilityAddTraits(.isHeader)

        case .paragraph(let content):
            InlineMarkdownText(raw: content, cacheable: !isStreaming, size: bodySize, serif: useSerif, spacing: useSerif ? 5.5 : 4)
                .font(bodyFont)
                .lineSpacing(useSerif ? 5.5 : 4)
                .fixedSize(horizontal: false, vertical: true)

        case .codeBlock(let language, let code):
            CodeBlockCard(language: language, code: code, cacheable: !isStreaming)

        case .mathBlock(let tex):
            MathBlockCard(tex: tex, isStreaming: isStreaming, fontSize: max(15, bodySize * 1.12))

        case .table(let table):
            MarkdownTableView(table: table, cacheable: !isStreaming)

        case .blockquote(let content):
            InlineMarkdownText(raw: content, cacheable: !isStreaming, size: max(13, bodySize - 0.5), serif: useSerif, spacing: 4, color: .secondaryLabel)
                .font(DS.Typography.prose(size: max(13, bodySize - 0.5), serif: useSerif))
                .foregroundStyle(.secondary)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 13)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.accentColor.opacity(0.75))
                        .frame(width: 3)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

        case .listItem(let marker, let content, let level):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker)
                    .font(.system(size: bodySize).monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                InlineMarkdownText(raw: content, cacheable: !isStreaming, size: bodySize, serif: useSerif, spacing: useSerif ? 4.5 : 3)
                    .font(bodyFont)
                    .lineSpacing(useSerif ? 4.5 : 3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(level) * 18)

        case .divider:
            Divider()
                .overlay(DS.Surface.hairline)
                .padding(.vertical, 4)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return bodySize * 1.24
        case 2: return bodySize * 1.12
        default: return bodySize * 1.03
        }
    }
}
