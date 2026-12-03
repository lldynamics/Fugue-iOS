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

extension ArtifactPreviewSheet {
    func exportOnDemandPNG() {
        isExporting = true
        exportError = nil
        Task {
            defer { isExporting = false }
            if let url = await webViewHandle.captureSnapshotPNG() {
                snapshotFileURL = url
                sharePayload = ArtifactSharePayload(url: url)
            } else {
                exportError = String(localized: "导出 PNG 失败，请确认画布已加载完成后重试。")
            }
        }
    }

    func exportOnDemandSVG(normalizedLang: String) {
        exportError = nil
        if let existing = svgExportURL, FileManager.default.fileExists(atPath: existing.path) {
            sharePayload = ArtifactSharePayload(url: existing)
            return
        }
        guard normalizedLang == "mermaid" else { return }
        isExporting = true
        Task {
            defer { isExporting = false }
            if let url = await webViewHandle.exportMermaidSVG() {
                svgExportURL = url
                sharePayload = ArtifactSharePayload(url: url)
            } else {
                exportError = String(localized: "导出 SVG 失败，请确认图表已渲染完成后重试。")
            }
        }
    }
}
