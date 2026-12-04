import SwiftUI

struct MarkdownTableView: View {
    let table: MarkdownTable
    var cacheable: Bool = true

    var body: some View {
        let widths = table.estimatedColumnWidths()
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "tablecells")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                MarkdownCopyButton(text: table.toTSV(), idleTitle: String(localized: "复制表格"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04))

            Divider().opacity(0.5)

            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    row(table.header, widths: widths, isHeader: true)
                        .background(Color.primary.opacity(0.06))
                    ForEach(Array(table.rows.enumerated()), id: \.offset) { index, cells in
                        Divider().opacity(0.5)
                        row(cells, widths: widths, isHeader: false)
                            .background(index.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.025))
                    }
                }
            }
        }
        .markdownCardStyle()
    }

    private func row(_ cells: [String], widths: [CGFloat], isHeader: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(widths.indices, id: \.self) { column in
                let text = column < cells.count ? cells[column] : ""
                let alignment = table.alignment(of: column)
                InlineMarkdownText(raw: text, cacheable: cacheable)
                    .font(isHeader ? .subheadline.weight(.semibold) : .subheadline)
                    .multilineTextAlignment(alignment.textAlignment)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: widths[column], alignment: alignment.frameAlignment)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                if column < widths.count - 1 {
                    Divider().opacity(0.5)
                }
            }
        }
    }
}
