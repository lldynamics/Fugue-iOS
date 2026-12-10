import Foundation
import FugueCore
import FuguePersistence
import Observation
import SwiftData

struct S3AuthorizedTransport: SyncObjectTransport {
    let base: any SyncObjectTransport
    let validate: @MainActor @Sendable () throws -> Void

    func headObject(relativePath: String) async throws -> SyncObjectMetadata {
        try await validate(); let value = try await base.headObject(relativePath: relativePath); try await validate(); return value
    }
    func getObject(relativePath: String, maxBytes: Int) async throws -> (data: Data, metadata: SyncObjectMetadata) {
        try await validate(); let value = try await base.getObject(relativePath: relativePath, maxBytes: maxBytes); try await validate(); return value
    }
    func putObject(relativePath: String, data: Data, contentType: String, ifMatch: String?, ifNoneMatch: String?) async throws -> SyncObjectMetadata {
        try await validate()
        let value = try await base.putObject(relativePath: relativePath, data: data, contentType: contentType, ifMatch: ifMatch, ifNoneMatch: ifNoneMatch)
        try await validate(); return value
    }
    func listObjects(prefix: String, maxKeys: Int) async throws -> [String] {
        try await validate(); let value = try await base.listObjects(prefix: prefix, maxKeys: maxKeys); try await validate(); return value
    }
    func deleteObject(relativePath: String, ifMatch: String?) async throws {
        try await validate(); try await base.deleteObject(relativePath: relativePath, ifMatch: ifMatch); try await validate()
    }
}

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
    @ObservationIgnored private var syncAuthorizationGeneration: UInt64 = 0
    @ObservationIgnored private var activeAuthorizationCheck: (@MainActor @Sendable () throws -> Void)?
    @ObservationIgnored private var cancelActiveSync: (() -> Void)?
    @ObservationIgnored private var activeRequiresAuto = false
    @ObservationIgnored private var credentialObserver: NotificationObserverToken?
    @ObservationIgnored private var authorizationObserver: NotificationObserverToken?
    @ObservationIgnored private var mcpObserver: NotificationObserverToken?
    private let changeTracker: CloudSyncChangeTracker

    var isSyncing = false
    var lastSyncAt: Date?
    var lastSummary: String?
    var lastError: String?

    var autoSyncEnabled: Bool {
        didSet {
            if oldValue != autoSyncEnabled {
                syncAuthorizationGeneration &+= 1
                if !autoSyncEnabled && activeRequiresAuto { cancelActiveSync?() }
            }
            defaults.set(autoSyncEnabled, forKey: StorageKeys.autoSyncEnabled)
        }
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
        credentialObserver = NotificationObserverToken(name: .iosBoxCredentialsChanged, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.cancelIfAuthorizationChanged() }
        }
        authorizationObserver = NotificationObserverToken(name: .iosBoxS3AuthorizationChanged, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.cancelIfAuthorizationChanged() }
        }
        mcpObserver = NotificationObserverToken(name: .iosBoxMCPAuthorizationChanged, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.cancelIfAuthorizationChanged() }
        }
    }

    private func cancelIfAuthorizationChanged() {
        guard let check = activeAuthorizationCheck else { return }
        if (try? check()) == nil { cancelActiveSync?() }
    }

    func resetInMemoryMetadata() {
        lastRemoteETag = ""
        lastSyncAt = nil
        changeTracker.reset()
    }

    func markLocalDataChanged() {
        changeTracker.markLocalChanged()
    }

    private var checkpoints: SyncCheckpointStore { .init(channel: .s3, defaults: defaults) }

    func trustedSnapshotCode(for config: S3SyncConfig) throws -> UUID? {
        try checkpoints.read(FugueV2S3SyncEngine.cacheScope(for: config))
    }

    func testConnection(config: S3SyncConfig, accessKey: String, secretKey: String) async throws -> Bool {
        let transport = try S3SyncTransport(config: config, accessKeyID: accessKey, secretAccessKey: secretKey)
        let meta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
        return meta.exists
    }

    private func configurationValidator(
        config: S3SyncConfig?, accessKey: String?, secretKey: String?, passphrase: String?, requireAuto: Bool
    ) -> @MainActor @Sendable () throws -> Void {
        let revision = S3SyncCredentialsStore.authorizationRevision(defaults: defaults)
        let generation = syncAuthorizationGeneration
        let lockGeneration = AppLockController.shared.lockGeneration
        return { [weak self] in
            guard let self, !AppLockController.shared.effectiveIsLocked(),
                  AppLockController.shared.lockGeneration == lockGeneration,
                  !requireAuto || (self.autoSyncEnabled && self.syncAuthorizationGeneration == generation) else {
                throw AppCompliance.RequestChanged()
            }
            if let config, let accessKey, let secretKey, let passphrase {
                let current = try S3SyncCredentialsStore.snapshot(defaults: self.defaults, keychain: self.keychain)
                guard !S3SyncCredentialsStore.hasPendingCredentialPair(defaults: self.defaults, keychain: self.keychain),
                      S3SyncCredentialsStore.authorizationRevision(defaults: self.defaults) == revision,
                      current.config == config,
                      current.accessKey == accessKey, current.secretKey == secretKey, current.passphrase == passphrase else {
                    throw AppCompliance.RequestChanged()
                }
            }
        }
    }

    @discardableResult
    func syncIfNeeded(
        trigger: CloudSyncTrigger,
        context: ModelContext,
        transportOverride: (any SyncObjectTransport)? = nil,
        passphraseOverride: String? = nil,
        casStore: CASBlobStore = .shared,
        now: Date = .now,
        pushVerification: CloudSyncPushVerification = .strict
    ) async -> CloudSyncDecision {
        guard !isSyncing else { return .skipCooldown }
        guard !AppLockController.shared.effectiveIsLocked() else { return .skipCooldown }
        guard PersistenceController.canCommitUserData(in: context) else { return .skipCooldown }
        if trigger != .manualSmart {
            guard autoSyncEnabled else { return .skipCooldown }
            if let lastSyncAt,
               now.timeIntervalSince(lastSyncAt) < TimeInterval(autoSyncIntervalMinutes * 60) {
                return .skipCooldown
            }
        }

        let baseTransport: any SyncObjectTransport
        let passphrase: String
        let cacheScope: String
        let validate: @MainActor @Sendable () throws -> Void
        if let transportOverride, let passphraseOverride {
            baseTransport = transportOverride
            passphrase = passphraseOverride
            cacheScope = "override"
            validate = configurationValidator(config: nil, accessKey: nil, secretKey: nil, passphrase: nil,
                                              requireAuto: trigger != .manualSmart)
        } else {
            guard let pair = try? S3SyncCredentialsStore.snapshot(defaults: defaults, keychain: keychain) else {
                lastError = String(localized: "无法读取 S3 凭据，请解锁设备并重试。")
                return .skipCooldown
            }
            do { _ = try pair.config.validatedEndpointURL() } catch {
                lastError = error.localizedDescription
                return .skipCooldown
            }
            guard !pair.accessKey.isEmpty, !pair.secretKey.isEmpty,
                  FugueV2Crypto.isValidExportPassword(pair.passphrase) else {
                lastError = String(localized: "S3 同步配置或凭据不完整，请在设置中检查。")
                return .skipCooldown
            }
            let config = pair.config
            let check = configurationValidator(config: config, accessKey: pair.accessKey, secretKey: pair.secretKey,
                                               passphrase: pair.passphrase, requireAuto: trigger != .manualSmart)
            let built: S3SyncTransport
            do {
                built = try S3SyncTransport(
                    config: config,
                    accessKeyID: pair.accessKey,
                    secretAccessKey: pair.secretKey,
                    validateBeforeRequest: check
                )
            } catch {
                lastError = error.localizedDescription
                return .skipCooldown
            }
            baseTransport = built
            passphrase = pair.passphrase
            cacheScope = FugueV2S3SyncEngine.cacheScope(for: config)
            validate = check
        }
        let transport = S3AuthorizedTransport(base: baseTransport, validate: validate)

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
                now: now,
                pushVerification: trigger == .manualSmart ? pushVerification : .strict,
                validate: validate
            )
        }
        activeAuthorizationCheck = validate
        activeRequiresAuto = trigger != .manualSmart
        cancelActiveSync = { syncTask.cancel() }
        defer { activeAuthorizationCheck = nil; cancelActiveSync = nil; activeRequiresAuto = false }
        return await trigger.waitForSync(syncTask, backgroundName: "FugueS3AutoSync")
    }

    private func performSync(
        trigger: CloudSyncTrigger,
        transport: any SyncObjectTransport,
        passphrase: String,
        cacheScope: String,
        casStore: CASBlobStore,
        context: ModelContext,
        now: Date,
        pushVerification: CloudSyncPushVerification,
        validate: @escaping @MainActor @Sendable () throws -> Void
    ) async -> CloudSyncDecision {
        do {
            try validate()
            try flushPendingDeletionsIfNeeded(in: context)
            let targetGeneration = localChangeGeneration
            let localDirty = hasLocalChangesPending
            let remoteMeta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
            var checkpoint = try checkpoints.read(cacheScope)
            let reuseCheckpoint = pushVerification == .incremental ? checkpoint : nil
            if remoteMeta.exists && checkpoint == nil {
                let proof = SyncInitializationProof(kind: "s3", scope: cacheScope)
                guard let recovered = try await FugueV2S3SyncEngine.recoverInitialCheckpoint(
                    password: passphrase, transport: transport, proof: proof
                ) else { throw CloudSyncError.snapshotTrustRequired }
                try validate()
                try checkpoints.record(recovered, scope: cacheScope)
                proof.clear()
                checkpoint = recovered
            }
            if !remoteMeta.exists && checkpoint != nil { throw CloudSyncError.snapshotRollback }
            let remoteETag = remoteMeta.etag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let knownETag = lastRemoteETag.trimmingCharacters(in: .whitespacesAndNewlines)
            let remoteChanged = remoteMeta.exists && (remoteETag.isEmpty || knownETag.isEmpty || remoteETag != knownETag)

            var decision = CloudSyncDecisionPolicy.decide(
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
                if remoteMeta.exists {
                    let lineage = try await FugueV2S3SyncEngine.readSnapshotLineage(password: passphrase, transport: transport)
                    guard lineage?.id == checkpoint else { throw CloudSyncError.snapshotRollback }
                }
                try validate()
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
                    context: context,
                    validate: validate
                )
                pulledCount = pulled.changedCount
                cachedKey = pulled.derivedKey
                expectedETag = pulled.manifestETag
                if pulled.keptLocalProfileChanges && decision == .pullThenMerge { decision = .pullMergeThenPush }
                if let etag = pulled.manifestETag {
                    lastRemoteETag = etag
                }
            }

            if decision == .pushOnly || decision == .pullMergeThenPush {
                let pushGeneration = localChangeGeneration
                let report = try await pushWithConflictRetry(
                    passphrase: passphrase,
                    transport: transport,
                    cacheScope: cacheScope,
                    casStore: casStore,
                    expectedETag: expectedETag,
                    cachedKey: cachedKey,
                    context: context,
                    reuseCheckpoint: reuseCheckpoint,
                    validate: validate
                )
                try validate()
                recordCompletion(
                    now: now,
                    manifestETag: report.manifestETag,
                    targetGeneration: pushGeneration,
                    summary: String(localized: "同步完成：合并 \(pulledCount) 项，上传 \(report.uploadedBlobs) 个新对象（复用 \(report.skippedBlobs) 个）。")
                )
            } else {
                try validate()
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
        context: ModelContext,
        trustedSnapshot: UUID? = nil,
        allowLegacy: Bool = false,
        validate: @escaping @MainActor @Sendable () throws -> Void
    ) async throws -> (changedCount: Int, keptLocalProfileChanges: Bool, derivedKey: FugueV2S3SyncEngine.DerivedKeyContext, manifestETag: String?) {
        let staging = BackupBlobStaging()
        let saved = try checkpoints.read(cacheScope)
        let pulled = try await FugueV2S3SyncEngine.pullPayload(
            password: passphrase,
            transport: transport,
            casStore: staging.store,
            reusableStore: casStore,
            coldCache: coldCache,
            coldCacheScope: cacheScope,
            cachedKey: cachedKey,
            checkpoint: saved ?? trustedSnapshot,
            allowLegacy: allowLegacy && saved == nil
        )
        if let trustedSnapshot, let saved, trustedSnapshot != saved {
            try FugueV2SnapshotLineage.validate(pulled.snapshotLineage, checkpoint: trustedSnapshot)
        }
        try validate()
        try await staging.prepare(for: pulled.payload.archive, drafts: pulled.payload.drafts)
        try validate()
        let summary = try changeTracker.applyRemotePayload(
            pulled.payload,
            to: context,
            staging: staging,
            profileScope: "s3:\(cacheScope)",
            refreshOnlyWhenChanged: true
        )
        guard !summary.originalPDFWriteFailed else { throw BackupError.storageUnavailable }
        guard summary.failedCredentialWrites == 0 else { throw CloudSyncError.credentialRestorePending }
        guard !summary.englishCoachWriteFailed, !summary.friendMemoryWriteFailed else { throw CloudSyncError.learningDataRestorePending }
        if summary.keptLocalProfileChanges && !hasLocalChangesPending { markLocalDataChanged() }
        if let accepted = pulled.snapshotLineage?.id { try checkpoints.record(accepted, scope: cacheScope) }
        let changedCount = summary.conversations + summary.restoredConversations + summary.books + summary.deleted
        return (changedCount, summary.keptLocalProfileChanges, pulled.derivedKey, pulled.manifestETag)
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
        context: ModelContext,
        allowLegacy: Bool = false,
        reuseCheckpoint: UUID? = nil,
        validate: @escaping @MainActor @Sendable () throws -> Void
    ) async throws -> FugueV2S3SyncEngine.PushReport {
        var currentExpected = expectedETag
        var activeKey = cachedKey
        for attempt in 0..<2 {
            let snapshot = try await BackupService.makeV2Snapshot(
                context: context,
                tombstoneStore: .shared,
                includeSecrets: true,
                casStore: casStore
            )
            let fullPayload = snapshot.payload
            let mcpGeneration = snapshot.mcpGeneration
            let validatePayload: @MainActor @Sendable () throws -> Void = {
                try validate()
                if let generation = mcpGeneration, MCPServerStore.shared.authorizationGeneration != generation {
                    throw AppCompliance.RequestChanged()
                }
            }
            try validatePayload()
            do {
                let previousCheck = activeAuthorizationCheck
                activeAuthorizationCheck = validatePayload
                defer { activeAuthorizationCheck = previousCheck }
                let payloadTransport = S3AuthorizedTransport(base: transport, validate: validatePayload)
                let checkpoint = try checkpoints.read(cacheScope)
                let report = try await FugueV2S3SyncEngine.pushPayload(
                    fullPayload,
                    password: passphrase,
                    transport: payloadTransport,
                    casStore: casStore,
                    expectedManifestETag: currentExpected,
                    cachedKey: activeKey,
                    checkpoint: checkpoint,
                    allowLegacy: allowLegacy,
                    namespaceScope: cacheScope,
                    initializationProof: SyncInitializationProof(kind: "s3", scope: cacheScope),
                    pushVerification: attempt == 0 ? .matching(reuseCheckpoint, current: checkpoint) : .strict,
                    requireExactCheckpoint: reuseCheckpoint != nil
                )
                try validatePayload()
                try checkpoints.record(report.checkpoint, scope: cacheScope)
                SyncInitializationProof(kind: "s3", scope: cacheScope).clear()
                try SyncTombstoneStore.shared.profileBaselines.record(
                    SyncProfileBaseline(archive: fullPayload.archive), scope: "s3:\(cacheScope)"
                )
                return report
            } catch S3SyncError.preconditionFailed where attempt == 0 {
                FugueLog.sync.notice("S3 manifest ETag conflict detected; pulling and merging before retry")
                // Another device published a newer revision concurrently: pull & merge before retrying push.
                let pulled = try await pullAndApply(
                    passphrase: passphrase,
                    transport: transport,
                    cacheScope: cacheScope,
                    casStore: casStore,
                    cachedKey: activeKey,
                    context: context,
                    allowLegacy: allowLegacy,
                    validate: validate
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
        in context: ModelContext,
        trustedSnapshot: UUID? = nil,
        allowLegacyRecovery: Bool = false,
        pushVerification: CloudSyncPushVerification = .strict
    ) async throws -> String {
        guard !isSyncing else { return String(localized: "正在同步中") }
        isSyncing = true
        lastError = nil
        let task = Task { @MainActor in
            try await self.performSmartSync(config: config, accessKey: accessKey, secretKey: secretKey,
                                            passphrase: passphrase, in: context, trustedSnapshot: trustedSnapshot,
                                            allowLegacyRecovery: allowLegacyRecovery, pushVerification: pushVerification)
        }
        cancelActiveSync = { task.cancel() }
        defer { isSyncing = false; activeAuthorizationCheck = nil; cancelActiveSync = nil; activeRequiresAuto = false }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func performSmartSync(
        config: S3SyncConfig, accessKey: String, secretKey: String, passphrase: String,
        in context: ModelContext, trustedSnapshot: UUID?, allowLegacyRecovery: Bool,
        pushVerification: CloudSyncPushVerification
    ) async throws -> String {
        guard !AppLockController.shared.effectiveIsLocked() else {
            throw CloudSyncError.credentialRestorePending
        }
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        let validate = configurationValidator(config: config, accessKey: accessKey.trimmingCharacters(in: .whitespacesAndNewlines),
            secretKey: secretKey.trimmingCharacters(in: .whitespacesAndNewlines), passphrase: passphrase, requireAuto: false)
        try validate()
        activeAuthorizationCheck = validate
        let base = try S3SyncTransport(config: config, accessKeyID: accessKey, secretAccessKey: secretKey, validateBeforeRequest: validate)
        let transport = S3AuthorizedTransport(base: base, validate: validate)
        let cacheScope = FugueV2S3SyncEngine.cacheScope(for: config)
        do {
            try flushPendingDeletionsIfNeeded(in: context)
            let remoteMeta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
            var saved = try checkpoints.read(cacheScope)
            let reuseCheckpoint = pushVerification == .incremental && trustedSnapshot == nil && !allowLegacyRecovery ? saved : nil
            if !remoteMeta.exists && saved != nil { throw CloudSyncError.snapshotRollback }
            if remoteMeta.exists && saved == nil && trustedSnapshot == nil && !allowLegacyRecovery {
                let proof = SyncInitializationProof(kind: "s3", scope: cacheScope)
                guard let recovered = try await FugueV2S3SyncEngine.recoverInitialCheckpoint(
                    password: passphrase, transport: transport, proof: proof
                ) else { throw CloudSyncError.snapshotTrustRequired }
                try validate()
                try checkpoints.record(recovered, scope: cacheScope)
                proof.clear()
                saved = recovered
            }
            var pulledCount = 0
            var expectedETag = remoteMeta.etag
            var cachedKey: FugueV2S3SyncEngine.DerivedKeyContext? = nil

            // The engine confirms the authenticated predecessor again before any object reuse.
            // A stale or misleading ETag goes through the usual pull-and-merge retry.
            let tryConditionalPush = reuseCheckpoint != nil && !lastRemoteETag.isEmpty && lastRemoteETag == remoteMeta.etag
            if remoteMeta.exists && !tryConditionalPush {
                let pulled = try await pullAndApply(
                    passphrase: passphrase,
                    transport: transport,
                    cacheScope: cacheScope,
                    casStore: .shared,
                    cachedKey: cachedKey,
                    context: context,
                    trustedSnapshot: trustedSnapshot,
                    allowLegacy: allowLegacyRecovery,
                    validate: validate
                )
                pulledCount = pulled.changedCount
                cachedKey = pulled.derivedKey
                expectedETag = pulled.manifestETag
            }

            let pushGeneration = localChangeGeneration
            let report = try await pushWithConflictRetry(
                passphrase: passphrase,
                transport: transport,
                cacheScope: cacheScope,
                casStore: .shared,
                expectedETag: expectedETag,
                cachedKey: cachedKey,
                context: context,
                allowLegacy: allowLegacyRecovery && saved == nil,
                reuseCheckpoint: reuseCheckpoint,
                validate: validate
            )
            try validate()
            let msg = String(localized: "同步完成：合并 \(pulledCount) 项，上传 \(report.uploadedBlobs) 个新对象（复用 \(report.skippedBlobs) 个）。")
            recordCompletion(
                now: Date(),
                manifestETag: report.manifestETag,
                targetGeneration: pushGeneration,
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
