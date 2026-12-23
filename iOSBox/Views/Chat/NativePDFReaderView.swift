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

    @Environment(\.prefersTwoPagePDF) private var prefersTwoPagePDF
    @Environment(\.horizontalSizeClass) private var widthClass
    @State private var viewportWidth: CGFloat = 0
    @State private var displayedPDF: PDFView?
    @State private var totalPages = 0
    @State private var isSelectingRegion = false
    @State private var selectionNormalizedRect: CGRect?
    @State private var dragOrigin: CGPoint?
    @State private var captureFeedback: String?
    @State private var showsPageJump = false
    @State private var pageJumpInput = ""

    private var maxAllowedPageIndex: Int {
        guard totalPages > 0 else { return 0 }
        if let throughChapter {
            return min(max(0, throughChapter), totalPages - 1)
        }
        return totalPages - 1
    }

    private var isShowingSpread: Bool {
        prefersTwoPagePDF && widthClass == .regular && viewportWidth >= 720
            && throughChapter == nil && !isSelectingRegion
    }

    private var displayedPageRange: ClosedRange<Int> {
        let clampedCurrent = min(max(0, currentPageIndex), maxAllowedPageIndex)
        guard isShowingSpread else { return clampedCurrent...clampedCurrent }
        if let view = displayedPDF, view.displayMode == .twoUp, let doc = view.document {
            let indices = view.visiblePages.map { doc.index(for: $0) }.filter { $0 >= 0 && $0 <= maxAllowedPageIndex }
            if let first = indices.min(), let last = indices.max(), (first...last).contains(clampedCurrent) {
                return first...last
            }
        }
        return NativePDFSpreadNavigation.visibleRange(
            currentPage: clampedCurrent,
            maxPage: maxAllowedPageIndex,
            showsSpread: true
        )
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
                    showsSpread: isShowingSpread,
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
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
            .onChange(of: viewportWidth) {
                selectionNormalizedRect = nil
                dragOrigin = nil
            }
            .onChange(of: currentPageIndex) {
                selectionNormalizedRect = nil
                dragOrigin = nil
                captureFeedback = nil
            }

            Divider()

            let range = displayedPageRange
            HStack(spacing: DS.Spacing.sm) {
                Button {
                    currentPageIndex = NativePDFSpreadNavigation.previousPage(
                        visibleRange: range,
                        showsSpread: isShowingSpread
                    )
                } label: {
                    Image(systemName: "chevron.left")
                        .frame(minWidth: 40, minHeight: 40)
                }
                .disabled(range.lowerBound <= 0)
                .accessibilityLabel("上一页")

                Button {
                    pageJumpInput = "\(range.lowerBound + 1)"
                    showsPageJump = true
                } label: {
                    HStack(spacing: 4) {
                        Group {
                            if range.lowerBound < range.upperBound {
                                Text("第 \(range.lowerBound + 1)–\(range.upperBound + 1) / \(max(1, maxAllowedPageIndex + 1)) 页")
                            } else {
                                Text("第 \(range.lowerBound + 1) / \(max(1, maxAllowedPageIndex + 1)) 页")
                            }
                        }
                        if maxAllowedPageIndex > 0 {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(maxAllowedPageIndex == 0)
                .accessibilityIdentifier("pdfReader.jumpPage")
                .accessibilityLabel(Text("跳转到指定页，当前第 \(range.lowerBound + 1) 页，共 \(max(1, maxAllowedPageIndex + 1)) 页"))
                .contextMenu {
                    if maxAllowedPageIndex > 0 {
                        Button("第一页") { currentPageIndex = 0 }
                        if maxAllowedPageIndex >= 3 {
                            Button("25% 处（第 \(maxAllowedPageIndex / 4 + 1) 页）") {
                                currentPageIndex = maxAllowedPageIndex / 4
                            }
                            Button("50% 处（第 \(maxAllowedPageIndex / 2 + 1) 页）") {
                                currentPageIndex = maxAllowedPageIndex / 2
                            }
                            Button("75% 处（第 \((maxAllowedPageIndex * 3) / 4 + 1) 页）") {
                                currentPageIndex = (maxAllowedPageIndex * 3) / 4
                            }
                        }
                        Button("最后一页（第 \(maxAllowedPageIndex + 1) 页）") {
                            currentPageIndex = maxAllowedPageIndex
                        }
                    }
                }

                Button {
                    currentPageIndex = NativePDFSpreadNavigation.nextPage(
                        visibleRange: range,
                        maxPage: maxAllowedPageIndex
                    )
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(minWidth: 40, minHeight: 40)
                }
                .disabled(range.upperBound >= maxAllowedPageIndex)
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
                            captureFeedback = nil
                            captureFullPage()
                        } label: {
                            if viewportWidth > 0 && viewportWidth < 430 {
                                Image(systemName: "doc.viewfinder")
                                    .font(.caption.weight(.medium))
                                    .frame(minWidth: 28, minHeight: 24)
                            } else {
                                Label("整页提问", systemImage: "doc.viewfinder")
                                    .font(.caption.weight(.medium))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel(Text("整页截图提问"))
                        .accessibilityIdentifier("pdfReader.capturePage")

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
            .avoidsControlOcclusion()
            .background(DS.Surface.card)

            if let captureFeedback {
                Text(captureFeedback)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)
            }
        }
        .alert("跳转到指定页", isPresented: $showsPageJump) {
            TextField("输入页码（1–\(max(1, maxAllowedPageIndex + 1))）", text: $pageJumpInput)
                .keyboardType(.numberPad)
            Button("跳转") {
                if let target = NativePDFPageJumpParser.parsePageIndex(pageJumpInput, maxPage: maxAllowedPageIndex) {
                    currentPageIndex = target
                    AppPreferences.shared.triggerSelectionHaptic()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前可浏览范围：第 1 至第 \(max(1, maxAllowedPageIndex + 1)) 页。")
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

    private func captureFullPage() {
        let clampedPage = min(max(0, currentPageIndex), maxAllowedPageIndex)
        guard let image = BookPDFSourceStore.renderCroppedRegion(
            pdfURL: pdfURL,
            pageIndex: clampedPage,
            normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            scale: 2.0
        ),
        let attachment = AttachmentProcessor.processImage(
            image,
            fileName: "\(bookTitle)-p\(clampedPage + 1).jpg",
            quality: .high
        ) else {
            captureFeedback = String(localized: "整页截图失败，请稍后重试。")
            return
        }
        AppPreferences.shared.triggerLightHaptic()
        onCaptureImage?(attachment)
    }
}

enum NativePDFPageJumpParser {
    /// Parses a 1-indexed user page number (supporting Arabic and full-width digits)
    /// into a clamped 0-indexed page number within `0...max(0, maxPage)`.
    static func parsePageIndex(_ input: String, maxPage: Int) -> Int? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = String(trimmed.unicodeScalars.map { scalar -> Character in
            if scalar.value >= 0xFF10 && scalar.value <= 0xFF19,
               let ascii = UnicodeScalar(scalar.value - 0xFF10 + 0x30) {
                return Character(ascii)
            }
            return Character(scalar)
        })
        guard let oneIndexed = Int(normalized), oneIndexed >= 1 else { return nil }
        return min(max(0, oneIndexed - 1), max(0, maxPage))
    }
}

enum NativePDFSpreadNavigation {
    static func visibleRange(currentPage: Int, maxPage: Int, showsSpread: Bool) -> ClosedRange<Int> {
        let clampedMax = max(0, maxPage)
        let clamped = min(max(0, currentPage), clampedMax)
        guard showsSpread else { return clamped...clamped }
        let pairStart = clamped - (clamped % 2)
        let pairEnd = min(clampedMax, pairStart + 1)
        return pairStart...pairEnd
    }

    static func previousPage(visibleRange: ClosedRange<Int>, showsSpread: Bool) -> Int {
        max(0, visibleRange.lowerBound - (showsSpread ? 2 : 1))
    }

    static func nextPage(visibleRange: ClosedRange<Int>, maxPage: Int) -> Int {
        min(max(0, maxPage), visibleRange.upperBound + 1)
    }
}

private struct PDFKitPageRepresentable: UIViewRepresentable {
    let pdfURL: URL
    @Binding var pageIndex: Int
    let maxAllowedPageIndex: Int
    let isScrollLocked: Bool
    let showsSpread: Bool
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
        let mode: PDFDisplayMode = showsSpread ? .twoUp : .singlePage
        let requestedPage = pageIndex
        if pdfView.displayMode != mode { pdfView.displayMode = mode }
        let clamped = min(max(0, requestedPage), min(maxAllowedPageIndex, max(0, doc.pageCount - 1)))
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
