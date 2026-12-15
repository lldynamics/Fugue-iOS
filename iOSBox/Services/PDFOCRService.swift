import Foundation
import PDFKit
import CoreGraphics
import Vision
import FuguePersistence

enum PDFOCRService {
    private static let targetMaxDimension: CGFloat = 2000.0

    static func selectableText(on page: PDFPage, maximumCharacters: Int, allowPartial: Bool = true) -> (text: String, truncated: Bool) {
        let length = page.numberOfCharacters
        guard length > 0 else { return ("", false) }
        guard maximumCharacters > 0 else { return ("", true) }
        let truncated = length > maximumCharacters
        if truncated && !allowPartial { return ("", true) }
        let text = truncated
            ? page.selection(for: NSRange(location: 0, length: maximumCharacters))?.string
            : page.string
        return (text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", truncated)
    }

    /// Performs offline Vision text recognition on a PDF page when no selectable text layer exists.
    /// Tiny synthetic pages (<60pt) are skipped immediately, and oversized mediaBoxes are downscaled
    /// so bitmap allocation stays strictly bounded.
    static func recognizeText(on page: PDFPage) -> String {
        (try? recognizePage(on: page)) ?? ""
    }

    static func recognizePage(on page: PDFPage) throws -> String {
        guard let cgImage = try rasterize(page) else { return "" }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func rasterize(_ page: PDFPage) throws -> CGImage? {
        try Task.checkCancellation()
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width >= 60, bounds.height >= 60,
              bounds.width.isFinite, bounds.height.isFinite else { return nil }

        return try autoreleasepool {
            let isQuarterTurn = abs(page.rotation) % 180 == 90
            let orientedWidth = isQuarterTurn ? bounds.height : bounds.width
            let orientedHeight = isQuarterTurn ? bounds.width : bounds.height
            let longest = max(orientedWidth, orientedHeight)
            guard longest > 0 else { return nil }

            // Scale small pages up (at most 2x) for legibility, and scale huge pages DOWN so the
            // longest pixel edge never exceeds `targetMaxDimension` (~16 MB RGBA ceiling).
            let scale = min(2.0, targetMaxDimension / longest)
            let targetSize = CGSize(
                width: max(1, min(targetMaxDimension, ceil(orientedWidth * scale))),
                height: max(1, min(targetMaxDimension, ceil(orientedHeight * scale)))
            )

            guard let pdf = page.pageRef,
                  let bitmap = CGContext(data: nil, width: Int(targetSize.width), height: Int(targetSize.height),
                                         bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw BookImportError.invalidBook }
            let canvas = CGRect(origin: .zero, size: targetSize)
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(canvas)
            // Quartz handles the PDF box origin and intrinsic rotation; PDFKit can also rotate a page in memory.
            let extraRotation = Int32((page.rotation - Int(pdf.rotationAngle)) % 360)
            bitmap.concatenate(pdf.getDrawingTransform(.mediaBox, rect: canvas, rotate: extraRotation, preserveAspectRatio: true))
            bitmap.drawPDFPage(pdf)
            try Task.checkCancellation()
            guard let cgImage = bitmap.makeImage() else { throw BookImportError.invalidBook }
            return cgImage
        }
    }
}
