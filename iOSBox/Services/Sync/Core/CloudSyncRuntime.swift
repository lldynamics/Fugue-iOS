import Foundation
import FugueCore
import SwiftData

@MainActor
final class CloudSyncRuntime {
    static let shared = CloudSyncRuntime()

    let webDAV: WebDAVSyncChannel

    init(
        defaults: UserDefaults = .standard,
        coldCache: WebDAVColdArchiveCache = .init(directory: URL.cachesDirectory.appendingPathComponent("WebDAVColdArchives")),
        restoreSecret: @escaping (String, String) -> Bool = KeychainService.shared.restoreSecretIfMissing
    ) {
        self.webDAV = WebDAVSyncChannel(defaults: defaults, coldCache: coldCache, restoreSecret: restoreSecret)
    }

    func markLocalDataChanged() {
        webDAV.markLocalDataChanged()
    }

    func markWorkspaceChanged(in context: ModelContext, preferences: AppPreferences = .shared) {
        guard !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return }
        webDAV.markWorkspaceChanged(in: context, preferences: preferences)
    }

    func syncAllIfNeeded(
        trigger: CloudSyncTrigger,
        context: ModelContext,
        preferences: AppPreferences? = nil
    ) async {
        await webDAV.syncIfNeeded(trigger: trigger, context: context, preferences: preferences)
    }

    static func resetAllAfterStoreRebuild(
        in defaults: UserDefaults = .standard,
        preferences suppliedPreferences: AppPreferences? = nil
    ) {
        WebDAVSyncChannel.resetStoredMetadataForRebuiltStore(in: defaults, preferences: suppliedPreferences)
        if defaults === UserDefaults.standard {
            shared.webDAV.resetInMemoryMetadata()
        }
    }

    func resetAfterStoreRebuild(preferences suppliedPreferences: AppPreferences? = nil, in defaults: UserDefaults) {
        WebDAVSyncChannel.resetStoredMetadataForRebuiltStore(in: defaults, preferences: suppliedPreferences)
        webDAV.resetInMemoryMetadata()
    }
}
