import Foundation
import FuguePersistence

enum WebDAVSyncPolicy {
    static func isRemoteNewer(
        remote: WebDAVRemoteMetadata,
        knownETag: String,
        knownModifiedAt: Date?
    ) -> Bool {
        guard remote.exists else { return false }
        let cleanKnownETag = knownETag.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRemoteETag = remote.etag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanRemoteETag.isEmpty && !cleanKnownETag.isEmpty {
            return cleanRemoteETag != cleanKnownETag
        }
        if let remoteMod = remote.lastModified, let knownMod = knownModifiedAt {
            return floor(remoteMod.timeIntervalSince1970) != floor(knownMod.timeIntervalSince1970)
        }
        // A missing shared validator cannot establish that the remote representation is unchanged.
        return true
    }

    static func decide(
        trigger: CloudSyncTrigger,
        remote: WebDAVRemoteMetadata,
        knownETag: String,
        knownModifiedAt: Date?,
        localDirty: Bool,
        lastSyncAt: Date?,
        cooldownSeconds: TimeInterval,
        now: Date
    ) -> CloudSyncDecision {
        let remoteChanged = isRemoteNewer(
            remote: remote,
            knownETag: knownETag,
            knownModifiedAt: knownModifiedAt
        )
        let hasStrongValidators = WebDAVSyncService.isStrongETag(remote.etag)
            && WebDAVSyncService.isStrongETag(knownETag)
        return CloudSyncDecisionPolicy.decide(
            trigger: trigger,
            remoteExists: remote.exists,
            remoteChanged: remoteChanged,
            hasStrongValidators: hasStrongValidators,
            requireStrongValidators: true,
            manualForcesPushOnRemoteChange: false,
            localDirty: localDirty,
            lastSyncAt: lastSyncAt,
            cooldownSeconds: cooldownSeconds,
            now: now
        )
    }
}
