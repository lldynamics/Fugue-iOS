import Foundation
import UIKit
import Vision

enum DocumentOCRFormatter {
    static let maxOCRCharacters = 80_000

    static func combinePages(_ pages: [String]) -> String {
        let nonEmpty = pages.compactMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard !nonEmpty.isEmpty else { return "" }
        if nonEmpty.count == 1 { return truncateIfNeeded(nonEmpty[0]) }
        let combined = nonEmpty.enumerated().map { String(localized: "--- 第 \($0.offset + 1) 页 ---\n\($0.element)") }.joined(separator: "\n\n")
        return truncateIfNeeded(combined)
    }

    static func ocrFileName(from originalFileName: String?, pageCount: Int = 1) -> String {
        if pageCount > 1 {
            return String(localized: "扫描文档-OCR-\(pageCount)页.txt")
        }
        let raw = (originalFileName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = URL(fileURLWithPath: raw).deletingPathExtension().lastPathComponent
        let cleanBase = base.isEmpty ? String(localized: "图片") : base
        return "\(cleanBase)-OCR.txt"
    }

    private static func truncateIfNeeded(_ text: String) -> String {
        guard text.count > maxOCRCharacters else { return text }
        let suffix = String(localized: "\n\n…[OCR 文本较长，已截断至前 \(maxOCRCharacters) 个字符]…")
        return String(text.prefix(maxOCRCharacters)) + suffix
    }
}

enum DocumentOCRError: LocalizedError, Equatable, CaseIterable {
    case invalidImage
    case noTextRecognized

    var errorDescription: String? {
        switch self {
        case .invalidImage:
            return String(localized: "图片无效，无法执行文字识别。")
        case .noTextRecognized:
            return String(localized: "未在图片中识别到可用文字。")
        }
    }
}

enum DocumentOCRService {
    private static let maxDimension: CGFloat = 2400
    private static let recognitionLanguageIDs = ["zh-Hans", "zh-Hant", "en-US", "ja-JP"]
    private static let recognitionLanguages = recognitionLanguageIDs.map(Locale.Language.init(identifier:))

    static func recognizeRequiredText(in image: UIImage) throws -> String {
        guard let cgImage = normalizedCGImage(from: image) else { throw DocumentOCRError.invalidImage }
        let text = recognizeText(in: cgImage)
        guard !text.isEmpty else { throw DocumentOCRError.noTextRecognized }
        return text
    }

    static func recognizeText(in image: UIImage) -> String {
        normalizedCGImage(from: image).map(recognizeText(in:)) ?? ""
    }

    private static func recognizeText(in cgImage: CGImage) -> String {
        autoreleasepool {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true
            request.recognitionLanguages = recognitionLanguageIDs
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                return ""
            }
        }
    }

    /// Suspend the calling task while Vision schedules recognition on its own compute resources.
    static func recognizePageImage(_ image: CGImage) async throws -> String {
        try Task.checkCancellation()
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = recognitionLanguages
        let observations = try await request.perform(on: image)
        try Task.checkCancellation()
        return observations.compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func recognizeText(from images: [UIImage]) async -> String {
        var pages: [String] = []
        for image in images {
            guard !Task.isCancelled else { return "" }
            if let pixels = normalizedCGImage(from: image), let text = try? await recognizePageImage(pixels) { pages.append(text) }
        }
        return DocumentOCRFormatter.combinePages(pages)
    }

    static func makeOCRDocumentAttachment(
        text: String,
        sourceFileName: String? = nil,
        pageCount: Int = 1
    ) -> MessageAttachment {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileName = DocumentOCRFormatter.ocrFileName(from: sourceFileName, pageCount: pageCount)
        return MessageAttachment(
            kind: .document,
            fileName: fileName,
            mimeType: "text/plain",
            dataBase64: nil,
            extractedText: trimmed,
            byteSize: trimmed.utf8.count
        )
    }

    static func convertImageAttachmentsToOCRDocument(
        _ attachments: [MessageAttachment]
    ) async -> (document: MessageAttachment?, convertedIDs: [UUID]) {
        let imageItems = attachments.filter { $0.kind == .image && $0.hasBinaryPayload }
        guard !imageItems.isEmpty else { return (nil, []) }

        return await Task.detached(priority: .userInitiated) {
            var pageTexts: [String] = []
            var processedIDs: [UUID] = []

            for item in imageItems {
                if Task.isCancelled { break }
                let fullResImage: UIImage? = {
                    guard let data = item.hydratedData(from: .shared, maximumBytes: MessageAttachment.maximumEncodedImageBytes),
                          MessageAttachment.boundedImageSource(data: data) != nil else {
                        return nil
                    }
                    return UIImage(data: data)
                }()
                guard let uiImage = fullResImage ?? item.withBoundedImagePayload.cachedImage else {
                    continue
                }
                if let pixels = normalizedCGImage(from: uiImage), let text = try? await recognizePageImage(pixels), !text.isEmpty {
                    pageTexts.append(text)
                    processedIDs.append(item.id)
                }
            }

            let rawTotalChars = pageTexts.reduce(0) { $0 + $1.count }
            let combined = DocumentOCRFormatter.combinePages(pageTexts)
            guard !combined.isEmpty else {
                return (nil, [])
            }
            var doc = makeOCRDocumentAttachment(
                text: combined,
                sourceFileName: imageItems.first?.fileName,
                pageCount: imageItems.count
            )
            doc.textCoverage = AttachmentTextCoverage(totalPages: imageItems.count, pagesWithText: processedIDs.count,
                ocrPages: imageItems.count, isTruncated: rawTotalChars > DocumentOCRFormatter.maxOCRCharacters)
            return (doc, processedIDs)
        }.value
    }

    private static func normalizedCGImage(from image: UIImage) -> CGImage? {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let longest = max(pixelWidth, pixelHeight)
        guard longest > 0 else { return nil }

        if image.imageOrientation == .up, longest <= maxDimension, let direct = image.cgImage {
            return direct
        }

        let ratio = min(1.0, maxDimension / longest)
        let targetSize = CGSize(
            width: max(1, floor(pixelWidth * ratio)),
            height: max(1, floor(pixelHeight * ratio))
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.cgImage
    }
}
