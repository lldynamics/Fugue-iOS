import SwiftUI
import UIKit

struct CodeBlockCard: View {
    let language: String
    let code: String
    var cacheable: Bool = true

    @Environment(\.openDockedArtifact) private var dockAction
    @Environment(\.openDetachedArtifactWindow) private var openDetachedArtifactWindow
    @State private var showLineNumbers = AppPreferences.shared.codeDefaultLineNumbers
    @State private var isExpanded = false
    @State private var showArtifactPreview = false
    @State private var showInlinePreview = false

    private var openDockedArtifact: (@MainActor (DockedArtifactPayload) -> Void)? {
        guard let dockAction, dockAction.availability.fits else { return nil }
        return dockAction.open
    }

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
                        DS.Motion.withAccessibleAnimation(.snappy(duration: 0.2)) {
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

                MarkdownCopyButton(text: code, idleTitle: String(localized: "复制代码"))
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
        .markdownCardStyle()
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
