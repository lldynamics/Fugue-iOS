import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import Observation
import SwiftData

enum CloudSyncTrigger: Equatable, Sendable {
    case foreground
    case background
    case manualSmart

    @MainActor
    func waitForSync<Result: Sendable>(_ task: Task<Result, Never>, backgroundName: String) async -> Result {
        let lease = self == .background ? BackgroundExecutionLease(taskName: backgroundName) : nil
        let id = lease?.acquire { task.cancel() }
        defer { if let id { lease?.release(id) } }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

enum CloudSyncDecision: Equatable, Sendable {
    case skipCooldown
    case pullThenMerge
    case pushOnly
    case pullMergeThenPush
    case upToDate
}

/// Shared monotonic dirty-generation tracker persisted to `UserDefaults` with
/// re-entrancy suppression while applying remote merges.
@MainActor
@Observable
final class CloudSyncChangeTracker {
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let localGenerationKey: String
    @ObservationIgnored private let syncedGenerationKey: String
    @ObservationIgnored private(set) var isApplyingRemoteMerge = false

    private(set) var localGeneration: UInt64 {
        didSet { defaults.set(NSNumber(value: localGeneration), forKey: localGenerationKey) }
    }

    private(set) var syncedGeneration: UInt64 {
        didSet { defaults.set(NSNumber(value: syncedGeneration), forKey: syncedGenerationKey) }
    }

    init(
        defaults: UserDefaults = .standard,
        localGenerationKey: String,
        syncedGenerationKey: String
    ) {
        self.defaults = defaults
        self.localGenerationKey = localGenerationKey
        self.syncedGenerationKey = syncedGenerationKey
        self.localGeneration = (defaults.object(forKey: localGenerationKey) as? NSNumber)?.uint64Value ?? 0
        self.syncedGeneration = (defaults.object(forKey: syncedGenerationKey) as? NSNumber)?.uint64Value ?? 0
    }

    var hasPendingChanges: Bool {
        localGeneration != syncedGeneration
    }

    func markLocalChanged() {
        guard !isApplyingRemoteMerge else { return }
        localGeneration &+= 1
    }

    func markSynced(upTo generation: UInt64) {
        syncedGeneration = generation
    }

    func markAllSynced() {
        syncedGeneration = localGeneration
    }

    func reset() {
        localGeneration = 0
        syncedGeneration = 0
    }

    func withRemoteMergeSuppressed<T>(_ body: () throws -> T) rethrows -> T {
        let previous = isApplyingRemoteMerge
        isApplyingRemoteMerge = true
        defer { isApplyingRemoteMerge = previous }
        return try body()
    }

    func applyRemotePayload(
        _ payload: EncryptedBackupService.FullPayload,
        to context: ModelContext,
        staging: BackupBlobStaging? = nil,
        profileScope: String = "default",
        restoreSecret: (String, String) -> Bool = KeychainService.shared.restoreSecretIfMissing,
        refreshOnlyWhenChanged: Bool = false,
        forceWidgetReload: Bool = false
    ) throws -> ImportSummary {
        let summary = try withRemoteMergeSuppressed {
            try EncryptedBackupService.applyDecryptedPayload(
                payload,
                to: context,
                tombstonePolicy: .enforce(.shared),
                profileScope: profileScope,
                staging: staging,
                restoreSecret: restoreSecret
            )
        }
        let changedCount = summary.conversations + summary.restoredConversations + summary.books + summary.deleted
        if !refreshOnlyWhenChanged || changedCount > 0 {
            if !refreshOnlyWhenChanged || !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
                SearchIndexer.shared.scheduleRebuild(in: context.container)
            }
            WidgetSnapshotService.shared.sync(context: context, forceReload: forceWidgetReload)
        }
        return summary
    }
}

enum CloudSyncDecisionPolicy {
    static func decide(
        trigger: CloudSyncTrigger,
        remoteExists: Bool,
        remoteChanged: Bool,
        hasStrongValidators: Bool,
        requireStrongValidators: Bool,
        manualForcesPushOnRemoteChange: Bool,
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
        if !remoteExists {
            return (localDirty || trigger == .manualSmart || lastSyncAt == nil) ? .pushOnly : .upToDate
        }
        if requireStrongValidators && !hasStrongValidators {
            return (localDirty || trigger == .manualSmart) ? .pullMergeThenPush : .pullThenMerge
        }
        if remoteChanged && (localDirty || (manualForcesPushOnRemoteChange && trigger == .manualSmart)) {
            return .pullMergeThenPush
        }
        if remoteChanged {
            return .pullThenMerge
        }
        if localDirty || trigger == .manualSmart {
            return .pushOnly
        }
        return .upToDate
    }
}

enum FugueV2SyncSupport {
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    @discardableResult
    static func validateKDF(
        _ kdf: FugueV2KDFDocument,
        allowedFormatVersions: ClosedRange<Int>,
        minimumIterations: UInt32? = nil,
        requireMinimumSaltLength: Bool = true,
        invalidFormatError: any Error
    ) throws -> Data {
        guard kdf.isEncrypted,
              kdf.algorithm == FugueV2Constants.kdfAlgorithm,
              allowedFormatVersions.contains(kdf.formatVersion),
              let salt = Data(base64Encoded: kdf.saltBase64),
              !requireMinimumSaltLength || salt.count >= 16 else {
            throw invalidFormatError
        }
        if let minimumIterations, kdf.iterations < minimumIterations {
            throw FugueV2CryptoError.invalidKDF
        }
        return salt
    }

    static func resolveColdArchive(
        digest: String,
        key: SymmetricKey,
        maxBytes: Int,
        cachedDigest: String? = nil,
        cachedPlainData: Data? = nil,
        coldCache: ColdArchiveCache?,
        cacheScope: String,
        mismatchError: any Error,
        download: () async throws -> Data
    ) async throws -> (data: Data, reusedCache: Bool) {
        let normalizedDigest = digest.lowercased()
        if let cachedDigest, cachedDigest.lowercased() == normalizedDigest,
           let cachedPlainData,
           cachedPlainData.count <= maxBytes,
           FugueV2Crypto.sha256Hex(of: cachedPlainData) == normalizedDigest {
            return (cachedPlainData, true)
        }
        if let cached = coldCache?.read(
            scope: cacheScope,
            digest: normalizedDigest,
            key: key,
            limit: maxBytes
        ) {
            return (cached, true)
        }
        let ciphertext = try await download()
        let decoded = try FugueV2Crypto.openAndDecompress(
            ciphertext,
            using: key,
            aadContext: "cold-archive",
            maxBytes: maxBytes
        )
        guard FugueV2Crypto.sha256Hex(of: decoded) == normalizedDigest else {
            throw mismatchError
        }
        coldCache?.store(ciphertext, scope: cacheScope, digest: normalizedDigest)
        return (decoded, false)
    }

    @discardableResult
    static func runBoundedConcurrency<Item: Sendable, Output: Sendable>(
        _ items: [Item],
        maxConcurrency: Int,
        operation: @escaping @Sendable (Item) async throws -> Output
    ) async throws -> [Output] {
        guard !items.isEmpty else { return [] }
        let limit = min(max(1, maxConcurrency), items.count)
        var nextIndex = 0
        var results: [Output] = []
        results.reserveCapacity(items.count)
        try await withThrowingTaskGroup(of: Output.self) { group in
            for _ in 0..<limit {
                let item = items[nextIndex]
                nextIndex += 1
                group.addTask { try await operation(item) }
            }
            while let result = try await group.next() {
                results.append(result)
                if nextIndex < items.count {
                    let item = items[nextIndex]
                    nextIndex += 1
                    group.addTask { try await operation(item) }
                }
            }
        }
        return results
    }

    static func loadAndSealBlob(
        digest: String,
        casStore: CASBlobStore,
        key: SymmetricKey
    ) throws -> Data {
        let lower = digest.lowercased()
        guard let raw = casStore.loadData(forDigest: lower),
              FugueV2Crypto.sha256Hex(of: raw) == lower else {
            throw BackupError.unrecognizedFormat
        }
        return try FugueV2Crypto.sealBlob(raw, digest: lower, using: key)
    }

    static func openVerifiedBlob(
        _ encrypted: Data,
        digest: String,
        key: SymmetricKey
    ) throws -> Data {
        let lower = digest.lowercased()
        let plain = try FugueV2Crypto.openBlob(encrypted, digest: lower, using: key)
        guard FugueV2Crypto.sha256Hex(of: plain) == lower else {
            throw EncryptedBackupError.wrongPasswordOrCorrupted
        }
        return plain
    }
}
