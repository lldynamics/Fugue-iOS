import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import os
import SwiftData
import FugueLLM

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
    var restorations: [SyncRestoration]? = nil
    var englishCoach: CoachPersistedState?
    var annotations: [ReadingAnnotation.Snapshot]?
    var workspaceDocuments: [WorkDocument]? = nil
    var standaloneProjects: [ChatProject]? = nil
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
    let snapshotLineage: FugueV2SnapshotLineage?
}

// MARK: - Partitioning & Digest Helpers

/// Owns verified import files for the life of a recovery preview.
final class BackupBlobStaging: Sendable {
    let store = CASBlobStore(rootDirectory: FileManager.default.temporaryDirectory
        .appendingPathComponent("fugue-preview-" + UUID().uuidString, isDirectory: true))

    private let prepared = OSAllocatedUnfairLock(initialState: [String: CASBlobStore.PreparedBlob]())

    deinit { try? FileManager.default.removeItem(at: store.rootDirectory) }

    func prepare(for archive: BackupArchive, drafts: [UUID: ChatDraft]?) async throws {
        let task = Task.detached(priority: .userInitiated) {
            try BackupService.validateRestoredAttachments(archive: archive, drafts: drafts, store: self.store)
            try self.prepare(FugueV2Packager.referencedDigests(in: archive, drafts: drafts))
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func prepare(_ digests: Set<String>) throws {
        for digest in digests {
            try Task.checkCancellation()
            if prepared.withLock({ $0[digest] != nil }) { continue }
            let file = try store.prepareBlob(forDigest: digest)
            prepared.withLock { $0[digest] = file }
        }
    }

    func commit(archive: BackupArchive, drafts: [UUID: ChatDraft]?, bookDigests: Set<String> = [],
                to destination: CASBlobStore = .shared) throws {
        try BackupService.validateRestoredAttachments(archive: archive, drafts: drafts, store: store)
        let digests = FugueV2Packager.referencedDigests(in: archive, drafts: drafts).union(bookDigests)
        // Inline legacy chapters may only acquire their digest during the import.
        try prepare(digests)
        for digest in digests {
            guard let file = prepared.withLock({ $0[digest] }) else { throw BackupError.unrecognizedFormat }
            try destination.publish(file)
        }
    }
}
