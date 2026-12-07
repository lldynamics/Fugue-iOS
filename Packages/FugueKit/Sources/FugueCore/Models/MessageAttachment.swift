import Foundation
import ImageIO

public enum AttachmentKind: String, Codable, Sendable {
    case image
    case document
}

public struct AttachmentTextCoverage: Codable, Hashable, Sendable {
    public let totalPages: Int
    public let pagesWithText: Int
    public let ocrPages: Int
    public let isTruncated: Bool

    public init(totalPages: Int, pagesWithText: Int, ocrPages: Int, isTruncated: Bool) {
        self.totalPages = totalPages
        self.pagesWithText = pagesWithText
        self.ocrPages = ocrPages
        self.isTruncated = isTruncated
    }
}

public struct EditedImage: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public let parent: UUID?
    public let instruction: String
    public var png: Data
    public var blobDigest: String? = nil

    public init(id: UUID = UUID(), parent: UUID?, instruction: String, png: Data = Data(), blobDigest: String? = nil) {
        self.id = id
        self.parent = parent
        self.instruction = instruction
        self.png = png
        self.blobDigest = blobDigest
    }

    public func hydratedPNG(from store: CASBlobStore) -> Data? {
        let bytes = blobDigest.map { store.loadData(forDigest: $0, maximumBytes: MessageAttachment.maximumEncodedImageBytes) ?? Data() } ?? png
        guard MessageAttachment.boundedImageSource(data: bytes) != nil else { return nil }
        return bytes
    }
}

public struct MessageAttachment: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID = UUID()
    public var kind: AttachmentKind
    public var fileName: String
    public var mimeType: String
    public var dataBase64: String?
    public var extractedText: String?
    public var byteSize: Int
    public var editedVersions: [EditedImage]? = nil
    public var textCoverage: AttachmentTextCoverage? = nil
    /// A reviewed PDF must be delivered as a file even on the Chat Completions endpoint.
    public var sendOriginalPDF: Bool? = nil
    /// CAS SHA-256 digests for offloaded binary payloads, thumbnails, and large extracted texts.
    public var blobDigest: String? = nil
    public var thumbnailDigest: String? = nil
    public var extractedTextDigest: String? = nil
    public var pixelWidth: Int? = nil
    public var pixelHeight: Int? = nil

    public init(
        id: UUID = UUID(),
        kind: AttachmentKind,
        fileName: String,
        mimeType: String,
        dataBase64: String? = nil,
        extractedText: String? = nil,
        byteSize: Int,
        editedVersions: [EditedImage]? = nil,
        textCoverage: AttachmentTextCoverage? = nil,
        sendOriginalPDF: Bool? = nil,
        blobDigest: String? = nil,
        thumbnailDigest: String? = nil,
        extractedTextDigest: String? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.fileName = fileName
        self.mimeType = mimeType
        self.dataBase64 = dataBase64
        self.extractedText = extractedText
        self.byteSize = byteSize
        self.editedVersions = editedVersions
        self.textCoverage = textCoverage
        self.sendOriginalPDF = sendOriginalPDF
        self.blobDigest = blobDigest
        self.thumbnailDigest = thumbnailDigest
        self.extractedTextDigest = extractedTextDigest
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    public var hasBinaryPayload: Bool {
        dataBase64 != nil || blobDigest != nil
    }

    public var hasRequestedPDFFile: Bool {
        sendOriginalPDF == true && kind == .document && mimeType == "application/pdf" && hasBinaryPayload
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(byteSize), countStyle: .file)
    }

    public static let maximumEncodedImageBytes = 20 * 1024 * 1024

    public static func boundedImageSource(data: Data) -> CGImageSource? {
        guard !data.isEmpty,
              data.count <= maximumEncodedImageBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height else { return nil }
        return source
    }

    public static func boundedImageSource(_ base64: String) -> CGImageSource? {
        let maxBase64Bytes = ((maximumEncodedImageBytes + 2) / 3) * 4 + 4
        guard base64.utf8.count <= maxBase64Bytes,
              let data = Data(base64Encoded: base64) else { return nil }
        return boundedImageSource(data: data)
    }

    public var withBoundedImagePayload: Self {
        var sanitized = self
        if kind == .image, let base64 = dataBase64, Self.boundedImageSource(base64) == nil {
            sanitized.dataBase64 = nil
        }
        if let versions = editedVersions {
            let validVersions = versions.prefix(16).filter {
                $0.blobDigest != nil || Self.boundedImageSource(data: $0.png) != nil
            }
            sanitized.editedVersions = validVersions.isEmpty ? nil : Array(validVersions)
        }
        return sanitized
    }

    /// Externalizes binary payloads, generated thumbnails, and large extracted texts into `CASBlobStore`.
    public func externalized(into store: CASBlobStore) throws -> Self {
        var copy = self
        if copy.blobDigest == nil, let b64 = copy.dataBase64, !b64.isEmpty,
           let raw = Data(base64Encoded: b64) {
            if copy.kind == .image {
                let stored = try store.storeImageWithThumbnail(raw)
                copy.blobDigest = stored.blobDigest
                copy.thumbnailDigest = stored.thumbnailDigest
                copy.pixelWidth = stored.pixelWidth
                copy.pixelHeight = stored.pixelHeight
            } else {
                copy.blobDigest = try store.storeData(raw)
            }
            copy.dataBase64 = nil
        } else if copy.kind == .image,
                  let digest = copy.blobDigest,
                  copy.thumbnailDigest == nil,
                  let raw = store.loadData(forDigest: digest) {
            let dims = CASBlobStore.probeImageDimensions(raw)
            copy.pixelWidth = copy.pixelWidth ?? dims?.width
            copy.pixelHeight = copy.pixelHeight ?? dims?.height
            if let thumbData = CASBlobStore.generateThumbnailData(from: raw) {
                copy.thumbnailDigest = try? store.storeData(thumbData)
            }
        }

        if copy.extractedTextDigest == nil,
           let text = copy.extractedText,
           text.utf8.count > 1_024 {
            copy.extractedTextDigest = try store.storeText(text)
            copy.extractedText = nil
        }

        if let versions = copy.editedVersions {
            var updatedVersions: [EditedImage] = []
            updatedVersions.reserveCapacity(versions.count)
            for var version in versions {
                if version.blobDigest == nil, !version.png.isEmpty {
                    version.blobDigest = try store.storeData(version.png)
                    version.png = Data()
                }
                updatedVersions.append(version)
            }
            copy.editedVersions = updatedVersions
        }

        return copy
    }

    public func hydratedData(from store: CASBlobStore) -> Data? {
        if let blobDigest, let data = store.loadData(forDigest: blobDigest) {
            return data
        }
        if let dataBase64 {
            return Data(base64Encoded: dataBase64)
        }
        return nil
    }

    public func hydratedData(from store: CASBlobStore, maximumBytes: Int) -> Data? {
        if let blobDigest { return store.loadData(forDigest: blobDigest, maximumBytes: maximumBytes) }
        guard maximumBytes >= 0, maximumBytes <= Int.max / 4,
              let dataBase64, dataBase64.utf8.count <= ((maximumBytes + 2) / 3) * 4,
              let bytes = Data(base64Encoded: dataBase64), bytes.count <= maximumBytes else { return nil }
        return bytes
    }

    public func hydratedThumbnailData(from store: CASBlobStore) -> Data? {
        if let thumbnailDigest, let data = store.loadData(forDigest: thumbnailDigest) {
            return data
        }
        return hydratedData(from: store)
    }

    public func hydratedExtractedText(from store: CASBlobStore) -> String? {
        if let extractedText, !extractedText.isEmpty, extractedText.utf8.count <= Self.maximumRequestTextBytes {
            return extractedText
        }
        if let extractedTextDigest, let data = store.loadData(forDigest: extractedTextDigest, maximumBytes: Self.maximumRequestTextBytes) {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    /// Hydrates in-memory `dataBase64` / `extractedText` from CAS for outbound API serialization.
    public func hydratedForRequest(from store: CASBlobStore) -> Self {
        var copy = self
        if let digest = copy.blobDigest {
            copy.dataBase64 = store.loadData(forDigest: digest, maximumBytes: Self.maximumRequestBinaryBytes)?.base64EncodedString()
        }
        if copy.extractedText == nil {
            copy.extractedText = hydratedExtractedText(from: store)
        }
        return copy
    }

    public static let maximumRequestBinaryBytes = 20 * 1024 * 1024
    public static let maximumRequestTextBytes = 4 * 1024 * 1024
    public static let maximumAttachmentsPerMessage = 12
    public static let maximumEncodedBytesPerMessage = 64 * 1024 * 1024

    /// Count the actual stored payload. Backup metadata is not a trustworthy byte count.
    public static func encodedPayloadSize(_ attachments: [Self], in store: CASBlobStore) -> Int? {
        guard attachments.count <= maximumAttachmentsPerMessage else { return nil }
        func size(of digest: String?) -> Int? {
            guard let digest, let url = try? store.fileURL(forDigest: digest) else { return nil }
            return try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        }
        let maximumBase64 = (maximumRequestBinaryBytes + 2) / 3 * 4
        var remaining = maximumEncodedBytesPerMessage
        for attachment in attachments {
            let binary = size(of: attachment.blobDigest) ?? 0
            let inline = attachment.dataBase64?.utf8.count ?? 0
            let text = max(attachment.extractedText?.utf8.count ?? 0, size(of: attachment.extractedTextDigest) ?? 0)
            guard (0...maximumRequestBinaryBytes).contains(binary), inline <= maximumBase64,
                  text <= maximumRequestTextBytes else { return nil }
            let payloadSize = max((binary + 2) / 3 * 4, inline) + text
            guard payloadSize <= remaining else { return nil }
            remaining -= payloadSize
        }
        return maximumEncodedBytesPerMessage - remaining
    }

    public func referencedCASDigests() -> Set<String> {
        var result = Set<String>()
        if let blobDigest { result.insert(blobDigest.lowercased()) }
        if let thumbnailDigest { result.insert(thumbnailDigest.lowercased()) }
        if let extractedTextDigest { result.insert(extractedTextDigest.lowercased()) }
        if let editedVersions {
            for version in editedVersions {
                if let d = version.blobDigest { result.insert(d.lowercased()) }
            }
        }
        return result
    }
}
