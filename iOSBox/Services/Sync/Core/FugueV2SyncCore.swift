import Foundation
import FuguePersistence

struct SyncCheckpointStore {
    let defaults: UserDefaults

    private func file(for scope: String) throws -> URL? {
        guard defaults === UserDefaults.standard else { return nil }
        guard let base = SyncTombstoneStore.defaultFileURL() else { throw BackupError.storageUnavailable }
        return base.deletingLastPathComponent().appendingPathComponent("WebDAVCheckpoints", isDirectory: true)
            .appendingPathComponent(scope)
    }

    func read(_ scope: String) throws -> UUID? {
        if let url = try file(for: scope) {
            do { return try JSONDecoder().decode(UUID.self, from: Data(contentsOf: url)) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        }
        guard let value = defaults.string(forKey: "iosbox.webdav.snapshot.\(scope)") else { return nil }
        guard let id = UUID(uuidString: value) else { throw CloudSyncError.snapshotRollback }
        return id
    }

    func record(_ id: UUID, scope: String) throws {
        if let url = try file(for: scope) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(id).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } else {
            defaults.set(id.uuidString, forKey: "iosbox.webdav.snapshot.\(scope)")
        }
    }
}
