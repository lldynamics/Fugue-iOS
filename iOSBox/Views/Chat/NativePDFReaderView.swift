import FugueCore
import PDFKit
import SwiftUI
import UIKit

/// Native `PDFKit` page renderer with spoiler-limit enforcement and drag-box region capture
/// so readers can crop formulas, diagrams, or tables directly into the AI composer.
struct NativePDFReaderView: View {
    let pdfURL: URL
    let bookTitle: String
    let throughChapter: Int?
    @Binding var currentPageIndex: Int
    var onCaptureImage: ((MessageAttachment) -> Void)?

    @State private var displayedPDF: PDFView?
    @State private var totalPages = 0
    @State private var isSelectingRegion = false
    @State private var selectionNormalizedRect: CGRect?
    @State private var dragOrigin: CGPoint?
    @State private var captureFeedback: String?

    private var maxAllowedPageIndex: Int {
        guard totalPages > 0 else { return 0 }
        if let throughChapter {
            return min(max(0, throughChapter), totalPages - 1)
        }
        return totalPages - 1
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                PDFKitPageRepresentable(
                    pdfURL: pdfURL,
                    pageIndex: Binding(
                        get: { min(max(0, currentPageIndex), maxAllowedPageIndex) },
                        set: { currentPageIndex = min(max(0, $0), maxAllowedPageIndex) }
                    ),
                    maxAllowedPageIndex: maxAllowedPageIndex,
                    isScrollLocked: isSelectingRegion,
                    onDocumentLoaded: { view in
                        displayedPDF = view
                        totalPages = view.document?.pageCount ?? 0
                    }
                )

                if isSelectingRegion {
                    GeometryReader { geo in
                        ZStack(alignment: .topLeading) {
                            Color.black.opacity(0.16)
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 4)
                                        .onChanged { value in
                                            let start = dragOrigin ?? value.startLocation
                                            dragOrigin = start
                                            let current = value.location
                                            let minX = min(start.x, current.x) / max(1, geo.size.width)
                                            let minY = min(start.y, current.y) / max(1, geo.size.height)
                                            let width = abs(current.x - start.x) / max(1, geo.size.width)
                                            let height = abs(current.y - start.y) / max(1, geo.size.height)
                                            selectionNormalizedRect = CGRect(
                                                x: min(max(minX, 0), 1),
                                                y: min(max(minY, 0), 1),
                                                width: min(width, 1),
                                                height: min(height, 1)
                                            )
                                        }
                                        .onEnded { _ in
                                            dragOrigin = nil
                                        }
                                )

                            if let rect = selectionNormalizedRect, rect.width > 0.02, rect.height > 0.02 {
                                let frame = CGRect(
                                    x: rect.minX * geo.size.width,
                                    y: rect.minY * geo.size.height,
                                    width: rect.width * geo.size.width,
                                    height: rect.height * geo.size.height
                                )
                                Rectangle()
                                    .fill(Color.accentColor.opacity(0.15))
                                    .overlay(
                                        Rectangle()
                                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                                    )
                                    .frame(width: frame.width, height: frame.height)
                                    .offset(x: frame.minX, y: frame.minY)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack(spacing: DS.Spacing.sm) {
                Button {
                    if currentPageIndex > 0 { currentPageIndex -= 1 }
                } label: {
                    Image(systemName: "chevron.left")
                        .frame(minWidth: 40, minHeight: 40)
                }
                .disabled(currentPageIndex <= 0)
                .accessibilityLabel("上一页")

                Text("第 \(min(currentPageIndex, maxAllowedPageIndex) + 1) / \(max(1, maxAllowedPageIndex + 1)) 页")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Button {
                    if currentPageIndex < maxAllowedPageIndex { currentPageIndex += 1 }
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(minWidth: 40, minHeight: 40)
                }
                .disabled(currentPageIndex >= maxAllowedPageIndex)
                .accessibilityLabel("下一页")

                Spacer()

                if onCaptureImage != nil {
                    if isSelectingRegion {
                        Button("取消") {
                            isSelectingRegion = false
                            selectionNormalizedRect = nil
                        }
                        .font(.caption.weight(.medium))

                        Button {
                            captureSelection()
                        } label: {
                            Label("截取并提问", systemImage: "crop")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled((selectionNormalizedRect?.width ?? 0) < 0.02 || (selectionNormalizedRect?.height ?? 0) < 0.02)
                    } else {
                        Button {
                            selectionNormalizedRect = nil
                            captureFeedback = nil
                            isSelectingRegion = true
                        } label: {
                            Label("框选图表提问", systemImage: "viewfinder")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("pdfReader.boxSelect")
                    }
                }
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.xs)
            .background(DS.Surface.card)

            if let captureFeedback {
                Text(captureFeedback)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)
            }
        }
    }

    static func pageSelection(_ selection: CGRect, in view: PDFView, page: PDFPage) -> CGRect? {
        let viewport = view.bounds
        let drag = CGRect(x: viewport.minX + selection.minX * viewport.width,
                          y: viewport.minY + selection.minY * viewport.height,
                          width: selection.width * viewport.width, height: selection.height * viewport.height)
        let displayedPage = view.convert(page.bounds(for: .cropBox), from: page)
        let clipped = drag.intersection(displayedPage)
        guard !clipped.isNull, !clipped.isEmpty else { return nil }
        return CGRect(x: (clipped.minX - displayedPage.minX) / displayedPage.width,
                      y: (clipped.minY - displayedPage.minY) / displayedPage.height,
                      width: clipped.width / displayedPage.width, height: clipped.height / displayedPage.height)
    }

    private func captureSelection() {
        guard let selection = selectionNormalizedRect, let view = displayedPDF,
              let page = view.currentPage,
              let rect = Self.pageSelection(selection, in: view, page: page),
              let image = BookPDFSourceStore.renderCroppedRegion(
                  pdfURL: pdfURL,
                  pageIndex: min(max(0, currentPageIndex), maxAllowedPageIndex),
                  normalizedRect: rect,
                  scale: 2.0
              ),
              let attachment = AttachmentProcessor.processImage(
                  image,
                  fileName: "\(bookTitle)-p\(currentPageIndex + 1).jpg",
                  quality: .high
              ) else {
            captureFeedback = String(localized: "截取选区失败，请重新框选。")
            return
        }
        isSelectingRegion = false
        selectionNormalizedRect = nil
        onCaptureImage?(attachment)
    }
}

private struct PDFKitPageRepresentable: UIViewRepresentable {
    let pdfURL: URL
    @Binding var pageIndex: Int
    let maxAllowedPageIndex: Int
    let isScrollLocked: Bool
    let onDocumentLoaded: (PDFView) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePage
        pdfView.displayDirection = .horizontal
        pdfView.backgroundColor = UIColor.systemBackground
        if let doc = PDFDocument(url: pdfURL) {
            pdfView.document = doc
            let count = doc.pageCount
            DispatchQueue.main.async {
                onDocumentLoaded(pdfView)
            }
            if let page = doc.page(at: min(max(0, pageIndex), max(0, count - 1))) {
                pdfView.go(to: page)
            }
        }
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.pageChanged(_:)),
            name: .PDFViewPageChanged,
            object: pdfView
        )
        return pdfView
    }

    func updateUIView(_ pdfView: PDFView, context: Context) {
        context.coordinator.parent = self
        pdfView.isUserInteractionEnabled = !isScrollLocked
        guard let doc = pdfView.document else { return }
        let clamped = min(max(0, pageIndex), min(maxAllowedPageIndex, max(0, doc.pageCount - 1)))
        if let current = pdfView.currentPage, doc.index(for: current) != clamped,
           let target = doc.page(at: clamped) {
            pdfView.go(to: target)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: PDFKitPageRepresentable
        init(parent: PDFKitPageRepresentable) { self.parent = parent }

        @objc func pageChanged(_ note: Notification) {
            guard let pdfView = note.object as? PDFView,
                  let doc = pdfView.document,
                  let page = pdfView.currentPage else { return }
            let idx = doc.index(for: page)
            let clamped = min(max(0, idx), parent.maxAllowedPageIndex)
            if clamped != idx, let allowed = doc.page(at: clamped) {
                pdfView.go(to: allowed)
            }
            if parent.pageIndex != clamped {
                parent.pageIndex = clamped
            }
        }
    }
}
