import CryptoKit
import Darwin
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
    }

    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.lowercaseHexString()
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

    // The app and its extensions share this directory. Coordinate the last age check and
    // unlink with all writes, including reuse of a pre-existing file.
    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        let lockURL = rootDirectory.appendingPathComponent(".cas.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw CASBlobStoreError.writeFailed }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw CASBlobStoreError.writeFailed }
        }
        return try body()
    }

    private func writeVerified(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // Fast-path byte check outside the global flock; verify inode/size under lock before touching mtime.
        if let beforeAttrs = try? fm.attributesOfItem(atPath: url.path),
           let beforeInode = (beforeAttrs[.systemFileNumber] as? NSNumber)?.uint64Value,
           let beforeSize = (beforeAttrs[.size] as? NSNumber)?.int64Value,
           let current = try? Data(contentsOf: url, options: [.mappedIfSafe]),
           current == data {
            let touched = try withFileLock { () -> Bool in
                guard let afterAttrs = try? fm.attributesOfItem(atPath: url.path),
                      (afterAttrs[.systemFileNumber] as? NSNumber)?.uint64Value == beforeInode,
                      (afterAttrs[.size] as? NSNumber)?.int64Value == beforeSize else { return false }
                try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                return true
            }
            if touched { return }
        }
        // Write payload to a private staging sibling outside the global lock, then rename atomically under lock.
        let temporary = directory.appendingPathComponent(".publish-" + UUID().uuidString)
        defer { try? fm.removeItem(at: temporary) }
        try data.write(to: temporary, options: [.completeFileProtectionUntilFirstUserAuthentication])
        try withFileLock {
            try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: temporary.path)
            guard rename(temporary.path, url.path) == 0 else { throw CASBlobStoreError.writeFailed }
        }
    }

    @discardableResult
    public func storeData(_ data: Data) throws -> String {
        let digest = Self.sha256Hex(of: data)
        try writeVerified(data, to: fileURL(forDigest: digest))
        return digest
    }

    /// A verified backup may repair a truncated or corrupted pre-existing content file.
    public func restoreData(_ data: Data, digest: String) throws {
        guard Self.sha256Hex(of: data) == digest.lowercased() else { throw CASBlobStoreError.invalidDigest }
        try writeVerified(data, to: fileURL(forDigest: digest))
    }

    /// A private, verified copy ready for atomic publication.
    public final class PreparedBlob: Sendable {
        fileprivate let file: URL
        fileprivate let digest: String

        fileprivate init(file: URL, digest: String) {
            self.file = file
            self.digest = digest
        }

        deinit { try? FileManager.default.removeItem(at: file) }
    }

    public func prepareBlob(forDigest digest: String) throws -> PreparedBlob {
        let source = try fileURL(forDigest: digest)
        let scratch = rootDirectory.appendingPathComponent(".prepared-" + UUID().uuidString)
        try FileManager.default.copyItem(at: source, to: scratch)
        let prepared = PreparedBlob(file: scratch, digest: digest.lowercased())
        let data = try Data(contentsOf: scratch, options: [.mappedIfSafe])
        guard Self.sha256Hex(of: data) == prepared.digest else { throw CASBlobStoreError.invalidDigest }
        return prepared
    }

    public func publish(_ blob: PreparedBlob) throws {
        let target = try fileURL(forDigest: blob.digest)
        let directory = target.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".publish-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // A temporary sibling permits atomic replacement, also on cross-volume imports.
        defer { try? fm.removeItem(at: temporary) }
        do { try fm.linkItem(at: blob.file, to: temporary) }
        catch { try fm.copyItem(at: blob.file, to: temporary) }
        try withFileLock {
            try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: temporary.path)
            guard rename(temporary.path, target.path) == 0 else { throw CASBlobStoreError.writeFailed }
        }
    }

    public func retainVerifiedBlob(digest: String) throws -> Bool {
        let url = try fileURL(forDigest: digest)
        let normalizedDigest = digest.lowercased()
        let fm = FileManager.default
        // Hash outside the global lock; capture inode/mtime to confirm the file was not replaced before touching.
        guard let beforeAttrs = try? fm.attributesOfItem(atPath: url.path),
              let beforeInode = (beforeAttrs[.systemFileNumber] as? NSNumber)?.uint64Value,
              let beforeSize = (beforeAttrs[.size] as? NSNumber)?.int64Value,
              let current = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              Self.sha256Hex(of: current) == normalizedDigest else { return false }
        return try withFileLock {
            guard let afterAttrs = try? fm.attributesOfItem(atPath: url.path),
                  (afterAttrs[.systemFileNumber] as? NSNumber)?.uint64Value == beforeInode,
                  (afterAttrs[.size] as? NSNumber)?.int64Value == beforeSize else {
                guard let latest = try? Data(contentsOf: url, options: [.mappedIfSafe]),
                      Self.sha256Hex(of: latest) == normalizedDigest else { return false }
                try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                return true
            }
            try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return true
        }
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

    public func loadData(forDigest digest: String, maximumBytes: Int) -> Data? {
        guard maximumBytes >= 0, maximumBytes < Int.max,
              let url = try? fileURL(forDigest: digest),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maximumBytes,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? (handle.read(upToCount: maximumBytes + 1) ?? Data()), bytes.count <= maximumBytes else { return nil }
        return bytes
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
                  options: []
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
            let fileName = fileURL.lastPathComponent
            if fileName.hasPrefix(".publish-") {
                if let ts = values.contentModificationDate ?? values.creationDate, now.timeIntervalSince(ts) >= gracePeriod {
                    let size = Int64(values.fileSize ?? 0)
                    if (try? fm.removeItem(at: fileURL)) != nil {
                        deleted += 1
                        reclaimed += size
                    }
                }
                continue
            }
            guard !fileName.hasPrefix(".") else { continue }
            scanned += 1
            let digest = fileName.lowercased()
            guard Self.isValidDigest(digest), !normalizedRefs.contains(digest) else { continue }
            guard let firstTimestamp = values.contentModificationDate ?? values.creationDate,
                  now.timeIntervalSince(firstTimestamp) >= gracePeriod else { continue }
            let removedBytes: Int64? = try? withFileLock {
                let attributes = try fm.attributesOfItem(atPath: fileURL.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      let timestamp = attributes[.modificationDate] as? Date ?? attributes[.creationDate] as? Date,
                      now.timeIntervalSince(timestamp) >= gracePeriod else { return nil }
                try fm.removeItem(at: fileURL)
                return (attributes[.size] as? NSNumber)?.int64Value ?? 0
            }
            if let removedBytes {
                deleted += 1
                reclaimed += removedBytes
            }
        }
        // Sweep stale `.prepared-*` staging files left in `rootDirectory` after crashes.
        if let rootEntries = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: []
        ) {
            for entry in rootEntries where entry.lastPathComponent.hasPrefix(".prepared-") {
                guard let values = try? entry.resourceValues(
                    forKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]
                ), values.isRegularFile == true,
                      let ts = values.contentModificationDate ?? values.creationDate,
                      now.timeIntervalSince(ts) >= gracePeriod else { continue }
                let size = Int64(values.fileSize ?? 0)
                if (try? fm.removeItem(at: entry)) != nil {
                    deleted += 1
                    reclaimed += size
                }
            }
        }
        return CASGarbageCollectionReport(scannedCount: scanned, deletedCount: deleted, reclaimedBytes: reclaimed)
    }
}
