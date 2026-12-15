import Foundation

public enum CloudSyncPushVerification: Sendable {
    case strict, incremental

    public func permitsReuse(checkpoint: UUID?, lineage: FugueV2SnapshotLineage?) -> Bool {
        guard self == .incremental, let checkpoint, let lineage, lineage.isValid else { return false }
        return lineage.id == checkpoint
    }

    public static func matching(_ original: UUID?, current: UUID?) -> Self {
        guard let original, original == current else { return .strict }
        return .incremental
    }
}

public enum CloudSyncError: LocalizedError, Equatable {
    case credentialRestorePending
    case learningDataRestorePending
    case snapshotTrustRequired
    case snapshotRollback
    case unverifiedPublication

    public var errorDescription: String? {
        switch self {
        case .snapshotTrustRequired: return String(localized: "请先输入可信设备上的快照校验码。")
        case .snapshotRollback: return String(localized: "云端快照无法连接到本机已信任的版本，已停止合并。")
        case .unverifiedPublication: return String(localized: "无法确认云端已保存完整备份，本机更改已保留。")
        case .credentialRestorePending: return String(localized: "云端凭据尚未写入系统钥匙串。请解锁设备后重试同步，云端备份仍已保留。")
        case .learningDataRestorePending: return String(localized: "已合并可以保存的资料。英语学习资料或好友记忆尚未写入，请重新同步。")
        }
    }
}

/// An optional extension to format 3. Older clients ignore these keys and continue using
/// the revision digests. Invalid or unknown housekeeping data must not block a restore.
public struct FugueV2ManifestDocument: Codable, Sendable {
    public let manifest: FugueV2Manifest
    public let revisionRetention: WebDAVRevisionRetention?
    public let snapshotLineage: FugueV2SnapshotLineage?

    private enum CodingKeys: String, CodingKey { case revisionRetention, snapshotLineage }

    public init(manifest: FugueV2Manifest, revisionRetention: WebDAVRevisionRetention?, snapshotLineage: FugueV2SnapshotLineage? = nil) {
        self.manifest = manifest
        self.revisionRetention = revisionRetention
        self.snapshotLineage = snapshotLineage
    }

    public init(from decoder: Decoder) throws {
        let manifest = try FugueV2Manifest(from: decoder)
        self.manifest = manifest
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let retention = try? container.decode(WebDAVRevisionRetention.self, forKey: .revisionRetention)
        revisionRetention = retention.flatMap { $0.isValid(for: manifest) ? $0 : nil }
        snapshotLineage = try container.decodeIfPresent(FugueV2SnapshotLineage.self, forKey: .snapshotLineage)
        guard snapshotLineage?.isValid != false else { throw FugueV2CryptoError.invalidManifest }
    }

    public func encode(to encoder: Encoder) throws {
        try manifest.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(revisionRetention, forKey: .revisionRetention)
        try container.encodeIfPresent(snapshotLineage, forKey: .snapshotLineage)
    }
}

/// The manifest's authenticated ancestry is independent of server dates and validators.
public struct FugueV2SnapshotLineage: Codable, Equatable, Sendable {
    public static let maximumAncestors = 256
    public let id: UUID
    public let ancestors: [UUID]

    public init(id: UUID, ancestors: [UUID]) {
        self.id = id; self.ancestors = ancestors
    }

    public var isValid: Bool {
        ancestors.count <= Self.maximumAncestors && !ancestors.contains(id) && Set(ancestors).count == ancestors.count
    }

    public func includes(_ checkpoint: UUID) -> Bool { id == checkpoint || ancestors.contains(checkpoint) }

    public static func validate(_ lineage: Self?, exists: Bool = true, checkpoint: UUID?, allowLegacy: Bool = false) throws {
        if let checkpoint {
            guard exists, lineage?.includes(checkpoint) == true else { throw CloudSyncError.snapshotRollback }
        } else if exists && !(allowLegacy && lineage == nil) {
            throw CloudSyncError.snapshotTrustRequired
        }
    }

    public static func successor(of previous: Self?, localCheckpoint: UUID? = nil) -> Self {
        let history: [UUID]
        if let previous, localCheckpoint.map(previous.includes) != false {
            history = previous.ancestors + [previous.id]
        } else {
            history = localCheckpoint.map { [$0] } ?? []
        }
        return Self(id: UUID(), ancestors: Array(history.suffix(maximumAncestors)))
    }
}
