import CoreText
import Foundation
import SwiftUI
import UIKit

enum MessageExportBlock: Equatable {
    case heading(level: Int, text: String)
    case codeBlock(language: String, code: String)
    case quote(text: String)
    case bullet(marker: String, text: String)
    case divider
    case paragraph(text: String)
}

enum MessageExportRenderer {
    static let pageRect = CGRect(x: 0, y: 0, width: 595, height: 842)
    static let shareCardCharacterCap = 3600
    static let pdfTraitCollection = UITraitCollection(userInterfaceStyle: .light)

    static func pdfColor(_ color: UIColor) -> UIColor {
        color.resolvedColor(with: pdfTraitCollection)
    }

    static func parseBlocks(from markdown: String) -> [MessageExportBlock] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MessageExportBlock] = []
        var paragraphBuffer: [String] = []
        var quoteBuffer: [String] = []
        var index = 0

        func flushParagraph() {
            let joined = paragraphBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.paragraph(text: cleanInline(joined)))
            }
            paragraphBuffer.removeAll()
        }

        func flushQuote() {
            let joined = quoteBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.quote(text: cleanInline(joined)))
            }
            quoteBuffer.removeAll()
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph()
                flushQuote()
                let fence = trimmed.hasPrefix("```") ? "```" : "~~~"
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index]
                    if candidate.trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                        index += 1
                        break
                    }
                    codeLines.append(candidate)
                    index += 1
                }
                blocks.append(.codeBlock(language: lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                flushQuote()
                index += 1
                continue
            }

            if isDivider(trimmed) {
                flushParagraph()
                flushQuote()
                blocks.append(.divider)
                index += 1
                continue
            }

            if let (level, text) = parseHeading(trimmed) {
                flushParagraph()
                flushQuote()
                blocks.append(.heading(level: level, text: cleanInline(text)))
                index += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var body = String(trimmed.dropFirst())
                if body.hasPrefix(" ") { body.removeFirst() }
                quoteBuffer.append(body)
                index += 1
                continue
            } else if !quoteBuffer.isEmpty {
                flushQuote()
            }

            if let (marker, body) = parseBullet(trimmed) {
                flushParagraph()
                blocks.append(.bullet(marker: marker, text: cleanInline(body)))
                index += 1
                continue
            }

            paragraphBuffer.append(line)
            index += 1
        }

        flushParagraph()
        flushQuote()
        return blocks
    }

    static func makePDFData(
        title: String,
        speaker: String,
        date: Date = Date(),
        markdown: String
    ) -> Data {
        let blocks = parseBlocks(from: markdown)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)

        let marginX: CGFloat = 44
        let topMargin: CGFloat = 44
        let bottomLimit: CGFloat = pageRect.height - 48
        let contentWidth: CGFloat = pageRect.width - marginX * 2
        let dateText = formatExportDate(date)

        return renderer.pdfData { ctx in
            pdfTraitCollection.performAsCurrent {
                var pageNumber = 0
                var cursorY: CGFloat = topMargin

                func beginPageOnly() {
                    if pageNumber > 0 {
                        drawFooter(pageNumber: pageNumber, marginX: marginX, contentWidth: contentWidth)
                    }
                    ctx.beginPage()
                    pageNumber += 1
                }

                func ensureSpace(_ height: CGFloat) {
                    if cursorY + height > bottomLimit && cursorY > topMargin + 8 {
                        beginPageOnly()
                        cursorY = topMargin
                    }
                }

                beginPageOnly()
                cursorY = topMargin

                // Header Block
                let titleText = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? String(localized: "夜奔 · 对话记录")
                    : title
                let titleAttr = pdfAttributed(titleText, font: .systemFont(ofSize: 18, weight: .bold), color: pdfColor(.label))
                drawSingleBlock(titleAttr, x: marginX, width: contentWidth, cursorY: &cursorY, bottomSpacing: 4)

                let subtitleParts = [speaker.trimmingCharacters(in: .whitespacesAndNewlines), dateText].filter { !$0.isEmpty }
                if !subtitleParts.isEmpty {
                    let subAttr = pdfAttributed(subtitleParts.joined(separator: "  ·  "), font: .systemFont(ofSize: 10.5, weight: .medium), color: pdfColor(.secondaryLabel))
                    drawSingleBlock(subAttr, x: marginX, width: contentWidth, cursorY: &cursorY, bottomSpacing: 8)
                }

                drawRule(in: ctx.cgContext, x: marginX, y: cursorY, width: contentWidth, lineWidth: 0.75)
                cursorY += 14

                for block in blocks {
                    switch block {
                    case .heading(let level, let text):
                        let size: CGFloat = level == 1 ? 15.5 : (level == 2 ? 13.8 : 12.2)
                        let attr = pdfAttributed(text, font: .systemFont(ofSize: size, weight: .bold), color: pdfColor(.label), lineSpacing: 3)
                        ensureSpace(measureHeight(attr, width: contentWidth) + 8)
                        cursorY += 4
                        drawSingleBlock(attr, x: marginX, width: contentWidth, cursorY: &cursorY, bottomSpacing: 6)

                    case .paragraph(let text):
                        let attr = pdfAttributed(text, font: .systemFont(ofSize: 11.5), color: pdfColor(.label), lineSpacing: 4)
                        drawPaginatedText(attr, in: ctx.cgContext, startX: marginX, width: contentWidth,
                                          cursorY: &cursorY, topMargin: topMargin,
                                          bottomLimit: bottomLimit, newPage: beginPageOnly)
                        cursorY += 8

                    case .bullet(let marker, let text):
                        let indent: CGFloat = 18
                        let markerAttr = pdfAttributed(marker, font: .monospacedDigitSystemFont(ofSize: 11.2, weight: .semibold), color: pdfColor(.secondaryLabel))
                        let bodyAttr = pdfAttributed(text, font: .systemFont(ofSize: 11.5), color: pdfColor(.label), lineSpacing: 3.5)
                        let h = measureHeight(bodyAttr, width: contentWidth - indent)
                        ensureSpace(min(h + 4, 48))
                        markerAttr.draw(at: CGPoint(x: marginX + 2, y: cursorY))
                        drawPaginatedText(bodyAttr, in: ctx.cgContext, startX: marginX + indent, width: contentWidth - indent,
                                          cursorY: &cursorY, topMargin: topMargin,
                                          bottomLimit: bottomLimit, newPage: beginPageOnly)
                        cursorY += 5

                    case .quote(let text):
                        let padX: CGFloat = 12
                        let padY: CGFloat = 8
                        let innerWidth = contentWidth - padX - 8
                        let attr = pdfAttributed(text, font: .systemFont(ofSize: 11), color: pdfColor(.secondaryLabel), lineSpacing: 3.5)
                        let textHeight = measureHeight(attr, width: innerWidth)
                        let totalHeight = textHeight + padY * 2
                        if totalHeight <= (bottomLimit - topMargin) {
                            ensureSpace(totalHeight + 6)
                            let box = CGRect(x: marginX, y: cursorY, width: contentWidth, height: totalHeight)
                            ctx.cgContext.saveGState()
                            pdfColor(.secondarySystemFill).setFill()
                            UIBezierPath(roundedRect: box, cornerRadius: 6).fill()
                            pdfColor(.systemBlue).withAlphaComponent(0.7).setFill()
                            UIBezierPath(roundedRect: CGRect(x: marginX, y: cursorY, width: 3.5, height: totalHeight), cornerRadius: 1.75).fill()
                            ctx.cgContext.restoreGState()
                            attr.draw(with: CGRect(x: marginX + padX, y: cursorY + padY, width: innerWidth, height: textHeight),
                                      options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                            cursorY += totalHeight + 8
                        } else {
                            drawPaginatedText(attr, in: ctx.cgContext, startX: marginX + padX, width: innerWidth,
                                              cursorY: &cursorY, topMargin: topMargin,
                                              bottomLimit: bottomLimit, newPage: beginPageOnly)
                            cursorY += 8
                        }

                    case .codeBlock(let language, let code):
                        let pad: CGFloat = 10
                        let headerHeight: CGFloat = language.isEmpty ? 0 : 16
                        let codeAttr = pdfAttributed(code, font: .monospacedSystemFont(ofSize: 9.8, weight: .regular), color: pdfColor(.label), lineSpacing: 2.5)
                        let codeHeight = measureHeight(codeAttr, width: contentWidth - pad * 2)
                        let boxHeight = headerHeight + codeHeight + pad * 2
                        if boxHeight <= (bottomLimit - topMargin) {
                            ensureSpace(boxHeight + 8)
                            let box = CGRect(x: marginX, y: cursorY, width: contentWidth, height: boxHeight)
                            ctx.cgContext.saveGState()
                            pdfColor(.tertiarySystemFill).setFill()
                            UIBezierPath(roundedRect: box, cornerRadius: 7).fill()
                            ctx.cgContext.restoreGState()
                            var textY = cursorY + pad
                            if !language.isEmpty {
                                pdfAttributed(language.uppercased(), font: .monospacedSystemFont(ofSize: 8.5, weight: .semibold), color: pdfColor(.secondaryLabel))
                                    .draw(at: CGPoint(x: marginX + pad, y: textY - 2))
                                textY += headerHeight
                            }
                            codeAttr.draw(with: CGRect(x: marginX + pad, y: textY, width: contentWidth - pad * 2, height: codeHeight),
                                          options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                            cursorY += boxHeight + 8
                        } else {
                            drawPaginatedText(codeAttr, in: ctx.cgContext, startX: marginX + pad, width: contentWidth - pad * 2,
                                              cursorY: &cursorY, topMargin: topMargin,
                                              bottomLimit: bottomLimit, newPage: beginPageOnly)
                            cursorY += 8
                        }

                    case .divider:
                        ensureSpace(14)
                        cursorY += 4
                        drawRule(in: ctx.cgContext, x: marginX, y: cursorY, width: contentWidth, lineWidth: 0.5)
                        cursorY += 10
                    }
                }

                if pageNumber > 0 {
                    drawFooter(pageNumber: pageNumber, marginX: marginX, contentWidth: contentWidth)
                }
            }
        }
    }

    static func writePDFFile(
        title: String,
        speaker: String,
        date: Date = Date(),
        markdown: String
    ) throws -> URL {
        let data = makePDFData(title: title, speaker: speaker, date: date, markdown: markdown)
        return try writeExportFile(data: data, title: title, speaker: speaker, ext: "pdf")
    }

    @MainActor
    static func writeShareCardFile(
        title: String,
        speaker: String,
        date: Date = Date(),
        markdown: String,
        accentHex: String = "#3F6EF6",
        colorScheme: ColorScheme = .light
    ) throws -> URL? {
        let capped = markdown.count > shareCardCharacterCap
            ? String(markdown.prefix(shareCardCharacterCap)) + "\n\n…"
            : markdown
        let blocks = parseBlocks(from: capped)
        guard !blocks.isEmpty else { return nil }

        let cardView = SingleMessageShareCardView(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? String(localized: "夜奔 · 精选回复")
                : title,
            speaker: speaker,
            dateText: formatExportDate(date),
            accentHex: accentHex,
            blocks: blocks
        )
        .environment(\.colorScheme, colorScheme)

        let renderer = ImageRenderer(content: cardView)
        renderer.scale = 2.0
        guard let image = renderer.uiImage, let data = image.pngData() else {
            return nil
        }
        return try writeExportFile(data: data, title: title, speaker: speaker, ext: "png")
    }

    // MARK: - Helpers

    private static func formatExportDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private static func writeExportFile(data: Data, title: String, speaker: String, ext: String) throws -> URL {
        let dir = try ConversationExporter.exportDirectory()
        let base = ConversationExporter.sanitizedFileName(title.isEmpty ? speaker : title, fallback: "Fugue-Export")
        let url = dir.appendingPathComponent("\(base).\(ext)")
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    private static func pdfAttributed(_ text: String, font: UIFont, color: UIColor, lineSpacing: CGFloat? = nil) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if let lineSpacing {
            let para = NSMutableParagraphStyle()
            para.lineSpacing = lineSpacing
            attributes[.paragraphStyle] = para
        }
        return NSAttributedString(string: text, attributes: attributes)
    }

    private static func drawRule(in cgContext: CGContext, x: CGFloat, y: CGFloat, width: CGFloat, lineWidth: CGFloat) {
        cgContext.saveGState()
        cgContext.setStrokeColor(pdfColor(.separator).cgColor)
        cgContext.setLineWidth(lineWidth)
        cgContext.move(to: CGPoint(x: x, y: y))
        cgContext.addLine(to: CGPoint(x: x + width, y: y))
        cgContext.strokePath()
        cgContext.restoreGState()
    }

    private static func drawSingleBlock(_ attr: NSAttributedString, x: CGFloat, width: CGFloat, cursorY: inout CGFloat, bottomSpacing: CGFloat) {
        let height = measureHeight(attr, width: width)
        attr.draw(with: CGRect(x: x, y: cursorY, width: width, height: height),
                  options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        cursorY += height + bottomSpacing
    }

    private static func measureHeight(_ attr: NSAttributedString, width: CGFloat) -> CGFloat {
        guard attr.length > 0 else { return 0 }
        let framesetter = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: attr.length),
            nil,
            CGSize(width: max(40, width), height: .greatestFiniteMagnitude),
            nil
        )
        return ceil(suggested.height)
    }

    private static func drawPaginatedText(
        _ attr: NSAttributedString,
        in cgContext: CGContext,
        startX: CGFloat,
        width: CGFloat,
        cursorY: inout CGFloat,
        topMargin: CGFloat,
        bottomLimit: CGFloat,
        newPage: () -> Void
    ) {
        let totalLength = attr.length
        guard totalLength > 0 else { return }
        let boxWidth = max(40, width)
        let framesetter = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
        var currentIndex = 0

        while currentIndex < totalLength {
            var shouldBreak = false
            autoreleasepool {
                var remaining = bottomLimit - cursorY
                if remaining < 18 {
                    newPage()
                    cursorY = topMargin
                    remaining = bottomLimit - cursorY
                }

                let framePath = CGPath(
                    rect: CGRect(x: 0, y: 0, width: boxWidth, height: remaining),
                    transform: nil
                )
                let frame = CTFramesetterCreateFrame(
                    framesetter,
                    CFRange(location: currentIndex, length: totalLength - currentIndex),
                    framePath,
                    nil
                )
                let visible = CTFrameGetVisibleStringRange(frame)
                if visible.length <= 0 {
                    if cursorY > topMargin + 8 {
                        newPage()
                        cursorY = topMargin
                        return
                    } else {
                        shouldBreak = true
                        return
                    }
                }

                let usedSize = CTFramesetterSuggestFrameSizeWithConstraints(
                    framesetter,
                    visible,
                    nil,
                    CGSize(width: boxWidth, height: remaining + 24),
                    nil
                )
                let frameHeight = min(remaining, max(ceil(usedSize.height), 1))

                cgContext.saveGState()
                cgContext.textMatrix = .identity
                cgContext.translateBy(x: startX, y: cursorY + remaining)
                cgContext.scaleBy(x: 1.0, y: -1.0)
                CTFrameDraw(frame, cgContext)
                cgContext.restoreGState()

                cursorY += frameHeight
                currentIndex = visible.location + visible.length
            }
            if shouldBreak { break }
        }
    }

    private static func drawFooter(pageNumber: Int, marginX: CGFloat, contentWidth: CGFloat) {
        let footer = pdfAttributed(
            String(localized: "夜奔 (Fugue) · 第 \(pageNumber) 页"),
            font: .systemFont(ofSize: 9),
            color: pdfColor(.tertiaryLabel)
        )
        footer.draw(at: CGPoint(x: marginX + contentWidth - footer.size().width, y: pageRect.height - 30))
    }

    private static func parseHeading(_ line: String) -> (Int, String)? {
        var hashes = 0
        for ch in line {
            if ch == "#" { hashes += 1 } else { break }
        }
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return (hashes, String(line.dropFirst(hashes + 1)).trimmingCharacters(in: .whitespaces))
    }

    private static func parseBullet(_ line: String) -> (String, String)? {
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
            return ("•", String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        }
        if let dotIdx = line.firstIndex(of: "."), dotIdx > line.startIndex {
            let prefix = String(line[..<dotIdx])
            let after = line[line.index(after: dotIdx)...]
            if prefix.allSatisfy(\.isNumber), after.first == " " {
                return ("\(prefix).", String(after.dropFirst()).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    private static func isDivider(_ trimmed: String) -> Bool {
        let chars = trimmed.filter { !$0.isWhitespace }
        guard chars.count >= 3 else { return false }
        return chars.allSatisfy { $0 == "-" } || chars.allSatisfy { $0 == "*" } || chars.allSatisfy { $0 == "_" }
    }

    private static func cleanInline(_ raw: String) -> String {
        let formatted = PlainTextFormatter.format(raw)
        return formatted.isEmpty ? raw : formatted
    }
}

private struct SingleMessageShareCardView: View {
    let title: String
    let speaker: String
    let dateText: String
    let accentHex: String
    let blocks: [MessageExportBlock]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let paperBg = isDark
            ? Color(red: 0.067, green: 0.075, blue: 0.094)
            : Color(red: 0.980, green: 0.969, blue: 0.941)
        let subtleBg = isDark
            ? Color(red: 0.102, green: 0.114, blue: 0.141)
            : Color(red: 0.945, green: 0.929, blue: 0.894)
        let vermilion = isDark
            ? Color(red: 0.886, green: 0.494, blue: 0.369)
            : Color(red: 0.737, green: 0.243, blue: 0.141)
        let accent = accentHex.isEmpty ? vermilion : Color(hex: accentHex)
        let border = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)

        VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .center, spacing: 10) {
                FugueSealMark(character: "奔", size: 28, theme: .vermilion)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16.5, weight: .bold, design: .serif))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text([speaker, dateText].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider().overlay(border)

            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .heading(let level, let text):
                        Text(text)
                            .font(.system(size: level == 1 ? 17 : (level == 2 ? 15.5 : 14.5), weight: .bold, design: .serif))
                            .foregroundStyle(.primary)
                            .padding(.top, 2)
                    case .paragraph(let text):
                        Text(text)
                            .font(.system(size: 14.5, design: .serif))
                            .foregroundStyle(.primary)
                            .lineSpacing(5)
                    case .bullet(let marker, let text):
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(marker)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(accent)
                            Text(text)
                                .font(.system(size: 14.5, design: .serif))
                                .foregroundStyle(.primary)
                                .lineSpacing(4.5)
                        }
                    case .quote(let text):
                        cardBlockBox(subtleBg: subtleBg) {
                            HStack(alignment: .top, spacing: 8) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(vermilion.opacity(0.8))
                                    .frame(width: 3)
                                Text(text)
                                    .font(.system(size: 13.5, design: .serif))
                                    .foregroundStyle(.secondary)
                                    .lineSpacing(4)
                            }
                        }
                    case .codeBlock(let language, let code):
                        cardBlockBox(subtleBg: subtleBg, border: border) {
                            VStack(alignment: .leading, spacing: 4) {
                                if !language.isEmpty {
                                    Text(language.uppercased())
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Text(code)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(.primary)
                            }
                        }
                    case .divider:
                        Divider().overlay(border).padding(.vertical, 2)
                    }
                }
            }

            Divider().overlay(border)

            HStack(spacing: 8) {
                FugueSealMark(character: "夜", size: 16, theme: .vermilion)
                Text("夜奔 (Fugue) · 本地直连 AI 书笺")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(24)
        .frame(width: 440, alignment: .leading)
        .background(paperBg)
        .overlay(alignment: .top) {
            Rectangle().fill(vermilion).frame(height: 3.5)
        }
    }

    private func cardBlockBox<Content: View>(subtleBg: Color, border: Color? = nil, @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(subtleBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                if let border {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(border, lineWidth: 1)
                }
            }
    }
}
