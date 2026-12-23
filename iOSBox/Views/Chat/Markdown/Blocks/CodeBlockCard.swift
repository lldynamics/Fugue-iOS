import SwiftUI
import UIKit

struct CodeBlockDisplayOptions {
    var wrapLines = false
    private var numbersRequested: Bool

    init(showLineNumbers: Bool) {
        numbersRequested = showLineNumbers
    }

    var showsLineNumbers: Bool { numbersRequested && !wrapLines }

    mutating func toggleLineNumbers() {
        // Toggle the visible state, even when wrapping temporarily hides numbers.
        numbersRequested = !showsLineNumbers
        wrapLines = false
    }
}

struct CodeBlockCard: View {
    static let lineNumberColor = DS.Surface.inputHint
    let language: String
    let code: String
    var cacheable: Bool = true

    @Environment(\.openDockedArtifact) private var dockAction
    @Environment(\.activeDockedSource) private var activeDockedSource
    @State private var showsDockedSource = false

    private var isDockedHere: Bool {
        activeDockedSource?.language == language && activeDockedSource?.code == code
    }
    @Environment(\.openDetachedArtifactWindow) private var openDetachedArtifactWindow
    @State private var display = CodeBlockDisplayOptions(showLineNumbers: AppPreferences.shared.codeDefaultLineNumbers)
    @State private var isExpanded = false
    @State private var showArtifactPreview = false
    @State private var showInlinePreview = false

    private var openDockedArtifact: (@MainActor (DockedArtifactPayload) -> Void)? {
        guard let dockAction, dockAction.availability.fits else { return nil }
        return dockAction.open
    }

    var copyButton: MarkdownCopyButton {
        MarkdownCopyButton(text: self.code, idleTitle: String(localized: "复制代码"))
    }

    var body: some View {
        let showLineNumbers = display.showsLineNumbers
        let wrapLines = display.wrapLines
        let lines = cacheable || showLineNumbers ? CodeBlockLines(code) : nil
        let isLongCode = cacheable && lines?.isLong == true
        let collapsed = isLongCode && !isExpanded
        let displayCode = collapsed ? (lines?.collapsedCode ?? code) : code
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                Text(language.isEmpty ? "code" : language.lowercased())
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .lineLimit(1)
                    .draggable(code)

                if ArtifactDocumentBuilder.isPreviewable(language: language) && cacheable {
                    if isDockedHere {
                        Button { showsDockedSource.toggle() } label: {
                            MarkdownChromeChip(
                                icon: "chevron.left.forwardslash.chevron.right",
                                title: showsDockedSource ? String(localized: "收起") : String(localized: "源码")
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(showsDockedSource ? "artifact.source.expanded" : "artifact.source.collapsed")
                    } else {
                        Button {
                            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.2)) {
                                showInlinePreview.toggle()
                            }
                        } label: {
                            MarkdownChromeChip(
                                icon: showInlinePreview ? "chevron.left.forwardslash.chevron.right" : "eye.fill",
                                title: showInlinePreview ? String(localized: "源码") : String(localized: "内嵌预览"),
                                foreground: DS.Surface.inkSecondary,
                                fill: DS.Surface.card
                            )
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }

                    Button {
                        if let openDockedArtifact {
                            openDockedArtifact(DockedArtifactPayload(language: language, code: code))
                        } else {
                            showArtifactPreview = true
                        }
                    } label: {
                        MarkdownChromeChip(
                            icon: openDockedArtifact != nil ? "sidebar.right" : "arrow.up.left.and.arrow.down.right",
                            title: String(localized: "预览")
                        )
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }

                Spacer(minLength: 0)

                Button {
                    display.wrapLines.toggle()
                } label: {
                    MarkdownChromeChip(
                        icon: "arrow.turn.down.left",
                        foreground: wrapLines ? DS.AccentTheme.graphite.solidForeground : DS.Surface.inkSecondary,
                        fill: wrapLines ? DS.AccentTheme.graphite.solidFill : DS.Surface.card
                    )
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("自动换行")
                .accessibilityIdentifier("codeBlock.wrapLines")
                .accessibilityAddTraits(wrapLines ? .isSelected : [])

                Button {
                    display.toggleLineNumbers()
                } label: {
                    MarkdownChromeChip(
                        icon: showLineNumbers ? "list.number" : "number",
                        foreground: showLineNumbers ? DS.AccentTheme.graphite.solidForeground : DS.Surface.inkSecondary,
                        fill: showLineNumbers ? DS.AccentTheme.graphite.solidFill : DS.Surface.card
                    )
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("显示行号")
                .accessibilityAddTraits(showLineNumbers ? .isSelected : [])

                copyButton
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .background(Color.primary.opacity(0.05))
            .contextMenu {
                Button {
                    UIPasteboard.general.string = code
                    AppPreferences.shared.triggerLightHaptic()
                } label: {
                    Label("复制代码", systemImage: "doc.on.doc")
                }
                Button {
                    display.wrapLines.toggle()
                } label: {
                    Label(wrapLines ? String(localized: "取消自动换行") : String(localized: "开启自动换行"),
                          systemImage: "arrow.turn.down.left")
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

            if isDockedHere && !showsDockedSource {
                EmptyView()
            } else if showInlinePreview && !isDockedHere && ArtifactDocumentBuilder.isPreviewable(language: language) && cacheable {
                LimitedInlineArtifactPreview(language: language, code: code)
            } else {
                if wrapLines {
                    HighlightedCode(code: displayCode, language: language, cacheable: cacheable)
                        .textSelection(.enabled)
                        .font(.footnote.monospaced())
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(12)
                } else {
                    MarkdownHorizontalScroll {
                        HStack(alignment: .top, spacing: 10) {
                            if showLineNumbers, let lines {
                                let visibleCount = collapsed ? CodeBlockLines.previewCount : lines.count
                                Text((1...visibleCount).map(String.init).joined(separator: "\n"))
                                    .foregroundStyle(Self.lineNumberColor)
                                    .multilineTextAlignment(.trailing)
                                    .padding(.trailing, 8)
                                    .overlay(alignment: .trailing) {
                                        DS.Surface.strongBorder.frame(width: 1).accessibilityHidden(true)
                                    }
                            }

                            HighlightedCode(code: displayCode, language: language, cacheable: cacheable)
                                .textSelection(.enabled)
                        }
                        .font(.footnote.monospaced())
                        .lineSpacing(3)
                        .padding(12)
                    }
                }

                if isLongCode, let lines {
                    Divider().opacity(0.4)
                    Button {
                        DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.2)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            Text(isExpanded
                                 ? String(localized: "收起代码（共 \(lines.count) 行）")
                                 : String(localized: "展开全部代码（共 \(lines.count) 行）"))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DS.AccentTheme.graphite.readableText)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                        .background(Color.primary.opacity(0.03))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }
            }
        }
        .markdownCardStyle()
        .onAppear {
            if ArtifactDocumentBuilder.isPreviewable(language: language) {
                ArtifactContentRuleListProvider.prewarm()
            }
        }
        .onChange(of: isDockedHere) { _, _ in showsDockedSource = false }
        .sheet(isPresented: $showArtifactPreview) {
            ArtifactPreviewSheet(language: language, code: code)
        }
    }
}

/// Count line breaks without allocating and joining every line of a collapsed fence.
struct CodeBlockLines {
    static let previewCount = 20
    let count: Int
    private let code: String
    private let previewEnd: String.UTF8View.Index?

    init(_ code: String) {
        self.code = code
        let bytes = code.utf8
        var count = 1
        var end: String.UTF8View.Index?
        for index in bytes.indices where bytes[index] == 10 {
            if count == Self.previewCount { end = index }
            count += 1
        }
        self.count = count
        self.previewEnd = end
    }

    var isLong: Bool { count > 30 }

    var collapsedCode: String {
        guard isLong, let previewEnd else { return code }
        return String(decoding: code.utf8[..<previewEnd], as: UTF8.self)
    }
}

private struct HighlightedCode: View {
    let code: String
    let language: String
    let cacheable: Bool

    private struct Input: Equatable, Sendable {
        let code: String
        let language: String
        let cacheable: Bool
    }

    @State private var result: (Input, AttributedString)?

    var body: some View {
        let input = Input(code: code, language: language, cacheable: cacheable)
        Group {
            if let result, result.0 == input { Text(result.1) }
            else { Text(verbatim: code) }
        }
        .task(id: input) {
            guard input.cacheable || input.code.utf8.count <= 1_200 else { return }
            let highlighted = await Task.detached(priority: .userInitiated) {
                SyntaxHighlighter.highlight(code: input.code, language: input.language, cacheable: input.cacheable)
            }.value
            if !Task.isCancelled { result = (input, highlighted) }
        }
    }
}
