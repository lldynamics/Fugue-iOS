import SwiftUI

struct MarkdownTable: Equatable {
    enum Alignment: Equatable {
        case leading, center, trailing

        var textAlignment: TextAlignment {
            switch self {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }

        var frameAlignment: SwiftUI.Alignment {
            switch self {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }
    }

    var header: [String]
    var alignments: [Alignment]
    var rows: [[String]]

    var columnCount: Int {
        rows.reduce(header.count) { max($0, $1.count) }
    }

    func alignment(of column: Int) -> Alignment {
        column < alignments.count ? alignments[column] : .leading
    }

    func estimatedColumnWidths(minWidth: CGFloat = 44, maxWidth: CGFloat = 240, pointSize: CGFloat = 15) -> [CGFloat] {
        // Leave room for semibold headers and digits next to full-width characters.
        let narrow = pointSize * 0.64
        let wide = pointSize * 1.08
        var widths = Array(repeating: min(minWidth, maxWidth), count: columnCount)
        func measure(_ row: [String]) {
            for (column, cell) in row.enumerated() where widths[column] < maxWidth {
                var width: CGFloat = 0
                for scalar in cell.unicodeScalars {
                    width += scalar.value > 0x2E7F ? wide : narrow
                    if width >= maxWidth { break }
                }
                widths[column] = min(maxWidth, max(widths[column], ceil(width)))
            }
        }
        measure(header)
        for row in rows { measure(row) }
        return widths
    }

    /// Only literal words and numbers bypass inline parsing. Punctuation can
    /// introduce links, citation markers, escapes, formatting or math.
    static func isPlainCell(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0 == " " || CharacterSet.alphanumerics.contains($0) }
    }

    func toTSV() -> String {
        ([header] + rows).map { row in
            row.map { value in
                let flat = value.components(separatedBy: .newlines).joined(separator: " ").replacingOccurrences(of: "\t", with: " ")
                if let first = flat.trimmingCharacters(in: .whitespaces).first, "=+-@".contains(first), Double(flat) == nil {
                    return "'" + flat
                }
                return flat
            }.joined(separator: "\t")
        }.joined(separator: "\n")
    }
}

enum MarkdownBlock: Equatable {
    case heading(Int, String)
    case paragraph(String)
    case codeBlock(language: String, code: String)
    case tablePreview(lines: [String], preview: String)
    case mathBlock(String)
    case table(MarkdownTable)
    case blockquote(String)
    case listItem(marker: String, content: String, level: Int)
    case divider
}

enum InlineMathSegment: Equatable {
    case text(String)
    case math(String, display: Bool)
}
