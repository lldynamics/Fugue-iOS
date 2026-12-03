import SwiftUI
import UIKit

private struct ReadingReferencesKey: EnvironmentKey {
    static let defaultValue = ReadingReferences()
}

private extension EnvironmentValues {
    @Entry var replySelection: ReplySelectionContext? = nil

    var readingReferences: ReadingReferences {
        get { self[ReadingReferencesKey.self] }
        set { self[ReadingReferencesKey.self] = newValue }
    }
}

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

private struct MarkdownBlockView: View, Equatable {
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

enum InlineMarkdownCache {
    private nonisolated(unsafe) static let cache: NSCache<NSString, HighlightedBox> = {
        let c = NSCache<NSString, HighlightedBox>()
        c.countLimit = 512
        return c
    }()

    static let maximumCachedLength = 16_000

    static func attributedString(for raw: String, cacheable: Bool = true) -> AttributedString? {
        if cacheable && raw.count <= maximumCachedLength {
            let key = raw as NSString
            if let hit = cache.object(forKey: key) {
                return hit.value
            }
            guard let parsed = try? AttributedString(
                markdown: raw,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ) else {
                return nil
            }
            cache.setObject(HighlightedBox(parsed), forKey: key)
            return parsed
        }
        return try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
    }

    static func clear() {
        cache.removeAllObjects()
    }
}

private struct InlineMarkdownText: View {
    let raw: String
    var cacheable: Bool = true
    var size: CGFloat?
    var serif = false
    var spacing: CGFloat = 0
    var weight: UIFont.Weight = .regular
    var color: UIColor = .label
    @Environment(\.replySelection) private var selection
    @Environment(\.readingReferences) private var references
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var mathRevision = 0

    private var effectiveMathFontSize: CGFloat {
        if let size { return size }
        let base = UIFont.preferredFont(
            forTextStyle: .body,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        ).pointSize
        return base * AppPreferences.shared.fontScale
    }

    var body: some View {
        let segments = InlineMathParser.split(raw)
        if segments.count == 1, case .text(let only) = segments[0] {
            let attributed = attributedText(only)
            if attributed.runs.count == 1, let url = attributed.runs.first?.link, references.source(for: url) != nil {
                Link(destination: url) { Text(verbatim: String(attributed.characters)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .textSelection(.disabled)
            } else if let size, let selection, !(attributed.runs.count == 1 && attributed.runs.first?.link != nil) {
                SelectableReplyText(attributed, size: size, serif: serif, lineSpacing: spacing,
                                    weight: weight, color: color, followUp: selection)
            } else { Text(attributed) }
        } else {
            let mathSize = effectiveMathFontSize
            let missingFormulas: [(String, Bool)] = cacheable
                ? segments.compactMap { segment in
                    guard case .math(let tex, let display) = segment else { return nil }
                    return MathRenderer.cached(
                        latex: tex,
                        fontSize: mathSize,
                        colorScheme: colorScheme,
                        displayStyle: display
                    ) == nil ? (tex, display) : nil
                }
                : []
            let taskKey = "\(raw)|\(mathSize)|\(colorScheme == .dark ? "d" : "l")|\(cacheable)"
            let _ = mathRevision
            composedText(segments, fontSize: mathSize)
                .task(id: taskKey) {
                    guard !missingFormulas.isEmpty else { return }
                    let scheme = colorScheme
                    await Task.detached(priority: .userInitiated) {
                        for (tex, display) in missingFormulas {
                            if Task.isCancelled { return }
                            _ = MathRenderer.render(
                                latex: tex,
                                fontSize: mathSize,
                                colorScheme: scheme,
                                displayStyle: display
                            )
                        }
                    }.value
                    guard !Task.isCancelled else { return }
                    mathRevision &+= 1
                }
        }
    }

    private func composedText(_ segments: [InlineMathSegment], fontSize: CGFloat) -> Text {
        return segments.reduce(Text(verbatim: "")) { partial, segment in
            switch segment {
            case .text(let text):
                return partial + markdownText(text)
            case .math(let tex, let display):
                if cacheable,
                   let hit = MathRenderer.cached(latex: tex, fontSize: fontSize, colorScheme: colorScheme, displayStyle: display),
                   let rendered = hit {
                    return partial + Text(Image(uiImage: rendered.image)).baselineOffset(-rendered.descent)
                }
                return partial + Text(verbatim: display ? "$$\(tex)$$" : "$\(tex)$")
            }
        }
    }

    private func markdownText(_ raw: String) -> Text {
        Text(attributedText(raw))
    }

    private func attributedText(_ raw: String) -> AttributedString {
        let attributed = InlineMarkdownCache.attributedString(for: raw, cacheable: cacheable) ?? AttributedString(raw)
        return references.sources.isEmpty
            ? ReadingReferences.sanitizingLinks(in: attributed)
            : references.linkingMarkers(in: attributed)
    }
}

private extension UIContentSizeCategory {
    init(_ size: DynamicTypeSize) {
        switch size {
        case .xSmall: self = .extraSmall
        case .small: self = .small
        case .medium: self = .medium
        case .large: self = .large
        case .xLarge: self = .extraLarge
        case .xxLarge: self = .extraExtraLarge
        case .xxxLarge: self = .extraExtraExtraLarge
        case .accessibility1: self = .accessibilityMedium
        case .accessibility2: self = .accessibilityLarge
        case .accessibility3: self = .accessibilityExtraLarge
        case .accessibility4: self = .accessibilityExtraExtraLarge
        case .accessibility5: self = .accessibilityExtraExtraExtraLarge
        @unknown default: self = .large
        }
    }
}

// MARK: - Cards

private struct CopyButton: View {
    let text: String
    let idleTitle: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.easeInOut(duration: 0.2)) {
                copied = true
            }
            Task {
                try? await Task.sleep(for: .seconds(1.8))
                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        copied = false
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                Text(copied ? String(localized: "已复制") : idleTitle)
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(copied ? .green : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}

private struct CardHeader: View {
    let title: String
    let copyText: String
    let copyTitle: String

    var body: some View {
        HStack {
            Text(title)
                .font(.caption.monospaced().weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            CopyButton(text: copyText, idleTitle: copyTitle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.05))
    }
}

private struct CodeBlockCard: View {
    let language: String
    let code: String
    var cacheable: Bool = true

    @Environment(\.openDockedArtifact) private var openDockedArtifact
    @Environment(\.openDetachedArtifactWindow) private var openDetachedArtifactWindow
    @State private var showLineNumbers = AppPreferences.shared.codeDefaultLineNumbers
    @State private var isExpanded = false
    @State private var showArtifactPreview = false
    @State private var showInlinePreview = false

    private var lines: [String] {
        code.components(separatedBy: "\n")
    }

    private var isLongCode: Bool {
        cacheable && lines.count > 30
    }

    private var displayCode: String {
        if isLongCode && !isExpanded {
            return lines.prefix(20).joined(separator: "\n")
        }
        return code
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language.lowercased())
                    .font(.caption.monospaced().weight(.medium))
                    .foregroundStyle(.secondary)
                    .draggable(code)

                if ArtifactDocumentBuilder.isPreviewable(language: language) && cacheable {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            showInlinePreview.toggle()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: showInlinePreview ? "chevron.left.forwardslash.chevron.right" : "eye.fill")
                            Text(showInlinePreview ? String(localized: "源码") : String(localized: "内嵌预览"))
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)

                    Button {
                        if let openDockedArtifact {
                            openDockedArtifact(DockedArtifactPayload(language: language, code: code))
                        } else {
                            showArtifactPreview = true
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: openDockedArtifact != nil ? "sidebar.right" : "arrow.up.left.and.arrow.down.right")
                            Text("预览")
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }

                Spacer()

                Button {
                    showLineNumbers.toggle()
                } label: {
                    Image(systemName: showLineNumbers ? "list.number" : "number")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(showLineNumbers ? Color.accentColor : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("显示行号")

                CopyButton(text: code, idleTitle: String(localized: "复制代码"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.05))
            .contextMenu {
                Button {
                    UIPasteboard.general.string = code
                } label: {
                    Label("复制代码", systemImage: "doc.on.doc")
                }
                if ArtifactDocumentBuilder.isPreviewable(language: language) && cacheable {
                    if let openDockedArtifact {
                        Button {
                            openDockedArtifact(DockedArtifactPayload(language: language, code: code))
                        } label: {
                            Label("右侧分栏预览", systemImage: "sidebar.right")
                        }
                    }
                    if let openDetachedArtifactWindow {
                        Button {
                            openDetachedArtifactWindow.open(DockedArtifactPayload(language: language, code: code))
                        } label: {
                            Label("在新窗口预览", systemImage: "uiwindow.split.2x1")
                        }
                    }
                    Button {
                        showArtifactPreview = true
                    } label: {
                        Label("全屏预览", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                }
            }

            Divider().opacity(0.4)

            if showInlinePreview && ArtifactDocumentBuilder.isPreviewable(language: language) && cacheable {
                LimitedInlineArtifactPreview(language: language, code: code)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(alignment: .top, spacing: 10) {
                        if showLineNumbers {
                            let visibleLines = isLongCode && !isExpanded ? Array(lines.prefix(20)) : lines
                            Text((1...max(1, visibleLines.count)).map(String.init).joined(separator: "\n"))
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.trailing)
                                .lineSpacing(3)
                        }

                        Text(SyntaxHighlighter.highlight(code: displayCode, language: language, cacheable: cacheable))
                            .font(.footnote.monospaced())
                            .lineSpacing(3)
                            .textSelection(.enabled)
                    }
                    .padding(12)
                }

                if isLongCode {
                    Divider().opacity(0.4)
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            Text(isExpanded
                                 ? String(localized: "收起代码（共 \(lines.count) 行）")
                                 : String(localized: "展开全部代码（共 \(lines.count) 行）"))
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.03))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }
            }
        }
        .cardStyle()
        .onAppear {
            if ArtifactDocumentBuilder.isPreviewable(language: language) {
                ArtifactContentRuleListProvider.prewarm()
            }
        }
        .sheet(isPresented: $showArtifactPreview) {
            ArtifactPreviewSheet(language: language, code: code)
        }
    }
}

private struct MathBlockCard: View {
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
            CardHeader(title: String(localized: "公式 · LaTeX"), copyText: tex, copyTitle: String(localized: "复制公式"))
            Divider().opacity(0.4)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: tex)
                    .font(.callout.monospaced())
                    .padding(12)
                    .textSelection(.enabled)
            }
        }
        .cardStyle()
        .accessibilityLabel(String(localized: "公式：\(tex)"))
    }
}

private struct MarkdownTableView: View {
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
                CopyButton(text: table.toTSV(), idleTitle: String(localized: "复制表格"))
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
        .cardStyle()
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

private extension View {
    func cardStyle() -> some View {
        self
            .background(DS.Surface.subtle)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
            )
    }
}

// MARK: - Block Model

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

// MARK: - Block Parser

private final class CachedBlocksBox: NSObject {
    let blocks: [MarkdownBlock]
    init(_ blocks: [MarkdownBlock]) { self.blocks = blocks }
}

private struct StreamingPrefixEntry {
    var committedPrefix: String
    var committedBlocks: [MarkdownBlock]
    var remainingTableCells: Int
}

private final class StreamingPrefixCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [StreamingPrefixEntry] = []
    private let maxEntries = 8

    func matchLongestPrefix(for source: String) -> StreamingPrefixEntry? {
        lock.lock()
        defer { lock.unlock() }
        var best: StreamingPrefixEntry?
        for entry in entries where source.count >= entry.committedPrefix.count && source.hasPrefix(entry.committedPrefix) {
            if best == nil || entry.committedPrefix.count > best!.committedPrefix.count {
                best = entry
            }
        }
        return best
    }

    func store(_ entry: StreamingPrefixEntry) {
        guard !entry.committedPrefix.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if let idx = entries.firstIndex(where: { entry.committedPrefix.hasPrefix($0.committedPrefix) }) {
            if entry.committedPrefix.count > entries[idx].committedPrefix.count {
                entries[idx] = entry
            }
            return
        }
        if entries.count >= maxEntries {
            entries.removeFirst()
        }
        entries.append(entry)
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}

enum MarkdownBlockParser {
    private nonisolated(unsafe) static let parseCache: NSCache<NSString, CachedBlocksBox> = {
        let c = NSCache<NSString, CachedBlocksBox>()
        c.countLimit = 256
        return c
    }()

    private static let streamingCache = StreamingPrefixCache()
    static let streamingIncrementalThreshold = 320

    static func resetStreamingCache() {
        streamingCache.clear()
    }

    static func parseCached(_ source: String) -> [MarkdownBlock] {
        guard !source.isEmpty else { return [] }
        let key = source as NSString
        if let hit = parseCache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = parse(source)
        parseCache.setObject(CachedBlocksBox(parsed), forKey: key)
        return parsed
    }

    /// Incrementally parses a growing streaming Markdown string by caching closed prefix blocks
    /// and re-parsing only the active trailing slice on each token flush. Guaranteed to produce
    /// the exact same `[MarkdownBlock]` output as `parse(_:)`.
    static func parseStreaming(_ source: String) -> [MarkdownBlock] {
        guard !source.isEmpty else { return [] }
        guard source.count >= streamingIncrementalThreshold else {
            return parse(source)
        }

        if let cached = streamingCache.matchLongestPrefix(for: source) {
            let tailStart = source.index(source.startIndex, offsetBy: cached.committedPrefix.count)
            let tail = String(source[tailStart...])
            let result = parseWithCheckpoint(tail, initialRemainingTableCells: cached.remainingTableCells)
            if let cpEnd = result.checkpointEndIndex, cpEnd > tail.startIndex {
                let newPrefix = cached.committedPrefix + String(tail[..<cpEnd])
                var mergedCommitted = cached.committedBlocks
                mergedCommitted.append(contentsOf: result.blocks.prefix(result.checkpointBlockCount))
                streamingCache.store(StreamingPrefixEntry(
                    committedPrefix: newPrefix,
                    committedBlocks: mergedCommitted,
                    remainingTableCells: result.checkpointRemainingTableCells
                ))
            }
            if result.blocks.isEmpty {
                return cached.committedBlocks
            }
            var combined = cached.committedBlocks
            combined.reserveCapacity(cached.committedBlocks.count + result.blocks.count)
            combined.append(contentsOf: result.blocks)
            return combined
        }

        let result = parseWithCheckpoint(source, initialRemainingTableCells: 2_048)
        if let cpEnd = result.checkpointEndIndex, cpEnd > source.startIndex {
            streamingCache.store(StreamingPrefixEntry(
                committedPrefix: String(source[..<cpEnd]),
                committedBlocks: Array(result.blocks.prefix(result.checkpointBlockCount)),
                remainingTableCells: result.checkpointRemainingTableCells
            ))
        }
        return result.blocks
    }

    private struct CheckpointParseResult {
        let blocks: [MarkdownBlock]
        let checkpointEndIndex: String.Index?
        let checkpointBlockCount: Int
        let checkpointRemainingTableCells: Int
    }

    private static func splitLinesWithNextStarts(_ source: String) -> [(text: String, nextStart: String.Index)] {
        var entries: [(String, String.Index)] = []
        var start = source.startIndex
        var idx = start
        let scalars = source.unicodeScalars
        while idx < scalars.endIndex {
            if scalars[idx] == "\n" {
                let next = scalars.index(after: idx)
                entries.append((String(source[start..<idx]), next))
                start = next
                idx = next
            } else {
                idx = scalars.index(after: idx)
            }
        }
        entries.append((String(source[start..<source.endIndex]), source.endIndex))
        return entries
    }

    private static func parseWithCheckpoint(
        _ source: String,
        initialRemainingTableCells: Int
    ) -> CheckpointParseResult {
        guard !source.isEmpty else {
            return CheckpointParseResult(
                blocks: [],
                checkpointEndIndex: nil,
                checkpointBlockCount: 0,
                checkpointRemainingTableCells: initialRemainingTableCells
            )
        }
        let lineEntries = splitLinesWithNextStarts(source)
        let lines = lineEntries.map(\.text)
        var blocks: [MarkdownBlock] = []
        var paragraphBuffer: [String] = []
        var quoteBuffer: [String] = []
        var index = 0
        var remainingTableCells = initialRemainingTableCells

        var checkpointEndIndex: String.Index?
        var checkpointBlockCount = 0
        var checkpointRemainingTableCells = initialRemainingTableCells

        func flushQuote() {
            guard !quoteBuffer.isEmpty else { return }
            blocks.append(.blockquote(quoteBuffer.joined(separator: "\n")))
            quoteBuffer.removeAll(keepingCapacity: true)
        }

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            blocks.append(.paragraph(paragraphBuffer.joined(separator: "\n")))
            paragraphBuffer.removeAll()
        }

        func isLastBlockBlockquote() -> Bool {
            if case .blockquote = blocks.last { return true }
            return false
        }

        while index < lines.count {
            if index > 0 && paragraphBuffer.isEmpty && quoteBuffer.isEmpty && !blocks.isEmpty && !isLastBlockBlockquote() {
                let prevLine = lines[index - 1]
                let safeFromTableLookahead = (index + 1 < lines.count)
                    || prevLine.trimmingCharacters(in: .whitespaces).isEmpty
                    || !prevLine.contains("|")
                if safeFromTableLookahead {
                    checkpointEndIndex = lineEntries[index - 1].nextStart
                    checkpointBlockCount = blocks.count
                    checkpointRemainingTableCells = remainingTableCells
                }
            }

            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let fence = fenceMarker(trimmed) {
                flushQuote()
                flushParagraph()
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(.codeBlock(language: language, code: codeLines.joined(separator: "\n")))
                index += 1
                continue
            }

            if let math = parseMathBlock(lines: lines, from: index) {
                flushQuote()
                flushParagraph()
                blocks.append(.mathBlock(math.tex))
                index = math.nextIndex
                continue
            }

            if let table = parseTable(lines: lines, from: index, remainingCells: remainingTableCells) {
                flushQuote()
                flushParagraph()
                blocks.append(table.block)
                remainingTableCells -= table.cellCount
                index = table.nextIndex
                continue
            }

            index += 1

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushQuote()
                flushParagraph()
                blocks.append(.divider)
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushQuote()
                flushParagraph()
                blocks.append(.heading(heading.level, heading.text))
                continue
            }

            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushParagraph()
                let quoteBody = trimmed.count > 2 ? String(trimmed.dropFirst(2)) : ""
                quoteBuffer.append(quoteBody)
                continue
            }

            let level = indentLevel(of: line)
            flushQuote()

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                flushParagraph()
                var body = String(trimmed.dropFirst(2))
                var marker = level == 0 ? "•" : "◦"
                if body.hasPrefix("[ ] ") {
                    marker = "☐"
                    body = String(body.dropFirst(4))
                } else if body.lowercased().hasPrefix("[x] ") {
                    marker = "☑"
                    body = String(body.dropFirst(4))
                }
                blocks.append(.listItem(marker: marker, content: body, level: level))
                continue
            }

            if let orderedMatch = parseOrderedList(trimmed) {
                flushParagraph()
                blocks.append(.listItem(marker: orderedMatch.marker, content: orderedMatch.body, level: level))
                continue
            }

            paragraphBuffer.append(line)
        }

        flushQuote()
        flushParagraph()
        return CheckpointParseResult(
            blocks: blocks,
            checkpointEndIndex: checkpointEndIndex,
            checkpointBlockCount: checkpointBlockCount,
            checkpointRemainingTableCells: checkpointRemainingTableCells
        )
    }

    static func parse(_ source: String) -> [MarkdownBlock] {
        parseWithCheckpoint(source, initialRemainingTableCells: 2_048).blocks
    }

    private static func fenceMarker(_ trimmed: String) -> String? {
        if trimmed.hasPrefix("```") { return "```" }
        if trimmed.hasPrefix("~~~") { return "~~~" }
        return nil
    }

    private static func indentLevel(of line: String) -> Int {
        var width = 0
        for char in line {
            if char == " " { width += 1 } else if char == "\t" { width += 4 } else { break }
        }
        return min(width / 2, 4)
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix(while: { $0 == "#" })
        let level = hashes.count
        guard (1...6).contains(level) else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " else { return nil }
        return (level, String(rest.dropFirst()))
    }

    private static func parseOrderedList(_ trimmed: String) -> (marker: String, body: String)? {
        guard let dotIdx = trimmed.firstIndex(where: { $0 == "." || $0 == ")" }) else { return nil }
        let prefix = trimmed[..<dotIdx]
        guard !prefix.isEmpty, prefix.count <= 3, prefix.allSatisfy(\.isNumber) else { return nil }
        let afterDot = trimmed.index(after: dotIdx)
        guard afterDot < trimmed.endIndex, trimmed[afterDot] == " " else { return nil }
        let bodyStart = trimmed.index(after: afterDot)
        return ("\(prefix).", String(trimmed[bodyStart...]))
    }

    // MARK: Math

    private static func parseMathBlock(lines: [String], from start: Int) -> (tex: String, nextIndex: Int)? {
        let first = lines[start].trimmingCharacters(in: .whitespaces)
        let delimiters: [(open: String, close: String)] = [("$$", "$$"), ("\\[", "\\]")]

        for (open, close) in delimiters where first.hasPrefix(open) {
            let afterOpen = String(first.dropFirst(open.count))
            if afterOpen.hasSuffix(close), afterOpen.count >= close.count {
                let tex = String(afterOpen.dropLast(close.count)).trimmingCharacters(in: .whitespaces)
                if !tex.isEmpty { return (tex, start + 1) }
            }
            var body: [String] = afterOpen.trimmingCharacters(in: .whitespaces).isEmpty ? [] : [afterOpen]
            var index = start + 1
            var bytes = afterOpen.utf8.count
            while index < lines.count && index - start <= 128 {
                bytes += lines[index].utf8.count + 1
                guard bytes <= 8000 else { return nil }
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                if trimmed.hasSuffix(close) {
                    let lastPart = String(trimmed.dropLast(close.count))
                    if !lastPart.trimmingCharacters(in: .whitespaces).isEmpty { body.append(lastPart) }
                    return (body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), index + 1)
                }
                body.append(lines[index])
                index += 1
            }
            if afterOpen.trimmingCharacters(in: .whitespaces).isEmpty {
                return (body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), index)
            }
        }
        return nil
    }

    // MARK: Tables

    private static let maximumTableColumns = 24

    private static func parseTable(lines: [String], from start: Int, remainingCells: Int)
        -> (block: MarkdownBlock, nextIndex: Int, cellCount: Int)? {
        guard start + 1 < lines.count else { return nil }
        let headerLine = lines[start].trimmingCharacters(in: .whitespaces)
        guard headerLine.contains("|"),
              let alignments = parseDelimiterRow(lines[start + 1].trimmingCharacters(in: .whitespaces)) else {
            return nil
        }
        let header = splitRow(headerLine)
        guard header.count == alignments.count, header.count >= 1 else { return nil }

        var rows: [[String]] = []
        var columns = header.count
        var oversized = columns > maximumTableColumns || columns > remainingCells
        var index = start + 2
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed.contains("|") else { break }
            if !oversized {
                let row = splitRow(trimmed)
                columns = max(columns, row.count)
                oversized = columns > maximumTableColumns || rows.count >= 128 || columns * (rows.count + 2) > remainingCells
                if !oversized { rows.append(row) }
            }
            index += 1
        }
        if oversized {
            var preview = ""
            for line in lines[start..<index] {
                let remaining = 16_000 - preview.utf8.count
                guard remaining > 1 else { break }
                preview += String(decoding: line.utf8.prefix(remaining - 1), as: UTF8.self) + "\n"
            }
            return (.codeBlock(language: "", code: preview), index, 0)
        }
        return (.table(MarkdownTable(header: header, alignments: alignments, rows: rows)), index, columns * (rows.count + 1))
    }

    private static func parseDelimiterRow(_ line: String) -> [MarkdownTable.Alignment]? {
        guard line.contains("-") else { return nil }
        let cells = splitRow(line)
        guard !cells.isEmpty else { return nil }
        var result: [MarkdownTable.Alignment] = []
        for cell in cells {
            let starts = cell.hasPrefix(":")
            let ends = cell.hasSuffix(":")
            let dashes = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard dashes.count >= 1, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            result.append(starts && ends ? .center : (ends ? .trailing : .leading))
        }
        return result
    }

    private static func splitRow(_ line: String) -> [String] {
        var content = Substring(line)
        if content.hasPrefix("|") { content = content.dropFirst() }
        if content.hasSuffix("|") && !content.hasSuffix("\\|") { content = content.dropLast() }

        var cells: [String] = []
        var current = ""
        var escaping = false
        for char in content {
            if escaping {
                current.append(char == "|" ? "|" : "\\\(char)")
                escaping = false
            } else if char == "\\" {
                escaping = true
            } else if char == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                if cells.count > maximumTableColumns { return cells }
                current = ""
            } else {
                current.append(char)
            }
        }
        if escaping { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }
}

// MARK: - Syntax Highlighter (with LRU Cache)

private final class HighlightedBox: NSObject {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
}

enum SyntaxHighlighter {
    private nonisolated(unsafe) static let cache: NSCache<NSString, HighlightedBox> = {
        let c = NSCache<NSString, HighlightedBox>()
        c.countLimit = 180
        return c
    }()

    private static let keywords: Set<String> = [
        "func", "let", "var", "struct", "class", "enum", "protocol", "extension", "import",
        "return", "if", "else", "switch", "case", "default", "break", "continue", "for", "while",
        "in", "guard", "async", "await", "try", "catch", "throw", "throws", "defer", "do",
        "private", "public", "internal", "fileprivate", "open", "static", "final", "override",
        "def", "from", "as", "with", "yield", "lambda", "pass", "raise", "const", "function",
        "export", "interface", "type", "true", "false", "nil", "null", "None", "self", "Self",
        "super", "init", "some", "any", "View", "fn", "pub", "mut", "impl", "match", "use",
        "SELECT", "FROM", "WHERE", "INSERT", "INTO", "UPDATE", "DELETE", "CREATE", "TABLE", "JOIN"
    ]

    private static let wordRegex = try? NSRegularExpression(pattern: "\\b[A-Za-z_][A-Za-z0-9_]*\\b")
    private static let numberRegex = try? NSRegularExpression(pattern: "\\b\\d+(?:\\.\\d+)?\\b")
    private static let stringRegex = try? NSRegularExpression(
        pattern: "\"(?:[^\"\\\\\\n]|\\\\.)*\"|'(?:[^'\\\\\\n]|\\\\.)*'"
    )
    private static let commentRegex = try? NSRegularExpression(
        pattern: "//.*$|(?:^|(?<=\\s))#(?=\\s|$).*$",
        options: [.anchorsMatchLines]
    )

    private static let stringForegroundColor = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.94, green: 0.56, blue: 0.40, alpha: 1.0)
            : UIColor(red: 0.72, green: 0.24, blue: 0.11, alpha: 1.0)
    })

    private static let plainTextLanguages: Set<String> = [
        "txt", "text", "plain", "plaintext", "md", "markdown", "log", "csv", "tsv", "diff", "patch"
    ]

    private static let dataFormatLanguages: Set<String> = [
        "json", "jsonc", "json5", "yaml", "yml", "toml", "xml", "plist", "ini", "env"
    ]

    private static let jsonLiteralKeywords: Set<String> = ["true", "false", "null"]

    static func highlight(code: String, language: String = "", cacheable: Bool = true) -> AttributedString {
        guard code.count < 40_000 else { return AttributedString(code) }
        let normalizedLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if plainTextLanguages.contains(normalizedLang) {
            return AttributedString(code)
        }
        // Defer expensive multi-pass regex & AttributedString range conversion on large trailing blocks
        // while tokens are actively streaming; full highlighting runs as soon as the fence closes.
        if !cacheable && code.count > 1_200 {
            return AttributedString(code)
        }
        let cacheKey = "\(normalizedLang)|\(code)" as NSString
        if cacheable, let hit = cache.object(forKey: cacheKey) {
            return hit.value
        }

        var result = AttributedString(code)
        let nsString = code as NSString
        let fullRange = NSRange(location: 0, length: nsString.length)

        let stringRanges = stringRegex?.matches(in: code, range: fullRange).map(\.range) ?? []
        let isDataFormat = dataFormatLanguages.contains(normalizedLang)
        let commentRanges: [NSRange]
        if normalizedLang == "json" {
            commentRanges = []
        } else {
            commentRanges = commentRegex?.matches(in: code, range: fullRange).map(\.range).filter { range in
                !containsLocation(range.location, inSortedRanges: stringRanges)
            } ?? []
        }

        if let numberRegex {
            for match in numberRegex.matches(in: code, range: fullRange) {
                let inside = containsLocation(match.range.location, inSortedRanges: stringRanges)
                    || containsLocation(match.range.location, inSortedRanges: commentRanges)
                if !inside, let swiftRange = Range(match.range, in: result) {
                    result[swiftRange].foregroundColor = .blue
                }
            }
        }

        let activeKeywords = isDataFormat ? jsonLiteralKeywords : keywords
        if let wordRegex {
            for match in wordRegex.matches(in: code, range: fullRange) {
                let word = nsString.substring(with: match.range)
                guard activeKeywords.contains(word) else { continue }
                let inside = containsLocation(match.range.location, inSortedRanges: stringRanges)
                    || containsLocation(match.range.location, inSortedRanges: commentRanges)
                if !inside, let swiftRange = Range(match.range, in: result) {
                    result[swiftRange].foregroundColor = .purple
                }
            }
        }

        for range in stringRanges {
            if let swiftRange = Range(range, in: result) {
                result[swiftRange].foregroundColor = stringForegroundColor
            }
        }

        for range in commentRanges {
            if let swiftRange = Range(range, in: result) {
                result[swiftRange].foregroundColor = .secondary
            }
        }

        if cacheable {
            cache.setObject(HighlightedBox(result), forKey: cacheKey)
        }
        return result
    }

    private static func containsLocation(_ location: Int, inSortedRanges ranges: [NSRange]) -> Bool {
        var low = 0
        var high = ranges.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let r = ranges[mid]
            if location < r.location {
                high = mid - 1
            } else if location >= r.location + r.length {
                low = mid + 1
            } else {
                return true
            }
        }
        return false
    }
}
