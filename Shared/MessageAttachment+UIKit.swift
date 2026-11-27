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
        if let thumbDigest = thumbnailDigest,
           let thumbData = store.loadData(forDigest: thumbDigest) {
            let key = "cas-thumb:\(thumbDigest)" as NSString
            if let hit = Self.imageCache.object(forKey: key) {
                return hit
            }
            if let image = UIImage(data: thumbData) {
                Self.imageCache.setObject(image, forKey: key, cost: thumbData.count)
                return image
            }
        }
        if let blobDigest,
           let data = store.loadData(forDigest: blobDigest) {
            let key = "cas-blob:\(blobDigest)" as NSString
            if let hit = Self.imageCache.object(forKey: key) {
                return hit
            }
            if let source = Self.boundedImageSource(data: data),
               let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1_600,
                kCGImageSourceShouldCacheImmediately: true
               ] as CFDictionary) {
                let image = UIImage(cgImage: thumbnail)
                Self.imageCache.setObject(image, forKey: key, cost: thumbnail.bytesPerRow * thumbnail.height)
                return image
            }
        }
        guard let b64 = dataBase64, b64.utf8.count <= Self.maximumEncodedImageBytes else { return nil }
        let key = "\(id.uuidString):\(byteSize):\(b64.utf8.count):\(b64.prefix(16)):\(b64.suffix(16))" as NSString
        if let hit = Self.imageCache.object(forKey: key) {
            return hit
        }
        guard let source = Self.boundedImageSource(b64),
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
