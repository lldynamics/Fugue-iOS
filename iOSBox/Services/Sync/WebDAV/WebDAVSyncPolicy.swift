import Foundation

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
        if trigger != .manualSmart,
           let lastSyncAt,
           now.timeIntervalSince(lastSyncAt) < max(0, cooldownSeconds) {
            return .skipCooldown
        }

        let remoteChanged = isRemoteNewer(
            remote: remote,
            knownETag: knownETag,
            knownModifiedAt: knownModifiedAt
        )

        if !remote.exists {
            return (localDirty || trigger == .manualSmart || lastSyncAt == nil) ? .pushOnly : .upToDate
        }
        if !WebDAVSyncService.isStrongETag(remote.etag) || !WebDAVSyncService.isStrongETag(knownETag) {
            // A weak tag or matching second cannot establish byte-for-byte equality.
            return localDirty || trigger == .manualSmart ? .pullMergeThenPush : .pullThenMerge
        }
        if remoteChanged && localDirty { return .pullMergeThenPush }
        if remoteChanged { return .pullThenMerge }
        if localDirty || trigger == .manualSmart { return .pushOnly }
        return .upToDate
    }
}
