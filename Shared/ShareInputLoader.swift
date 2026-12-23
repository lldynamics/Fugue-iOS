import Foundation
import FugueCore
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// One owner per extension invocation. A provider may finish after the host cancels.
final class ShareStaging: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var file: URL?

    func register(_ url: URL) throws {
        try lock.withLock {
            guard !closed, file == nil else { throw CancellationError() }
            file = url
        }
    }

    func close() {
        let url = lock.withLock {
            closed = true
            defer { file = nil }
            return file
        }
        if let url { try? FileManager.default.removeItem(at: url) }
    }

    deinit { close() }

    static func removeExpired(in directory: URL = FileManager.default.temporaryDirectory, now: Date = Date()) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        )) ?? []
        for url in files where url.pathExtension == "pdf" {
            let name = url.deletingPathExtension().lastPathComponent
            let prefix = "share-staged-"
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink != true, let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) > 86_400 else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
}

@MainActor
enum ShareInputLoader {
    nonisolated private static let maximumSharedImageFileBytes = 24 * 1024 * 1024
    nonisolated static let maximumSharedPDFBytes = 16 * 1024 * 1024
    nonisolated private static let maximumURLLength = 8_192
    nonisolated private static let pdfHeaderMagic = Data("%PDF-".utf8)

    static func load(_ items: [NSExtensionItem], staging: ShareStaging) async throws -> ReadingInput {
        do {
            let input = try await withTaskCancellationHandler {
                try await read(items, staging: staging)
            } onCancel: { staging.close() }
            try Task.checkCancellation()
            return input
        } catch {
            staging.close()
            throw error
        }
    }

    private static func read(_ items: [NSExtensionItem], staging: ShareStaging) async throws -> ReadingInput {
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
                sharedAttachments.append(try await loadSharedPDF(from: provider, staging: staging))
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

    private static func loadItem<T: Sendable>(
        from provider: NSItemProvider,
        type: String,
        parse: @escaping @Sendable (Any?) -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: parse(item)) }
            }
        }
    }

    nonisolated private static func readBoundedRegularFile(
        at url: URL?,
        maxBytes: Int,
        requireExactNonEmpty: Bool = false,
        limitError: SystemEntryError = .invalidInput
    ) throws -> (url: URL, data: Data) {
        guard let url, url.isFileURL else { throw SystemEntryError.invalidInput }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false, let count = info.fileSize,
              count <= maxBytes, !requireExactNonEmpty || count > 0 else { throw limitError }
        // This temporary file is valid only inside the provider callback.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes, !requireExactNonEmpty || data.count == count else { throw limitError }
        return (url, data)
    }

    private static func loadFile<T: Sendable>(
        from provider: NSItemProvider,
        type: String,
        transform: @escaping @Sendable (URL?) throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    if let error { throw error }
                    continuation.resume(returning: try transform(url))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func loadSharedPDF(from provider: NSItemProvider, staging: ShareStaging) async throws -> MessageAttachment {
        let suggestedName = provider.suggestedName
        return try await loadFile(from: provider, type: UTType.pdf.identifier) { url in
            guard let fileURL = url, fileURL.isFileURL else { throw SystemEntryError.invalidInput }
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink == false else { throw SystemEntryError.invalidInput }
            if let reportedSize = values?.fileSize {
                guard reportedSize > 0 else { throw SystemEntryError.invalidInput }
                guard reportedSize <= maximumSharedPDFBytes else { throw SystemEntryError.pdfLimit }
            }
            let reader = try FileHandle(forReadingFrom: fileURL)
            defer { try? reader.close() }
            let stagedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("share-staged-\(UUID().uuidString).pdf")
            FileManager.default.createFile(atPath: stagedURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            do {
                let writer = try FileHandle(forWritingTo: stagedURL)
                defer { try? writer.close() }
                var totalBytes = 0
                var headerSample = Data()
                let chunkSize = 256 * 1024
                while true {
                    let chunk = try reader.read(upToCount: chunkSize) ?? Data()
                    if chunk.isEmpty { break }
                    totalBytes += chunk.count
                    if totalBytes > maximumSharedPDFBytes { throw SystemEntryError.pdfLimit }
                    if headerSample.count < 1024 {
                        headerSample.append(chunk.prefix(1024 - headerSample.count))
                    }
                    try writer.write(contentsOf: chunk)
                }
                guard totalBytes > 0, headerSample.range(of: pdfHeaderMagic) != nil else {
                    throw SystemEntryError.invalidInput
                }
                let name = suggestedName.flatMap { $0.isEmpty ? nil : $0 } ?? fileURL.lastPathComponent
                let stem = String((((name as NSString).lastPathComponent as NSString).deletingPathExtension).prefix(240))
                try staging.register(stagedURL)
                let filename = (stem.isEmpty ? "Document" : stem) + ".pdf"
                return MessageAttachment(
                    kind: .document, fileName: filename, mimeType: "application/pdf",
                    dataBase64: "\(SystemEntryStore.stagedFilePrefix)\(stagedURL.path)",
                    byteSize: totalBytes, sendOriginalPDF: true
                )
            } catch {
                try? FileManager.default.removeItem(at: stagedURL)
                throw error
            }
        }
    }

    private static func loadSharedImage(from provider: NSItemProvider) async throws -> MessageAttachment? {
        let maxDimension = 1280
        guard let identifier = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }),
              let image = try? await loadFile(from: provider, type: identifier, transform: { url in
                  url.flatMap { fileURL in autoreleasepool { downsampleImage(at: fileURL, maxPixelSize: maxDimension) } }
              }) else { return nil }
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
            kind: .image, fileName: "shared-image.jpg", mimeType: "image/jpeg",
            dataBase64: finalJPEG.base64EncodedString(), extractedText: nil, byteSize: finalJPEG.count
        )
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
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cgImage.width <= maxPixelSize, cgImage.height <= maxPixelSize,
              cgImage.bytesPerRow <= (16 * 1024 * 1024) / max(1, cgImage.height) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private struct SafariPageResult: Sendable {
        let text: String; let urlString: String?; let title: String; let isTruncated: Bool
    }

    private static func loadPropertyList(_ provider: NSItemProvider, type: String) async throws -> SafariPageResult? {
        try await loadItem(from: provider, type: type) { item in
            guard let value = item as? NSDictionary, value.count <= 8,
                  let data = value[NSExtensionJavaScriptPreprocessingResultsKey] as? NSDictionary, data.count <= 8 else { return nil }
            let rawText = data["text"] as? NSString
            let rawTitle = data["title"] as? NSString
            guard (rawText?.length ?? 0) <= URLReader.maximumCharacters * 2, (rawTitle?.length ?? 0) <= 600 else { return nil }
            return SafariPageResult(
                text: rawText.map { $0 as String } ?? "",
                urlString: (data["url"] as? NSString).flatMap { $0.length <= maximumURLLength ? $0 as String : nil },
                title: rawTitle.map { $0 as String } ?? "",
                isTruncated: data["truncated"] as? Bool == true
            )
        }
    }

    static func loadURL(_ provider: NSItemProvider, type: String) async throws -> URL? {
        try await loadItem(from: provider, type: type) { item in
            if let url = item as? URL, url.absoluteString.utf8.count <= maximumURLLength { return url }
            if let text = item as? NSString, text.length <= maximumURLLength { return URL(string: text as String) }
            return nil
        }
    }

    static func loadPlainText(_ provider: NSItemProvider, type: String) async throws -> String? {
        try await loadFile(from: provider, type: type) { url in
            let (_, data) = try readBoundedRegularFile(at: url, maxBytes: URLReader.maximumBytes)
            let encoding: String.Encoding = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
                ? .utf16 : .utf8
            return String(data: data, encoding: encoding)
        }
    }
}
