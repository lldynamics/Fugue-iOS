import SwiftUI
import WebKit
import UIKit

struct ArtifactPreviewSheet: View {
    let language: String
    let code: String
    @Environment(\.dismiss) private var dismiss
    @State private var showSource = false
    @State private var exporter = ArtifactExportController()
    @State private var renderedHTML: String?
    @State private var highlightedSource: AttributedString?

    var body: some View {
        let normalizedLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        NavigationStack {
            ZStack {
                // The first WebKit navigation must load the document. An empty
                // placeholder can consume the pending navigation before it arrives.
                if let renderedHTML {
                    SandboxedArtifactWebView(
                        html: renderedHTML,
                        allowsJavaScript: ArtifactDocumentBuilder.allowsJavaScript(for: language),
                        exportHandle: exporter.webViewHandle
                    )
                    .opacity(showSource ? 0 : 1)
                    .allowsHitTesting(!showSource)
                    .accessibilityHidden(showSource)
                }

                if showSource {
                    ScrollView([.horizontal, .vertical]) {
                        Text(highlightedSource ?? AttributedString(code))
                            .font(.footnote.monospaced())
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .background(DS.Surface.card)
                } else if exporter.webViewHandle.loadFailed {
                    ArtifactSandboxFallbackView()
                } else if !exporter.webViewHandle.isReady {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                }
            }
            .artifactExportPresentation(exporter)
            .navigationTitle(language.uppercased())
            .navigationBarTitleDisplayMode(.inline)
            .task(id: "\(normalizedLang)|\(code)") {
                renderedHTML = ArtifactDocumentBuilder.htmlDocument(language: language, code: code)
                if showSource && highlightedSource == nil {
                    highlightedSource = SyntaxHighlighter.highlight(code: code, language: language, cacheable: true)
                }
                exporter.prepareSVGExport(language: language, code: code)
            }
            .onChange(of: showSource) { _, isSource in
                if isSource && highlightedSource == nil {
                    highlightedSource = SyntaxHighlighter.highlight(code: code, language: language, cacheable: true)
                }
            }
            .onDisappear { exporter.cleanup() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    Picker("视图", selection: $showSource) {
                        Text("预览").tag(false)
                        Text("源码").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 140)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if exporter.webViewHandle.isReady || exporter.svgExportURL != nil {
                        Menu {
                            if exporter.webViewHandle.isReady {
                                Button {
                                    exporter.exportPNG()
                                } label: {
                                    Label("导出 PNG 图片", systemImage: "photo")
                                }
                            }
                            if normalizedLang == "mermaid" || exporter.svgExportURL != nil {
                                Button {
                                    exporter.exportSVG(normalizedLang: normalizedLang)
                                } label: {
                                    Label("导出 SVG 矢量图", systemImage: "doc.richtext")
                                }
                            }
                        } label: {
                            if exporter.isExporting {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        .disabled(exporter.isExporting)
                        .accessibilityLabel("导出图表")
                    }
                }
            }
        }
        .presentationSizing(.page)
    }
}
