import Foundation
import FugueCore
import ImageIO
import UIKit

extension MessageAttachment {
    private nonisolated(unsafe) static let imageCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 32 * 1024 * 1024
        cache.countLimit = 24
        return cache
    }()

    var cachedImage: UIImage? {
        cachedImage(from: .shared)
    }

    func cachedImage(from store: CASBlobStore) -> UIImage? {
        guard kind == .image else { return nil }
        let key: NSString
        let data: Data
        if let blobDigest {
            key = "cas-blob:\(blobDigest)" as NSString
            if let hit = Self.imageCache.object(forKey: key) { return hit }
            guard let url = try? store.fileURL(forDigest: blobDigest),
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= Self.maximumEncodedImageBytes,
                  let bytes = store.loadData(forDigest: blobDigest) else { return nil }
            data = bytes
        } else {
            guard let b64 = dataBase64, b64.utf8.count <= Self.maximumEncodedImageBytes,
                  let bytes = Data(base64Encoded: b64) else { return nil }
            key = "cas-blob:\(CASBlobStore.sha256Hex(of: bytes))" as NSString
            if let hit = Self.imageCache.object(forKey: key) { return hit }
            data = bytes
        }
        guard let source = Self.boundedImageSource(data: data),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1_600,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let image = UIImage(cgImage: thumbnail)
        Self.imageCache.setObject(image, forKey: key, cost: thumbnail.bytesPerRow * thumbnail.height)
        return image
    }
}
