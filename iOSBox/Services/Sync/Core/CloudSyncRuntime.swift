import Foundation
import FugueCore
import SwiftData

/// Composition root coordinating the independent `webDAV` and `s3` sync channels.
/// Replaces direct WebDAV -> S3 singleton coupling with a single explicit hub mounted at `AppEnvironment.sync`.
@MainActor
final class CloudSyncRuntime {
    static let shared = CloudSyncRuntime()

    let webDAV: WebDAVSyncChannel
    let s3: S3SyncChannel

    init(
        defaults: UserDefaults = .standard,
        keychain: KeychainService = .shared,
        coldCache: WebDAVColdArchiveCache = .init(directory: URL.cachesDirectory.appendingPathComponent("WebDAVColdArchives")),
        restoreSecret: @escaping (String, String) -> Bool = KeychainService.shared.restoreSecretIfMissing
    ) {
        self.webDAV = WebDAVSyncChannel(defaults: defaults, coldCache: coldCache, restoreSecret: restoreSecret)
        self.s3 = S3SyncChannel(defaults: defaults, keychain: keychain)
    }

    func markLocalDataChanged() {
        webDAV.markLocalDataChanged()
        s3.markLocalDataChanged()
    }

    func markWorkspaceChanged(in context: ModelContext, preferences: AppPreferences = .shared) {
        guard !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return }
        webDAV.markWorkspaceChanged(in: context, preferences: preferences)
        s3.markLocalDataChanged()
    }

    func syncAllIfNeeded(
        trigger: CloudSyncTrigger,
        context: ModelContext,
        preferences: AppPreferences? = nil
    ) async {
        await webDAV.syncIfNeeded(trigger: trigger, context: context, preferences: preferences)
        _ = await s3.syncIfNeeded(trigger: trigger, context: context)
    }

    static func resetAllAfterStoreRebuild(
        in defaults: UserDefaults = .standard,
        preferences suppliedPreferences: AppPreferences? = nil
    ) {
        WebDAVSyncChannel.resetStoredMetadataForRebuiltStore(in: defaults, preferences: suppliedPreferences)
        S3SyncChannel.resetStoredMetadataForRebuiltStore(in: defaults)
        if defaults === UserDefaults.standard {
            shared.webDAV.resetInMemoryMetadata()
            shared.s3.resetInMemoryMetadata()
        }
    }

    func resetAfterStoreRebuild(preferences suppliedPreferences: AppPreferences? = nil, in defaults: UserDefaults) {
        WebDAVSyncChannel.resetStoredMetadataForRebuiltStore(in: defaults, preferences: suppliedPreferences)
        S3SyncChannel.resetStoredMetadataForRebuiltStore(in: defaults)
        webDAV.resetInMemoryMetadata()
        s3.resetInMemoryMetadata()
    }
}
