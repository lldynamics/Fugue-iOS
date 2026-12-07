import SwiftUI
import WebKit
import UIKit

@MainActor
@Observable
final class ArtifactWebViewExportHandle {
    @ObservationIgnored weak var webView: WKWebView?
    private(set) var isReady = false
    private(set) var loadFailed = false

    func attach(_ webView: WKWebView) {
        self.webView = webView
    }

    func markReady() {
        loadFailed = false
        isReady = true
    }

    func markFailed() {
        loadFailed = true
    }

    func captureSnapshotPNG() async -> URL? {
        guard let webView else { return nil }
        let image: UIImage? = await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: nil) { img, _ in
                continuation.resume(returning: img)
            }
        }
        guard let data = image?.pngData() else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Fugue-Artifact-\(UUID().uuidString.prefix(8)).png")
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
    }

    func exportMermaidSVG() async -> URL? {
        guard let webView else { return nil }
        let serializerJS = """
        (function() {
          const svg = document.querySelector('svg');
          if (!svg) return '';
          if (!svg.getAttribute('xmlns')) svg.setAttribute('xmlns', 'http://www.w3.org/2000/svg');
          const vb = (svg.getAttribute('viewBox') || '').trim().split(/\\s+/);
          if (vb.length === 4) {
            if (!svg.getAttribute('width')) svg.setAttribute('width', vb[2]);
            if (!svg.getAttribute('height')) svg.setAttribute('height', vb[3]);
          }
          return '<?xml version="1.0" encoding="UTF-8"?>\\n' + new XMLSerializer().serializeToString(svg);
        })();
        """
        let rawSVG: String? = await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(serializerJS, in: nil, in: .defaultClient) { result in
                if case .success(let val) = result {
                    continuation.resume(returning: val as? String)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        guard let rawSVG, rawSVG.contains("<svg") else { return nil }
        let svgMarkup = ArtifactDocumentBuilder.sanitizedSVG(rawSVG)
        guard svgMarkup.contains("<svg"), let data = svgMarkup.data(using: .utf8) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Fugue-Diagram-\(UUID().uuidString.prefix(8)).svg")
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
    }
}

@MainActor
@Observable
final class ArtifactExportController {
    var webViewHandle = ArtifactWebViewExportHandle()
    var sharePayload: ExportSharePayload?
    var isExporting = false
    var exportError: String?
    private(set) var svgExportURL: URL?
    private var svgExportArtifactID: UUID?
    private var snapshotFileURL: URL?
    private var exportTask: Task<Void, Never>?

    func currentSVG(for artifactID: UUID? = nil) -> URL? {
        guard artifactID == nil || svgExportArtifactID == artifactID else { return nil }
        return svgExportURL
    }

    func prepareSVGExport(language: String, code: String, artifactID: UUID? = nil) {
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lang == "svg",
              let data = ArtifactDocumentBuilder.sanitizedSVG(code).data(using: .utf8) else {
            return
        }
        if let old = svgExportURL {
            try? FileManager.default.removeItem(at: old)
            svgExportURL = nil
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Fugue-Artifact-\(UUID().uuidString.prefix(8)).svg")
        if (try? data.write(to: url, options: [.atomic, .completeFileProtection])) != nil {
            svgExportURL = url
            svgExportArtifactID = artifactID
        }
    }

    func cleanup(resetWebView: Bool = false) {
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
        sharePayload = nil
        if let snapshotFileURL {
            try? FileManager.default.removeItem(at: snapshotFileURL)
            self.snapshotFileURL = nil
        }
        if let svgExportURL {
            try? FileManager.default.removeItem(at: svgExportURL)
            self.svgExportURL = nil
        }
        svgExportArtifactID = nil
        if resetWebView {
            webViewHandle = ArtifactWebViewExportHandle()
        }
    }

    func exportPNG() {
        exportTask?.cancel()
        isExporting = true
        exportError = nil
        let handle = webViewHandle
        exportTask = Task {
            defer { if !Task.isCancelled { isExporting = false } }
            if let url = await handle.captureSnapshotPNG() {
                guard !Task.isCancelled, handle === webViewHandle else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                if let old = snapshotFileURL {
                    try? FileManager.default.removeItem(at: old)
                }
                snapshotFileURL = url
                sharePayload = ExportSharePayload(url: url)
            } else if !Task.isCancelled {
                exportError = String(localized: "导出 PNG 失败，请确认画布已加载完成后重试。")
            }
        }
    }

    func exportSVG(normalizedLang: String, artifactID: UUID? = nil) {
        exportError = nil
        if let existing = currentSVG(for: artifactID), FileManager.default.fileExists(atPath: existing.path) {
            sharePayload = ExportSharePayload(url: existing)
            return
        }
        guard normalizedLang == "mermaid" else { return }
        exportTask?.cancel()
        isExporting = true
        let handle = webViewHandle
        exportTask = Task {
            defer { if !Task.isCancelled { isExporting = false } }
            if let url = await handle.exportMermaidSVG() {
                guard !Task.isCancelled, handle === webViewHandle else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                if let old = svgExportURL {
                    try? FileManager.default.removeItem(at: old)
                }
                svgExportURL = url
                svgExportArtifactID = artifactID
                sharePayload = ExportSharePayload(url: url)
            } else if !Task.isCancelled {
                exportError = String(localized: "导出 SVG 失败，请确认图表已渲染完成后重试。")
            }
        }
    }
}

struct ArtifactSandboxFallbackView: View {
    var body: some View {
        ContentUnavailableView {
            Label("安全沙箱加载失败", systemImage: "exclamationmark.triangle")
        } description: {
            Text("无法初始化离线拦截规则，已切换保护模式。你可以查看或复制源码。")
        }
        .background(DS.Surface.canvas)
    }
}

private struct ArtifactExportPresentationModifier: ViewModifier {
    @Bindable var exporter: ArtifactExportController

    func body(content: Content) -> some View {
        content
            .sheet(item: $exporter.sharePayload) { payload in
                ReplyActivityShareSheet(items: [payload.url])
            }
            .alert(
                "导出失败",
                isPresented: Binding(
                    get: { exporter.exportError != nil },
                    set: { if !$0 { exporter.exportError = nil } }
                )
            ) {
                Button("好", role: .cancel) { exporter.exportError = nil }
            } message: {
                Text(exporter.exportError ?? "")
            }
    }
}

extension View {
    func artifactExportPresentation(_ exporter: ArtifactExportController) -> some View {
        modifier(ArtifactExportPresentationModifier(exporter: exporter))
    }
}
