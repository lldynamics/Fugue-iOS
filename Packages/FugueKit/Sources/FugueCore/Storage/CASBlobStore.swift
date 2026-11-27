import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct CASGarbageCollectionReport: Equatable, Sendable {
    public let scannedCount: Int
    public let deletedCount: Int
    public let reclaimedBytes: Int64

    public init(scannedCount: Int, deletedCount: Int, reclaimedBytes: Int64) {
        self.scannedCount = scannedCount
        self.deletedCount = deletedCount
        self.reclaimedBytes = reclaimedBytes
    }
}

public enum CASBlobStoreError: Error, Sendable {
    case invalidDigest
    case writeFailed
}

/// Content-addressed local storage for attachment payloads, generated thumbnails, extracted texts,
/// and book chapters. Sharded by the first two hex characters of lowercase SHA-256 digests.
public final class CASBlobStore: Sendable {
    public static let shared = CASBlobStore()
    public static let defaultMaxThumbnailPixelSize = 640

    public let rootDirectory: URL
    public let blobsDirectory: URL
    private let tempDirectory: URL

    public init(rootDirectory: URL? = nil) {
        let resolvedRoot: URL
        if let rootDirectory {
            resolvedRoot = rootDirectory
        } else {
            let groupID = Bundle.main.object(forInfoDictionaryKey: "IOSBoxAppGroup") as? String ?? "group.com.iosbox.app"
            if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
                resolvedRoot = groupURL.appendingPathComponent("Library/Application Support/FugueCAS", isDirectory: true)
            } else {
                let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                resolvedRoot = appSupport.appendingPathComponent("FugueCAS", isDirectory: true)
            }
        }
        self.rootDirectory = resolvedRoot
        self.blobsDirectory = resolvedRoot.appendingPathComponent("blobs", isDirectory: true)
        self.tempDirectory = resolvedRoot.appendingPathComponent("tmp", isDirectory: true)
    }

    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func isValidDigest(_ digest: String) -> Bool {
        digest.count == 64 && digest.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    public func fileURL(forDigest digest: String) throws -> URL {
        let normalized = digest.lowercased()
        guard Self.isValidDigest(normalized) else { throw CASBlobStoreError.invalidDigest }
        let shard = String(normalized.prefix(2))
        return blobsDirectory
            .appendingPathComponent(shard, isDirectory: true)
            .appendingPathComponent(normalized, isDirectory: false)
    }

    public func contains(digest: String) -> Bool {
        guard let url = try? fileURL(forDigest: digest) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    @discardableResult
    public func storeData(_ data: Data) throws -> String {
        let digest = Self.sha256Hex(of: data)
        let targetURL = try fileURL(forDigest: digest)
        let fm = FileManager.default
        if fm.fileExists(atPath: targetURL.path) {
            return digest
        }
        try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        let stagedURL = tempDirectory.appendingPathComponent("\(digest)-\(UUID().uuidString).tmp")
        try data.write(to: stagedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        do {
            try fm.moveItem(at: stagedURL, to: targetURL)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
            try? fm.removeItem(at: stagedURL)
        } catch {
            try? fm.removeItem(at: stagedURL)
            if !fm.fileExists(atPath: targetURL.path) {
                throw error
            }
        }
        return digest
    }

    @discardableResult
    public func storeText(_ text: String) throws -> String {
        try storeData(Data(text.utf8))
    }

    public func loadData(forDigest digest: String) -> Data? {
        guard let url = try? fileURL(forDigest: digest),
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try? Data(contentsOf: url, options: [.mappedIfSafe])
    }

    public func loadText(forDigest digest: String) -> String? {
        guard let data = loadData(forDigest: digest) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func probeImageDimensions(_ data: Data, maximumBytes: Int = 20 * 1024 * 1024) -> (width: Int, height: Int)? {
        guard !data.isEmpty,
              data.count <= maximumBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height else {
            return nil
        }
        return (width, height)
    }

    public static func generateThumbnailData(
        from data: Data,
        maxPixelSize: Int = defaultMaxThumbnailPixelSize,
        compressionQuality: Double = 0.78
    ) -> Data? {
        guard let dims = probeImageDimensions(data),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let targetSize = min(max(64, maxPixelSize), max(dims.width, dims.height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: targetSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: compressionQuality
        ]
        CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return output as Data
    }

    public func storeImageWithThumbnail(
        _ data: Data,
        maxThumbnailPixelSize: Int = defaultMaxThumbnailPixelSize
    ) throws -> (blobDigest: String, thumbnailDigest: String?, pixelWidth: Int?, pixelHeight: Int?) {
        let blobDigest = try storeData(data)
        let dims = Self.probeImageDimensions(data)
        let thumbDigest: String?
        if let thumbData = Self.generateThumbnailData(from: data, maxPixelSize: maxThumbnailPixelSize) {
            thumbDigest = try? storeData(thumbData)
        } else {
            thumbDigest = nil
        }
        return (blobDigest, thumbDigest, dims?.width, dims?.height)
    }

    /// Removes unreferenced CAS blobs older than `gracePeriod`.
    @discardableResult
    public func sweepOrphans(
        referencedDigests: Set<String>,
        gracePeriod: TimeInterval = 86_400,
        now: Date = Date()
    ) -> CASGarbageCollectionReport {
        let fm = FileManager.default
        guard fm.fileExists(atPath: blobsDirectory.path),
              let enumerator = fm.enumerator(
                  at: blobsDirectory,
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return CASGarbageCollectionReport(scannedCount: 0, deletedCount: 0, reclaimedBytes: 0)
        }

        let normalizedRefs = Set(referencedDigests.map { $0.lowercased() })
        var scanned = 0
        var deleted = 0
        var reclaimed: Int64 = 0

        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]
            ), values.isRegularFile == true else {
                continue
            }
            scanned += 1
            let digest = fileURL.lastPathComponent.lowercased()
            guard Self.isValidDigest(digest), !normalizedRefs.contains(digest) else { continue }
            let timestamp = values.contentModificationDate ?? values.creationDate ?? .distantPast
            guard now.timeIntervalSince(timestamp) >= gracePeriod else { continue }
            let size = Int64(values.fileSize ?? 0)
            if (try? fm.removeItem(at: fileURL)) != nil {
                deleted += 1
                reclaimed += size
            }
        }
        return CASGarbageCollectionReport(scannedCount: scanned, deletedCount: deleted, reclaimedBytes: reclaimed)
    }
}
