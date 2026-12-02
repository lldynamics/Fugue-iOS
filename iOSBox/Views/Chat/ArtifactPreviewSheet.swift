import SwiftUI
import WebKit
import UIKit

struct ArtifactPreviewSheet: View {
    let language: String
    let code: String
    @Environment(\.dismiss) var dismiss
    @State var showSource = false
    @State var webViewHandle = ArtifactWebViewExportHandle()
    @State var snapshotFileURL: URL?
    @State var svgExportURL: URL?
    @State var sharePayload: ArtifactSharePayload?
    @State var isExporting = false

    struct ArtifactSharePayload: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        let normalizedLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        NavigationStack {
            VStack(spacing: 0) {
                if showSource {
                    ScrollView([.horizontal, .vertical]) {
                        Text(SyntaxHighlighter.highlight(code: code, cacheable: true))
                            .font(.footnote.monospaced())
                            .padding(14)
                            .textSelection(.enabled)
                    }
                } else {
                    SandboxedArtifactWebView(
                        html: ArtifactDocumentBuilder.htmlDocument(language: language, code: code),
                        allowsJavaScript: ArtifactDocumentBuilder.allowsJavaScript(for: language),
                        exportHandle: webViewHandle
                    )
                }
            }
            .navigationTitle(language.uppercased())
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if normalizedLang == "svg",
                   let data = ArtifactDocumentBuilder.sanitizedSVG(code).data(using: .utf8) {
                    if let old = svgExportURL {
                        try? FileManager.default.removeItem(at: old)
                    }
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("Fugue-Artifact-\(UUID().uuidString.prefix(8)).svg")
                    try? data.write(to: url, options: [.atomic, .completeFileProtection])
                    svgExportURL = url
                }
            }
            .onDisappear {
                if let snapshotFileURL {
                    try? FileManager.default.removeItem(at: snapshotFileURL)
                }
                if let svgExportURL {
                    try? FileManager.default.removeItem(at: svgExportURL)
                }
            }
            .sheet(item: $sharePayload) { payload in
                ReplyActivityShareSheet(items: [payload.url])
            }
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
                    if webViewHandle.isReady || svgExportURL != nil {
                        Menu {
                            if webViewHandle.isReady {
                                Button {
                                    exportOnDemandPNG()
                                } label: {
                                    Label("导出 PNG 图片", systemImage: "photo")
                                }
                            }
                            if normalizedLang == "mermaid" || svgExportURL != nil {
                                Button {
                                    exportOnDemandSVG(normalizedLang: normalizedLang)
                                } label: {
                                    Label("导出 SVG 矢量图", systemImage: "doc.richtext")
                                }
                            }
                        } label: {
                            if isExporting {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        .disabled(isExporting)
                        .accessibilityLabel("导出图表")
                    }
                }
            }
        }
        .presentationSizing(.page)
    }
}
