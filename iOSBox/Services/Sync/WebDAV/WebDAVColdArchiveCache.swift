import CryptoKit
import Foundation
import FugueCore
import FuguePersistence

/// Stores only the server's ciphertext. The manifest digest names the entry, and every
/// read still authenticates with the current server key and verifies the plaintext digest.
typealias WebDAVColdArchiveCache = ColdArchiveCache

struct ColdArchiveCache: Sendable {
    let directory: URL

    func location(scope: String, digest: String) -> URL {
        directory.appendingPathComponent(scope, isDirectory: true).appendingPathComponent(digest)
    }

    func read(scope: String, digest: String, key: SymmetricKey, limit: Int) -> Data? {
        let url = location(scope: scope, digest: digest)
        guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              bytes <= FugueV2Constants.maximumArchiveBytes + 1024 * 1024,
              let ciphertext = try? Data(contentsOf: url, options: .mappedIfSafe),
              let raw = try? FugueV2Crypto.openAndDecompress(ciphertext, using: key, aadContext: "cold-archive", maxBytes: limit),
              FugueV2Crypto.sha256Hex(of: raw) == digest else { return nil }
        return raw
    }

    func store(_ ciphertext: Data, scope: String, digest: String) {
        let url = location(scope: scope, digest: digest)
        let folder = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try ciphertext.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            for other in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                where other.lastPathComponent != digest && CASBlobStore.isValidDigest(other.lastPathComponent) {
                try? FileManager.default.removeItem(at: other)
            }
        } catch {
            // A purge or full cache volume never prevents applying an authenticated remote snapshot.
        }
    }
}
