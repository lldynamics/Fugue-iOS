import CryptoKit
import Foundation
import FugueLLM

// MARK: - Lightweight Attachment Metadata Cache

final class AttachmentSearchMetadataCache: @unchecked Sendable {
    static let shared = AttachmentSearchMetadataCache()

    private struct Entry {
        let byteCount: Int
        let digest: SHA256.Digest
        let fileNames: [String]
        let joinedNames: String
    }

    private struct FileNameProbe: Decodable {
        let fileName: String
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    private let maxEntries = 4_096

    func fileNames(for messageID: UUID, data: Data) -> [String] {
        entry(for: messageID, data: data)?.fileNames ?? []
    }

    func joinedFileNames(for messageID: UUID, data: Data, digest: SHA256.Digest? = nil) -> String {
        entry(for: messageID, data: data, digest: digest)?.joinedNames ?? ""
    }

    private func entry(for messageID: UUID, data: Data, digest supplied: SHA256.Digest? = nil) -> Entry? {
        guard !data.isEmpty else { return nil }
        let count = data.count
        let digest = supplied ?? SHA256.hash(data: data)
        if let hit = lock.withLock({ entries[messageID] }),
           hit.byteCount == count,
           hit.digest == digest {
            return hit
        }

        let names: [String] = autoreleasepool {
            guard let parsed = try? JSONDecoder().decode([FileNameProbe].self, from: data),
                  !parsed.isEmpty else {
                return []
            }
            return parsed.map(\.fileName)
        }
        let entry = Entry(byteCount: count, digest: digest, fileNames: names, joinedNames: names.joined(separator: " "))
        lock.withLock {
            if entries.count >= maxEntries {
                entries.removeAll(keepingCapacity: true)
            }
            entries[messageID] = entry
        }
        return entry
    }
}
