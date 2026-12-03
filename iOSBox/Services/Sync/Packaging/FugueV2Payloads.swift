import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import SwiftData

// MARK: - V2 Hot / Cold Payloads

struct FugueV2HotStatePayload: Codable {
    var formatVersion: Int = FugueV2Constants.formatVersion
    var webDAVRevisionID: UUID? = nil
    var exportedAt: Date
    var appVersion: String
    var providers: [ProviderBackup]
    var presets: [PresetBackup]
    var hotConversations: [ConversationBackup]
    var requests: [RequestRecord.Snapshot]?
    var memories: [PersonalMemory.Snapshot]?
    var books: [BookVolume.Snapshot]?
    var personaProfiles: [GroupMember]?
    var shelfPositions: [ShelfReadingState.Position]?
    var tombstones: [SyncTombstone]?
    var englishCoach: EnglishCoachStore.PersistedState?
    var annotations: [ReadingAnnotation.Snapshot]?
    var memoryCollections: [NamedMemoryCollection]?
    var friendMemories: FriendMemoryStore.PersistedState?
    var blindCases: [BlindCase]? = nil
    var capabilityProbes: [CapabilityProbe.Snapshot]? = nil
    var mcpServers: [MCPServerConfig]? = nil
    var providerSecrets: [EncryptedBackupService.ProviderSecretBundle]?
    var tavilyAPIKey: String?
    var extraSearchSecrets: [String: String]? = nil
    var searxngBaseURL: String? = nil
    var mcpBearerTokens: [String: String]? = nil
    var s3SyncConfig: S3SyncConfig? = nil
    var s3SyncSecrets: [String: String]? = nil
    var drafts: [UUID: ChatDraft]?
}

struct FugueV2ColdArchivePayload: Codable {
    var formatVersion: Int = FugueV2Constants.formatVersion
    var webDAVRevisionID: UUID? = nil
    var conversations: [ConversationBackup]
}

struct FugueV2SyncPushStats: Equatable, Sendable {
    var uploadedBlobCount: Int = 0
    var skippedBlobCount: Int = 0
    var uploadedColdArchive: Bool = false
    var uploadedHotState: Bool = false
    var uploadedManifest: Bool = false
}

struct FugueV2SyncPullResult {
    let payload: EncryptedBackupService.FullPayload
    let manifest: FugueV2Manifest
    let manifestMetadata: WebDAVRemoteMetadata
    let downloadedBlobCount: Int
    let reusedCachedColdArchive: Bool
    let snapshotLineage: WebDAVSnapshotLineage?
}

// MARK: - Partitioning & Digest Helpers

/// Owns verified import files for the life of a recovery preview.
final class BackupBlobStaging: Sendable {
    let store = CASBlobStore(rootDirectory: FileManager.default.temporaryDirectory
        .appendingPathComponent("fugue-preview-" + UUID().uuidString, isDirectory: true))

    deinit { try? FileManager.default.removeItem(at: store.rootDirectory) }

    func commit(archive: BackupArchive, drafts: [UUID: ChatDraft]?, bookDigests: Set<String> = [],
                to destination: CASBlobStore = .shared) throws {
        try BackupService.validateRestoredAttachments(archive: archive, drafts: drafts, store: store)
        let digests = FugueV2Packager.referencedDigests(in: archive, drafts: drafts).union(bookDigests)
        for digest in digests {
            guard try store.retainVerifiedBlob(digest: digest) else { throw BackupError.unrecognizedFormat }
        }
        for digest in digests {
            guard let bytes = store.loadData(forDigest: digest) else { throw BackupError.unrecognizedFormat }
            try destination.restoreData(bytes, digest: digest)
        }
    }
}
