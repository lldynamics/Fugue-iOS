import Foundation
import FugueCore
import FuguePersistence
import Observation
import SwiftData

/// Independent `@Observable` S3 / R2 encrypted sync channel (`Fugue/v2` via `FugueV2S3SyncEngine`).
/// Never reaches into peer sync channels directly; cross-channel coordination lives solely in `CloudSyncRuntime`.
@MainActor
@Observable
final class S3SyncChannel {
    private enum StorageKeys {
        static let lastSyncEpoch = "iosbox.pref.s3LastSyncEpoch"
        static let autoSyncEnabled = "iosbox.pref.s3AutoSyncEnabled"
        static let autoSyncIntervalMinutes = "iosbox.pref.s3AutoSyncIntervalMinutes"
        static let lastRemoteETag = "iosbox.pref.s3LastRemoteETag"
        static let localChangeGeneration = "iosbox.s3.localChangeGeneration"
        static let syncedChangeGeneration = "iosbox.s3.syncedChangeGeneration"
    }

    static func resetStoredMetadataForRebuiltStore(in defaults: UserDefaults) {
        for key in [
            StorageKeys.lastRemoteETag,
            StorageKeys.lastSyncEpoch,
            StorageKeys.localChangeGeneration,
            StorageKeys.syncedChangeGeneration
        ] {
            defaults.removeObject(forKey: key)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let keychain: KeychainService
    @ObservationIgnored private let coldCache: ColdArchiveCache
    private let changeTracker: CloudSyncChangeTracker

    var isSyncing = false
    var lastSyncAt: Date?
    var lastSummary: String?
    var lastError: String?

    var autoSyncEnabled: Bool {
        didSet { defaults.set(autoSyncEnabled, forKey: StorageKeys.autoSyncEnabled) }
    }

    var autoSyncIntervalMinutes: Int {
        didSet {
            let clamped = max(5, min(1_440, autoSyncIntervalMinutes))
            if clamped != autoSyncIntervalMinutes {
                autoSyncIntervalMinutes = clamped
                return
            }
            defaults.set(clamped, forKey: StorageKeys.autoSyncIntervalMinutes)
        }
    }

    private(set) var lastRemoteETag: String {
        didSet { defaults.set(lastRemoteETag, forKey: StorageKeys.lastRemoteETag) }
    }

    var localChangeGeneration: UInt64 { changeTracker.localGeneration }
    var syncedChangeGeneration: UInt64 { changeTracker.syncedGeneration }
    var hasLocalChangesPending: Bool { changeTracker.hasPendingChanges }

    var isConfigured: Bool {
        S3SyncCredentialsStore.isConfigured(defaults: defaults, keychain: keychain)
    }

    init(
        defaults: UserDefaults = .standard,
        keychain: KeychainService = .shared,
        coldCache: ColdArchiveCache = .init(directory: URL.cachesDirectory.appendingPathComponent("S3ColdArchives"))
    ) {
        self.defaults = defaults
        self.keychain = keychain
        self.coldCache = coldCache
        let epoch = defaults.double(forKey: StorageKeys.lastSyncEpoch)
        if epoch > 0 { lastSyncAt = Date(timeIntervalSince1970: epoch) }
        self.autoSyncEnabled = defaults.bool(forKey: StorageKeys.autoSyncEnabled)
        let savedInterval = defaults.integer(forKey: StorageKeys.autoSyncIntervalMinutes)
        self.autoSyncIntervalMinutes = savedInterval >= 5 ? min(savedInterval, 1_440) : 15
        self.lastRemoteETag = defaults.string(forKey: StorageKeys.lastRemoteETag) ?? ""
        self.changeTracker = CloudSyncChangeTracker(
            defaults: defaults,
            localGenerationKey: StorageKeys.localChangeGeneration,
            syncedGenerationKey: StorageKeys.syncedChangeGeneration
        )
    }

    func resetInMemoryMetadata() {
        lastRemoteETag = ""
        lastSyncAt = nil
        changeTracker.reset()
    }

    func markLocalDataChanged() {
        changeTracker.markLocalChanged()
    }

    func testConnection(config: S3SyncConfig, accessKey: String, secretKey: String) async throws -> Bool {
        let transport = try S3SyncTransport(config: config, accessKeyID: accessKey, secretAccessKey: secretKey)
        let meta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
        return meta.exists
    }

    @discardableResult
    func syncIfNeeded(
        trigger: CloudSyncTrigger,
        context: ModelContext,
        transportOverride: (any SyncObjectTransport)? = nil,
        passphraseOverride: String? = nil,
        casStore: CASBlobStore = .shared,
        now: Date = .now
    ) async -> CloudSyncDecision {
        guard !isSyncing else { return .skipCooldown }
        guard !AppLockController.shared.effectiveIsLocked() else { return .skipCooldown }
        if transportOverride == nil {
            guard PersistenceController.canCommitUserData(in: context) else { return .skipCooldown }
        }
        if trigger != .manualSmart {
            guard autoSyncEnabled else { return .skipCooldown }
            if let lastSyncAt,
               now.timeIntervalSince(lastSyncAt) < TimeInterval(autoSyncIntervalMinutes * 60) {
                return .skipCooldown
            }
        }

        let transport: any SyncObjectTransport
        let passphrase: String
        let cacheScope: String
        if let transportOverride, let passphraseOverride {
            transport = transportOverride
            passphrase = passphraseOverride
            cacheScope = "override"
        } else {
            let config = S3SyncCredentialsStore.loadConfig(defaults: defaults)
            let creds = S3SyncCredentialsStore.loadCredentials(keychain: keychain)
            guard !creds.accessKey.isEmpty,
                  !creds.secretKey.isEmpty,
                  FugueV2Crypto.isValidExportPassword(creds.passphrase),
                  let built = try? S3SyncTransport(
                    config: config,
                    accessKeyID: creds.accessKey,
                    secretAccessKey: creds.secretKey
                  ) else {
                return .skipCooldown
            }
            transport = built
            passphrase = creds.passphrase
            cacheScope = FugueV2S3SyncEngine.cacheScope(for: config)
        }

        isSyncing = true
        lastError = nil
        defer { isSyncing = false }

        let syncTask = Task<CloudSyncDecision, Never> { @MainActor in
            await self.performSync(
                trigger: trigger,
                transport: transport,
                passphrase: passphrase,
                cacheScope: cacheScope,
                casStore: casStore,
                context: context,
                now: now
            )
        }
        return await trigger.waitForSync(syncTask, backgroundName: "FugueS3AutoSync")
    }

    private func performSync(
        trigger: CloudSyncTrigger,
        transport: any SyncObjectTransport,
        passphrase: String,
        cacheScope: String,
        casStore: CASBlobStore,
        context: ModelContext,
        now: Date
    ) async -> CloudSyncDecision {
        let targetGeneration = localChangeGeneration
        let localDirty = hasLocalChangesPending

        do {
            try flushPendingDeletionsIfNeeded(in: context)
            let remoteMeta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
            let remoteETag = remoteMeta.etag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let knownETag = lastRemoteETag.trimmingCharacters(in: .whitespacesAndNewlines)
            let remoteChanged = remoteMeta.exists && (remoteETag.isEmpty || knownETag.isEmpty || remoteETag != knownETag)

            let decision = CloudSyncDecisionPolicy.decide(
                trigger: trigger,
                remoteExists: remoteMeta.exists,
                remoteChanged: remoteChanged,
                hasStrongValidators: !remoteETag.isEmpty && !knownETag.isEmpty,
                requireStrongValidators: false,
                manualForcesPushOnRemoteChange: true,
                localDirty: localDirty,
                lastSyncAt: trigger == .manualSmart ? nil : lastSyncAt,
                cooldownSeconds: TimeInterval(autoSyncIntervalMinutes * 60),
                now: now
            )

            if decision == .skipCooldown {
                return .skipCooldown
            }

            if decision == .upToDate {
                recordCompletion(now: now, manifestETag: nil, targetGeneration: nil, summary: String(localized: "云端与本机已是最新状态。"))
                return .upToDate
            }

            var pulledCount = 0
            var expectedETag: String? = remoteMeta.exists ? remoteMeta.etag : nil
            var cachedKey: FugueV2S3SyncEngine.DerivedKeyContext? = nil

            if decision == .pullThenMerge || decision == .pullMergeThenPush {
                let pulled = try await pullAndApply(
                    passphrase: passphrase,
                    transport: transport,
                    cacheScope: cacheScope,
                    casStore: casStore,
                    cachedKey: cachedKey,
                    context: context
                )
                pulledCount = pulled.changedCount
                cachedKey = pulled.derivedKey
                expectedETag = pulled.manifestETag
                if let etag = pulled.manifestETag {
                    lastRemoteETag = etag
                }
            }

            if decision == .pushOnly || decision == .pullMergeThenPush {
                let report = try await pushWithConflictRetry(
                    passphrase: passphrase,
                    transport: transport,
                    cacheScope: cacheScope,
                    casStore: casStore,
                    expectedETag: expectedETag,
                    cachedKey: cachedKey,
                    context: context
                )
                recordCompletion(
                    now: now,
                    manifestETag: report.manifestETag,
                    targetGeneration: targetGeneration,
                    summary: String(localized: "同步完成：合并 \(pulledCount) 项，上传 \(report.uploadedBlobs) 个新对象（复用 \(report.skippedBlobs) 个）。")
                )
            } else {
                recordCompletion(
                    now: now,
                    manifestETag: nil,
                    targetGeneration: targetGeneration,
                    summary: String(localized: "已拉取并合并云端更新（\(pulledCount) 项）。")
                )
            }
            return decision
        } catch is CancellationError {
            return .skipCooldown
        } catch {
            FugueLog.sync.error("S3 auto-sync failed: \(EndpointRedactor.redactSecrets(in: error.localizedDescription), privacy: .public)")
            lastError = error.localizedDescription
            return .skipCooldown
        }
    }

    private func flushPendingDeletionsIfNeeded(in context: ModelContext) throws {
        if !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            try PendingSyncDeletions.flush(in: context.container, to: .shared)
        }
    }

    private func pullAndApply(
        passphrase: String,
        transport: any SyncObjectTransport,
        cacheScope: String,
        casStore: CASBlobStore,
        cachedKey: FugueV2S3SyncEngine.DerivedKeyContext?,
        context: ModelContext
    ) async throws -> (changedCount: Int, derivedKey: FugueV2S3SyncEngine.DerivedKeyContext, manifestETag: String?) {
        let staging = BackupBlobStaging()
        let pulled = try await FugueV2S3SyncEngine.pullPayload(
            password: passphrase,
            transport: transport,
            casStore: staging.store,
            reusableStore: casStore,
            coldCache: coldCache,
            coldCacheScope: cacheScope,
            cachedKey: cachedKey
        )
        let summary = try changeTracker.applyRemotePayload(
            pulled.payload,
            to: context,
            staging: staging,
            refreshOnlyWhenChanged: true
        )
        let changedCount = summary.conversations + summary.restoredConversations + summary.books
        return (changedCount, pulled.derivedKey, pulled.manifestETag)
    }

    private func recordCompletion(
        now: Date,
        manifestETag: String?,
        targetGeneration: UInt64?,
        summary: String
    ) {
        if let manifestETag {
            lastRemoteETag = manifestETag
        }
        if let targetGeneration {
            changeTracker.markSynced(upTo: targetGeneration)
        }
        lastSyncAt = now
        defaults.set(now.timeIntervalSince1970, forKey: StorageKeys.lastSyncEpoch)
        lastSummary = summary
    }

    private func pushWithConflictRetry(
        passphrase: String,
        transport: any SyncObjectTransport,
        cacheScope: String,
        casStore: CASBlobStore,
        expectedETag: String?,
        cachedKey: FugueV2S3SyncEngine.DerivedKeyContext?,
        context: ModelContext
    ) async throws -> FugueV2S3SyncEngine.PushReport {
        var currentExpected = expectedETag
        var activeKey = cachedKey
        for attempt in 0..<2 {
            let fullPayload = try await BackupService.makeV2Payload(
                context: context,
                tombstoneStore: .shared,
                includeSecrets: true,
                casStore: casStore
            )
            do {
                return try await FugueV2S3SyncEngine.pushPayload(
                    fullPayload,
                    password: passphrase,
                    transport: transport,
                    casStore: casStore,
                    expectedManifestETag: currentExpected,
                    cachedKey: activeKey
                )
            } catch S3SyncError.preconditionFailed where attempt == 0 {
                FugueLog.sync.notice("S3 manifest ETag conflict detected; pulling and merging before retry")
                // Another device published a newer revision concurrently: pull & merge before retrying push.
                let pulled = try await pullAndApply(
                    passphrase: passphrase,
                    transport: transport,
                    cacheScope: cacheScope,
                    casStore: casStore,
                    cachedKey: activeKey,
                    context: context
                )
                activeKey = pulled.derivedKey
                currentExpected = pulled.manifestETag
            }
        }
        throw S3SyncError.preconditionFailed
    }

    func smartSync(
        config: S3SyncConfig,
        accessKey: String,
        secretKey: String,
        passphrase: String,
        in context: ModelContext
    ) async throws -> String {
        guard !isSyncing else { return String(localized: "正在同步中") }
        guard !AppLockController.shared.effectiveIsLocked() else {
            throw WebDAVSyncError.credentialRestorePending
        }
        if !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            guard PersistenceController.canCommitUserData(in: context) else {
                return String(localized: "正在同步中")
            }
        }
        let transport = try S3SyncTransport(config: config, accessKeyID: accessKey, secretAccessKey: secretKey)
        let cacheScope = FugueV2S3SyncEngine.cacheScope(for: config)
        isSyncing = true
        lastError = nil
        defer { isSyncing = false }

        let targetGeneration = localChangeGeneration
        do {
            try flushPendingDeletionsIfNeeded(in: context)
            let remoteMeta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
            var pulledCount = 0
            var expectedETag: String? = nil
            var cachedKey: FugueV2S3SyncEngine.DerivedKeyContext? = nil

            if remoteMeta.exists {
                let pulled = try await pullAndApply(
                    passphrase: passphrase,
                    transport: transport,
                    cacheScope: cacheScope,
                    casStore: .shared,
                    cachedKey: cachedKey,
                    context: context
                )
                pulledCount = pulled.changedCount
                cachedKey = pulled.derivedKey
                expectedETag = pulled.manifestETag
            }

            let report = try await pushWithConflictRetry(
                passphrase: passphrase,
                transport: transport,
                cacheScope: cacheScope,
                casStore: .shared,
                expectedETag: expectedETag,
                cachedKey: cachedKey,
                context: context
            )
            let msg = String(localized: "同步完成：合并 \(pulledCount) 项，上传 \(report.uploadedBlobs) 个新对象（复用 \(report.skippedBlobs) 个）。")
            recordCompletion(
                now: Date(),
                manifestETag: report.manifestETag,
                targetGeneration: targetGeneration,
                summary: msg
            )
            return msg
        } catch {
            FugueLog.sync.error("S3 smartSync failed: \(EndpointRedactor.redactSecrets(in: error.localizedDescription), privacy: .public)")
            lastError = error.localizedDescription
            throw error
        }
    }
}
