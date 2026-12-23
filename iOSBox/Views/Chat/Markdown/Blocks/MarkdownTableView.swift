import SwiftUI
import UIKit

/// Share spare width equally across columns without shrinking a wide table.
struct MarkdownTableColumns {
    static let padding: CGFloat = 10
    let widths: [CGFloat]
    let minimumWidth: CGFloat

    init(widths: [CGFloat], dividerWidth: CGFloat) {
        self.widths = widths
        minimumWidth = widths.reduce(0, +) + CGFloat(widths.count) * 2 * Self.padding
            + CGFloat(max(0, widths.count - 1)) * dividerWidth
    }

    func width(of column: Int, in viewport: CGFloat) -> CGFloat {
        widths[column] + max(0, viewport - minimumWidth) / CGFloat(widths.count)
    }
}

struct MarkdownTableView: View {
    let table: MarkdownTable
    var cacheable: Bool = true
    @ScaledMetric(relativeTo: .subheadline) private var cellSize: CGFloat = 15
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        let widths = table.estimatedColumnWidths(pointSize: cellSize)
        let columns = MarkdownTableColumns(widths: widths, dividerWidth: pixelLength)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "tablecells")
                    .font(.caption2)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .accessibilityHidden(true)
                Text(verbatim: "\(table.rows.count) × \(table.columnCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .accessibilityLabel(Text("\(table.rows.count) 行 \(table.columnCount) 列"))
                Spacer()
                MarkdownCopyButton(text: self.table.toTSV(), idleTitle: String(localized: "复制表格"))
                    .contextMenu {
                        Button {
                            UIPasteboard.general.string = table.toTSV()
                            AppPreferences.shared.triggerLightHaptic()
                        } label: {
                            Label("复制为表格 (TSV)", systemImage: "tablecells")
                        }
                        Button {
                            UIPasteboard.general.string = table.toMarkdown()
                            AppPreferences.shared.triggerLightHaptic()
                        } label: {
                            Label("复制为 Markdown", systemImage: "doc.plaintext")
                        }
                        Button {
                            UIPasteboard.general.string = table.toCSV()
                            AppPreferences.shared.triggerLightHaptic()
                        } label: {
                            Label("复制为 CSV", systemImage: "doc.text")
                        }
                    }
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .background(Color.primary.opacity(0.04))

            Divider().opacity(0.5)

            MarkdownHorizontalScroll {
                VStack(alignment: .leading, spacing: 0) {
                    row(table.header, columns: columns, isHeader: true)
                        .background(Color.primary.opacity(0.09))
                    ForEach(table.rows.indices, id: \.self) { index in
                        Divider().opacity(0.5)
                        row(table.rows[index], columns: columns, isHeader: false)
                            .background(index.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.025))
                    }
                }
            }
        }
        .markdownCardStyle()
    }

    private func row(_ cells: [String], columns: MarkdownTableColumns, isHeader: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(columns.widths.indices, id: \.self) { column in
                let text = column < cells.count ? cells[column] : ""
                let alignment = table.alignment(of: column)
                cellContent(text)
                    .multilineTextAlignment(alignment.textAlignment)
                    .containerRelativeFrame(.horizontal, alignment: alignment.frameAlignment) { viewport, _ in
                        columns.width(of: column, in: viewport)
                    }
                    .padding(.horizontal, MarkdownTableColumns.padding)
                    .padding(.vertical, 7)
                    .accessibilityAddTraits(isHeader ? .isHeader : [])
                if column < columns.widths.count - 1 {
                    Divider().opacity(0.5)
                }
            }
        }
        .font(isHeader ? .subheadline.bold() : .subheadline.monospacedDigit())
        // Measure the tallest cell before letting the vertical dividers fill the row.
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func cellContent(_ text: String) -> some View {
        if MarkdownTable.isPlainCell(text) {
            Text(verbatim: text)
        } else {
            InlineMarkdownText(raw: text, cacheable: cacheable)
        }
    }
}
