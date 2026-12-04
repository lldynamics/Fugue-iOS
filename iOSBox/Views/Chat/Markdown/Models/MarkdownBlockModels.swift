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
        max(header.count, rows.map(\.count).max() ?? 0)
    }

    func alignment(of column: Int) -> Alignment {
        column < alignments.count ? alignments[column] : .leading
    }

    func estimatedColumnWidths(minWidth: CGFloat = 44, maxWidth: CGFloat = 240) -> [CGFloat] {
        (0..<columnCount).map { column in
            let cells = ([header] + rows).compactMap { column < $0.count ? $0[column] : nil }
            let widest = cells.map(Self.estimatedWidth).max() ?? minWidth
            return min(max(widest, minWidth), maxWidth)
        }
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

    private static func estimatedWidth(_ text: String) -> CGFloat {
        text.unicodeScalars.reduce(0) { width, scalar in
            width + (scalar.value > 0x2E7F ? 16 : 8.5)
        }
    }
}

enum MarkdownBlock: Equatable {
    case heading(Int, String)
    case paragraph(String)
    case codeBlock(language: String, code: String)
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
