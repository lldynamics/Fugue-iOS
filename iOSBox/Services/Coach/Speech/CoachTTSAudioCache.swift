import CryptoKit
import Foundation

struct CoachTTSAudioCache: Sendable {
    let directory: URL

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("CoachTTSCache", isDirectory: true)
    }

    init(directory: URL = CoachTTSAudioCache.defaultDirectory) {
        self.directory = directory
    }

    nonisolated static func cacheKey(baseURL: String, model: String, voice: String, text: String) -> String {
        let raw = [
            baseURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            voice.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            text.trimmingCharacters(in: .whitespacesAndNewlines)
        ].joined(separator: "|")
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func cachedAudio(for key: String) -> Data? {
        let url = directory.appendingPathComponent(key + ".mp3")
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    func store(_ data: Data, for key: String, maxEntries: Int = 80) {
        guard !data.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(key + ".mp3")
        try? data.write(to: target, options: .atomic)
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), files.count > maxEntries else {
            return
        }
        let sorted = files.sorted {
            let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return d0 < d1
        }
        for stale in sorted.prefix(files.count - maxEntries) {
            try? fm.removeItem(at: stale)
        }
    }
}
