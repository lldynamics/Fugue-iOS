import Foundation
import FugueCore
import ImageIO
import UIKit
import UniformTypeIdentifiers

@MainActor
enum ShareInputLoader {
    nonisolated private static let maximumSharedImageFileBytes = 24 * 1024 * 1024
    nonisolated static let maximumSharedPDFBytes = 16 * 1024 * 1024
    nonisolated private static let maximumURLLength = 8_192

    static func load(_ items: [NSExtensionItem]) async throws -> ReadingInput {
        let providers = items.lazy.flatMap { $0.attachments ?? [] }
        var fallbackText = ""
        var fallbackURL: URL?
        var safariInput: ReadingInput?
        var sharedAttachments: [MessageAttachment] = []
        var sharedImages = 0
        var containsPDF = false
        for provider in providers.prefix(12) {
            try Task.checkCancellation()
            if provider.hasItemConformingToTypeIdentifier(UTType.propertyList.identifier),
               let value = try? await loadPropertyList(provider, type: UTType.propertyList.identifier) {
                let text = String(value.text.prefix(URLReader.maximumCharacters + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let pageURL = value.urlString.flatMap(URL.init(string:))
                let title = String(value.title.prefix(300))
                if !text.isEmpty, safariInput == nil {
                    safariInput = ReadingInput(
                        text: String(text.prefix(URLReader.maximumCharacters)),
                        url: pageURL,
                        title: title,
                        isTruncated: value.isTruncated || text.count > URLReader.maximumCharacters
                    )
                }
                if let pageURL, !pageURL.isFileURL {
                    fallbackURL = fallbackURL ?? pageURL
                }
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
                guard !containsPDF else { throw SystemEntryError.pdfLimit }
                sharedAttachments.append(try await loadSharedPDF(from: provider))
                containsPDF = true
                continue
            }
            if sharedImages < 2, provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
               let imgAttachment = try? await loadSharedImage(from: provider) {
                sharedAttachments.append(imgAttachment)
                sharedImages += 1
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               let parsedURL = try? await loadURL(provider, type: UTType.url.identifier),
               !parsedURL.isFileURL {
                fallbackURL = parsedURL
            }
            if fallbackText.isEmpty, provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
               let text = try? await loadPlainText(provider, type: UTType.plainText.identifier) {
                fallbackText = text
            }
        }
        if var safariInput {
            safariInput.attachments = sharedAttachments
            return safariInput
        }
        if !sharedAttachments.isEmpty {
            var input = fallbackText.isEmpty ? ReadingInput() : ReadingInput.from(text: fallbackText)
            input.url = fallbackURL ?? input.url
            input.attachments = sharedAttachments
            if containsPDF { input.title = sharedAttachments.first { $0.mimeType == "application/pdf" }?.fileName ?? "" }
            return input
        }
        if !fallbackText.isEmpty {
            var input = ReadingInput.from(text: fallbackText)
            input.url = fallbackURL ?? input.url
            return input
        }
        if let fallbackURL { return ReadingInput(url: fallbackURL) }
        // Some hosts supply text directly on NSExtensionItem instead of an attachment.
        for item in items.prefix(12) {
            guard let text = item.attributedContentText, text.length > 0,
                  text.length <= URLReader.maximumBytes else { continue }
            let value = text.string
            guard value.utf8.count <= URLReader.maximumBytes else { continue }
            return ReadingInput.from(text: value)
        }
        throw SystemEntryError.invalidInput
    }

    private static func loadSharedPDF(from provider: NSItemProvider) async throws -> MessageAttachment {
        let suggestedName = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.pdf.identifier) { url, error in
                do {
                    if let error { throw error }
                    guard let url, url.isFileURL else { throw SystemEntryError.invalidInput }
                    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard info.isRegularFile == true, info.isSymbolicLink == false, let count = info.fileSize,
                          count > 0, count <= maximumSharedPDFBytes else { throw SystemEntryError.pdfLimit }
                    // This temporary file is valid only inside the provider callback.
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: maximumSharedPDFBytes + 1) ?? Data()
                    guard data.count == count, data.count <= maximumSharedPDFBytes else { throw SystemEntryError.pdfLimit }
                    guard data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil else { throw SystemEntryError.invalidInput }
                    let name = suggestedName.flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent
                    let stem = String((((name as NSString).lastPathComponent as NSString).deletingPathExtension).prefix(240))
                    let filename = (stem.isEmpty ? "Document" : stem) + ".pdf"
                    continuation.resume(returning: MessageAttachment(kind: .document, fileName: filename, mimeType: "application/pdf",
                                                               dataBase64: data.base64EncodedString(), byteSize: data.count, sendOriginalPDF: true))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func loadSharedImage(from provider: NSItemProvider) async throws -> MessageAttachment? {
        let maxDimension = 1280
        guard let identifier = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }),
              let image = await downsampleViaFileRepresentation(provider, identifier: identifier, maxPixelSize: maxDimension)
        else { return nil }
        try Task.checkCancellation()
        // Keep each shared image compact so 2 attachments + text stay comfortably within receipt bounds.
        var quality: CGFloat = 0.78
        var jpeg = image.jpegData(compressionQuality: quality)
        while let current = jpeg, current.count > 1_200_000, quality > 0.35 {
            quality -= 0.15
            jpeg = image.jpegData(compressionQuality: quality)
        }
        guard let finalJPEG = jpeg, finalJPEG.count <= 2_000_000 else { return nil }
        return MessageAttachment(
            kind: .image,
            fileName: "shared-image.jpg",
            mimeType: "image/jpeg",
            dataBase64: finalJPEG.base64EncodedString(),
            extractedText: nil,
            byteSize: finalJPEG.count
        )
    }

    private static func downsampleViaFileRepresentation(_ provider: NSItemProvider, identifier: String, maxPixelSize: Int) async -> UIImage? {
        await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
                guard error == nil, let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let image = autoreleasepool { downsampleImage(at: url, maxPixelSize: maxPixelSize) }
                continuation.resume(returning: image)
            }
        }
    }

    nonisolated static func downsampleImage(at url: URL, maxPixelSize: Int) -> UIImage? {
        guard url.isFileURL, (1...1_280).contains(maxPixelSize),
              let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              file.isRegularFile == true, file.isSymbolicLink == false,
              let size = file.fileSize, (1...maximumSharedImageFileBytes).contains(size),
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cgImage.width <= maxPixelSize, cgImage.height <= maxPixelSize,
              cgImage.bytesPerRow <= (16 * 1024 * 1024) / max(1, cgImage.height) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private struct SafariPageResult: Sendable {
        let text: String
        let urlString: String?
        let title: String
        let isTruncated: Bool
    }

    private static func loadPropertyList(_ provider: NSItemProvider, type: String) async throws -> SafariPageResult? {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let value = item as? NSDictionary, value.count <= 8,
                      let data = value[NSExtensionJavaScriptPreprocessingResultsKey] as? NSDictionary, data.count <= 8 else {
                    continuation.resume(returning: nil)
                    return
                }
                let rawText = data["text"] as? NSString
                let rawURL = data["url"] as? NSString
                let rawTitle = data["title"] as? NSString
                guard (rawText?.length ?? 0) <= URLReader.maximumCharacters * 2,
                      (rawTitle?.length ?? 0) <= 600 else {
                    continuation.resume(returning: nil)
                    return
                }
                let result = SafariPageResult(
                    text: rawText.map { $0 as String } ?? "",
                    urlString: rawURL.flatMap { $0.length <= maximumURLLength ? $0 as String : nil },
                    title: rawTitle.map { $0 as String } ?? "",
                    isTruncated: data["truncated"] as? Bool == true
                )
                continuation.resume(returning: result)
            }
        }
    }

    private static func loadURL(_ provider: NSItemProvider, type: String) async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let url = item as? URL, url.absoluteString.utf8.count <= maximumURLLength {
                    continuation.resume(returning: url)
                } else if let text = item as? NSString, text.length <= maximumURLLength {
                    continuation.resume(returning: URL(string: text as String))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    static func loadPlainText(_ provider: NSItemProvider, type: String) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    if let error { throw error }
                    guard let url, url.isFileURL else { throw SystemEntryError.invalidInput }
                    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard info.isRegularFile == true, info.isSymbolicLink == false,
                          let size = info.fileSize, size <= URLReader.maximumBytes else { throw SystemEntryError.invalidInput }
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: URLReader.maximumBytes + 1) ?? Data()
                    guard data.count <= URLReader.maximumBytes else { throw SystemEntryError.invalidInput }
                    let encoding: String.Encoding = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
                        ? .utf16 : .utf8
                    continuation.resume(returning: String(data: data, encoding: encoding))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
