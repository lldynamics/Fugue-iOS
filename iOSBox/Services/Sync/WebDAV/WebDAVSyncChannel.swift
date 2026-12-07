import Foundation
import FugueCore
import FuguePersistence
import Observation
import SwiftData

/// Independent `@Observable` WebDAV encrypted sync channel (`Fugue/v2` hot/cold + CAS blobs + write locks).
/// Never reaches into S3 state directly; cross-channel coordination lives solely in `CloudSyncRuntime`.
@MainActor
@Observable
final class WebDAVSyncChannel {
    private enum StorageKeys {
        static let localChangeGeneration = "iosbox.webdav.localChangeGeneration"
        static let syncedChangeGeneration = "iosbox.webdav.syncedChangeGeneration"
        static let requiresInitialPullAfterRebuild = "iosbox.webdav.requiresInitialPullAfterRebuild"
    }

    static func resetStoredMetadataForRebuiltStore(
        in defaults: UserDefaults = .standard,
        preferences suppliedPreferences: AppPreferences? = nil
    ) {
        let prefs = suppliedPreferences ?? ((defaults === UserDefaults.standard) ? AppPreferences.shared : AppPreferences(defaults: defaults))
        prefs.webDAVLastRemoteETag = ""
        prefs.webDAVLastRemoteModifiedAt = nil
        prefs.webDAVLastSyncAt = nil
        prefs.webDAVWorkspaceChangeID = ""
        defaults.set(true, forKey: StorageKeys.requiresInitialPullAfterRebuild)
        defaults.set(NSNumber(value: 0), forKey: StorageKeys.localChangeGeneration)
        defaults.set(NSNumber(value: 0), forKey: StorageKeys.syncedChangeGeneration)
    }

    @ObservationIgnored private let coldCache: WebDAVColdArchiveCache
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let restoreSecret: (String, String) -> Bool
    @ObservationIgnored private var activeConfigurationGeneration: UInt64?
    private let changeTracker: CloudSyncChangeTracker

    private(set) var isSyncing = false
    private(set) var lastStatusMessage: String?
    private(set) var lastSyncError: String?
    private(set) var remoteMetadata: WebDAVRemoteMetadata?

    var localChangeGeneration: UInt64 { changeTracker.localGeneration }
    var syncedChangeGeneration: UInt64 { changeTracker.syncedGeneration }
    var hasLocalChangesPending: Bool { changeTracker.hasPendingChanges }

    init(
        defaults: UserDefaults = .standard,
        coldCache: WebDAVColdArchiveCache = .init(directory: URL.cachesDirectory.appendingPathComponent("WebDAVColdArchives")),
        restoreSecret: @escaping (String, String) -> Bool = KeychainService.shared.restoreSecretIfMissing
    ) {
        self.defaults = defaults
        self.coldCache = coldCache
        self.restoreSecret = restoreSecret
        self.changeTracker = CloudSyncChangeTracker(
            defaults: defaults,
            localGenerationKey: StorageKeys.localChangeGeneration,
            syncedGenerationKey: StorageKeys.syncedChangeGeneration
        )
    }

    func resetInMemoryMetadata() {
        remoteMetadata = nil
        changeTracker.reset()
    }

    func markLocalDataChanged() {
        changeTracker.markLocalChanged()
    }

    func markWorkspaceChanged(in context: ModelContext, preferences: AppPreferences = .shared) {
        guard !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return }
        preferences.webDAVWorkspaceChangeID = UUID().uuidString
    }

    private struct WebDAVSyncTarget {
        let serverURL: String
        let remotePath: String
        let username: String
        let password: String
        let passphrase: String
        let preferences: AppPreferences
        let session: URLSession?

        var manifestPath: String {
            "\(FugueV2WebDAVSyncEngine.v2DirectoryPath(from: remotePath))/\(FugueV2Constants.manifestEncryptedFileName)"
        }

        var profileScope: String {
            [serverURL, remotePath, username].joined(separator: "\u{001F}")
        }

        func snapshotScope() throws -> String {
            try FugueV2WebDAVSyncEngine.snapshotScope(serverURL: serverURL, remotePath: remotePath, username: username)
        }

        func legacyApprovalKey() throws -> String {
            "iosbox.webdav.legacyRestored.\(try snapshotScope())"
        }
    }

    private func checkpointURL(_ scope: String) throws -> URL? {
        guard defaults === UserDefaults.standard else { return nil }
        guard let tombstones = SyncTombstoneStore.defaultFileURL() else { throw BackupError.storageUnavailable }
        return tombstones.deletingLastPathComponent()
            .appendingPathComponent("WebDAVCheckpoints", isDirectory: true)
            .appendingPathComponent(scope)
    }

    func trustedSnapshotCode(serverURL: String, remotePath: String, username: String) throws -> UUID? {
        let scope = try FugueV2WebDAVSyncEngine.snapshotScope(serverURL: serverURL, remotePath: remotePath, username: username)
        if let file = try checkpointURL(scope) {
            do { return try JSONDecoder().decode(UUID.self, from: Data(contentsOf: file)) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        }
        let stored = defaults.string(forKey: "iosbox.webdav.snapshot.\(scope)")
        guard let stored else { return nil }
        guard let id = UUID(uuidString: stored) else { throw WebDAVSyncError.snapshotRollback }
        return id
    }

    private func recordCheckpoint(_ id: UUID, for target: WebDAVSyncTarget) throws {
        let scope = try target.snapshotScope()
        if let file = try checkpointURL(scope) {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(id).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } else {
            defaults.set(id.uuidString, forKey: "iosbox.webdav.snapshot.\(scope)")
        }
    }

    private func requireCurrentConfiguration(_ preferences: AppPreferences) throws {
        try Task.checkCancellation()
        guard activeConfigurationGeneration == preferences.webDAVConfigurationGeneration else { throw CancellationError() }
    }

    private func runSyncSession<T>(preferences: AppPreferences, _ body: () async throws -> T) async rethrows -> T {
        activeConfigurationGeneration = preferences.webDAVConfigurationGeneration
        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false; activeConfigurationGeneration = nil }
        return try await body()
    }

    func checkRemoteStatus(
        preferences suppliedPreferences: AppPreferences? = nil,
        session: URLSession? = nil
    ) async -> WebDAVRemoteMetadata? {
        let preferences = suppliedPreferences ?? .shared
        let serverURL = preferences.webDAVServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = preferences.webDAVUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let remotePath = preferences.webDAVRemotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let generation = preferences.webDAVConfigurationGeneration
        let password = WebDAVDraftConfig.load(from: preferences).password

        guard !serverURL.isEmpty, !username.isEmpty, !password.isEmpty else {
            return nil
        }

        let manifestPath = "\(FugueV2WebDAVSyncEngine.v2DirectoryPath(from: remotePath))/\(FugueV2Constants.manifestEncryptedFileName)"
        do {
            var meta = try await WebDAVSyncService.fetchRemoteMetadata(
                serverURL: serverURL,
                remotePath: manifestPath,
                username: username,
                password: password,
                session: session
            )
            if !meta.exists, let legacyPath = FugueV2WebDAVSyncEngine.legacyFilePath(from: remotePath) {
                guard generation == preferences.webDAVConfigurationGeneration else { return nil }
                meta = try await WebDAVSyncService.fetchRemoteMetadata(
                    serverURL: serverURL, remotePath: legacyPath, username: username, password: password, session: session
                )
            }
            guard generation == preferences.webDAVConfigurationGeneration else { return nil }
            remoteMetadata = meta
            lastSyncError = nil
            return meta
        } catch {
            guard generation == preferences.webDAVConfigurationGeneration else { return nil }
            lastSyncError = error.localizedDescription
            return nil
        }
    }

    func syncIfNeeded(
        trigger: CloudSyncTrigger,
        context: ModelContext,
        preferences suppliedPreferences: AppPreferences? = nil,
        credentials suppliedCredentials: (password: String, passphrase: String)? = nil,
        session: URLSession? = nil
    ) async {
        let preferences = suppliedPreferences ?? .shared
        guard !isSyncing else { return }
        guard PersistenceController.canCommitUserData(in: context) else { return }
        guard context.container.configurations.allSatisfy({ !$0.isStoredInMemoryOnly }) else { return }
        guard trigger == .manualSmart || preferences.webDAVAutoSyncEnabled else { return }

        let serverURL = preferences.webDAVServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = preferences.webDAVUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let remotePath = preferences.webDAVRemotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let configured = WebDAVDraftConfig.load(from: preferences)
        let password = suppliedCredentials?.password ?? configured.password
        let passphrase = suppliedCredentials?.passphrase ?? configured.syncPassphrase

        guard !serverURL.isEmpty,
              !username.isEmpty,
              !password.isEmpty,
              EncryptedBackupService.isValidExportPassword(passphrase) else {
            return
        }

        let target = WebDAVSyncTarget(
            serverURL: serverURL,
            remotePath: remotePath,
            username: username,
            password: password,
            passphrase: passphrase,
            preferences: preferences,
            session: session
        )
        await runSyncSession(preferences: preferences) {
            let syncTask = Task { @MainActor in
                await WebDAVTransferMeter.measure {
                    await self.performSync(trigger: trigger, target: target, context: context)
                }
            }
            await trigger.waitForSync(syncTask, backgroundName: "WebDAVAutoSync")
        }
    }

    private func performSync(
        trigger: CloudSyncTrigger,
        target: WebDAVSyncTarget,
        context: ModelContext
    ) async {
        let preferences = target.preferences
        do {
            try requireCurrentConfiguration(preferences)
            try PendingSyncDeletions.flush(in: context.container, to: .shared)
            let generationAtStart = localChangeGeneration
            let remoteMeta = try await WebDAVSyncService.fetchRemoteMetadata(
                serverURL: target.serverURL,
                remotePath: target.manifestPath,
                username: target.username,
                password: target.password,
                session: target.session
            )
            try requireCurrentConfiguration(preferences)
            remoteMetadata = remoteMeta
            let checkpoint = try trustedSnapshotCode(serverURL: target.serverURL, remotePath: target.remotePath, username: target.username)
            if remoteMeta.exists && checkpoint == nil { throw WebDAVSyncError.snapshotTrustRequired }
            if !remoteMeta.exists && checkpoint != nil { throw WebDAVSyncError.snapshotRollback }

            let cooldown = TimeInterval(preferences.webDAVAutoSyncIntervalMinutes * 60)
            let requiresRebuildPull = defaults.bool(forKey: StorageKeys.requiresInitialPullAfterRebuild)
            let decision = WebDAVSyncPolicy.decide(
                trigger: trigger,
                remote: remoteMeta,
                knownETag: requiresRebuildPull ? "" : preferences.webDAVLastRemoteETag,
                knownModifiedAt: requiresRebuildPull ? nil : preferences.webDAVLastRemoteModifiedAt,
                localDirty: hasLocalChangesPending || !preferences.webDAVWorkspaceChangeID.isEmpty,
                lastSyncAt: requiresRebuildPull ? nil : preferences.webDAVLastSyncAt,
                cooldownSeconds: cooldown,
                now: Date()
            )

            if decision != .skipCooldown, !remoteMeta.exists,
               let legacy = FugueV2WebDAVSyncEngine.legacyFilePath(from: target.remotePath),
               try !defaults.bool(forKey: target.legacyApprovalKey()),
               try await WebDAVSyncService.fetchRemoteMetadata(serverURL: target.serverURL, remotePath: legacy,
                                                                username: target.username, password: target.password, session: target.session).exists {
                throw WebDAVSyncError.snapshotTrustRequired
            }

            switch decision {
            case .skipCooldown:
                return

            case .upToDate:
                if remoteMeta.exists {
                    let manifest = try await FugueV2WebDAVSyncEngine.fetchManifest(
                        serverURL: target.serverURL, remotePath: target.remotePath, username: target.username,
                        password: target.password, passphrase: target.passphrase, session: target.session
                    )
                    guard manifest?.snapshotLineage?.id == checkpoint else { throw WebDAVSyncError.snapshotRollback }
                }
                let message = String(localized: "云端备份已处于最新一致状态。")
                try requireCurrentConfiguration(preferences)
                lastStatusMessage = message
                preferences.webDAVLastAutoSyncSummary = message
                return

            case .pullThenMerge:
                let (summary, pulledMeta) = try await pullAndMerge(target: target, context: context)
                if summary.keptLocalProfileChanges {
                    _ = try await pushWithSingleConflictRetry(target: target, expectedRemoteMeta: pulledMeta, alreadyMerged: true, context: context)
                } else {
                    try requireCurrentConfiguration(preferences)
                    changeTracker.markSynced(upTo: generationAtStart)
                }
                let message = String(localized: "已从云端合并：\(summary.title)")
                try requireCurrentConfiguration(preferences)
                lastStatusMessage = message
                preferences.webDAVLastAutoSyncSummary = message

            case .pushOnly:
                let conflictSummary = try await pushWithSingleConflictRetry(
                    target: target,
                    expectedRemoteMeta: remoteMeta.exists
                        ? WebDAVRemoteMetadata(exists: true, etag: preferences.webDAVLastRemoteETag,
                                               lastModified: preferences.webDAVLastRemoteModifiedAt, contentLength: nil)
                        : .missing,
                    context: context
                )
                let message: String
                if let conflictSummary {
                    message = String(localized: "检测到云端并发更新，已合并并上传：\(conflictSummary.title)")
                } else {
                    message = String(localized: "已自动加密上传最新备份。")
                }
                try requireCurrentConfiguration(preferences)
                lastStatusMessage = message
                preferences.webDAVLastAutoSyncSummary = message

            case .pullMergeThenPush:
                var initialMerge: ImportSummary?
                var version = remoteMeta
                if WebDAVSyncService.isStrongETag(remoteMeta.etag) {
                    (initialMerge, version) = try await pullAndMerge(target: target, context: context, updateLastSyncAt: false)
                }
                let retriedMerge = try await pushWithSingleConflictRetry(
                    target: target,
                    expectedRemoteMeta: version,
                    alreadyMerged: initialMerge != nil,
                    context: context
                )
                let summary = retriedMerge ?? initialMerge ?? ImportSummary()
                let message = String(localized: "已双向合并并上传更新：\(summary.title)")
                try requireCurrentConfiguration(preferences)
                lastStatusMessage = message
                preferences.webDAVLastAutoSyncSummary = message
            }
        } catch is CancellationError {
            return
        } catch {
            guard activeConfigurationGeneration == preferences.webDAVConfigurationGeneration else { return }
            lastSyncError = error.localizedDescription
            preferences.webDAVLastAutoSyncSummary = error.localizedDescription
        }
    }

    func recordSyncedRemoteMetadata(
        _ metadata: WebDAVRemoteMetadata,
        syncDate: Date = Date(),
        uploadedWorkspaceChangeID: String? = nil,
        updateLastSyncAt: Bool = true,
        preferences suppliedPreferences: AppPreferences? = nil
    ) {
        let preferences = suppliedPreferences ?? .shared
        remoteMetadata = metadata
        if let etag = metadata.etag, !etag.isEmpty {
            preferences.webDAVLastRemoteETag = etag
        } else if metadata.exists {
            preferences.webDAVLastRemoteETag = ""
        }
        if metadata.exists {
            preferences.webDAVLastRemoteModifiedAt = metadata.lastModified
        }
        if updateLastSyncAt {
            preferences.webDAVLastSyncAt = syncDate
        }
        if let uploadedWorkspaceChangeID, uploadedWorkspaceChangeID == preferences.webDAVWorkspaceChangeID {
            preferences.webDAVWorkspaceChangeID = ""
        }
    }

    func clearCachedState(preferences suppliedPreferences: AppPreferences? = nil) {
        let preferences = suppliedPreferences ?? .shared
        remoteMetadata = nil
        lastStatusMessage = nil
        lastSyncError = nil
        changeTracker.markAllSynced()
        preferences.webDAVAutoSyncEnabled = false
        preferences.webDAVLastRemoteETag = ""
        preferences.webDAVLastRemoteModifiedAt = nil
        preferences.webDAVLastAutoSyncSummary = ""
        preferences.webDAVLastSyncAt = nil
    }

    private func pushWithSingleConflictRetry(
        target: WebDAVSyncTarget,
        expectedRemoteMeta: WebDAVRemoteMetadata,
        alreadyMerged: Bool = false,
        context: ModelContext
    ) async throws -> ImportSummary? {
        func pull() async throws -> (ImportSummary, WebDAVRemoteMetadata) {
            try await pullAndMerge(target: target, context: context, updateLastSyncAt: false)
        }

        func upload(_ version: WebDAVRemoteMetadata, lock: WebDAVSyncService.WriteLock? = nil) async throws {
            try await exportAndPush(
                target: target,
                expectedRemoteMeta: version,
                writeLock: lock,
                overwriteUnconditionally: false,
                requireTrustedSnapshot: true,
                context: context
            )
        }

        func push(_ version: WebDAVRemoteMetadata, alreadyRead: Bool = false) async throws -> ImportSummary? {
            if !version.exists || WebDAVSyncService.isStrongETag(version.etag) {
                try await upload(version)
                return nil
            }
            let lock: WebDAVSyncService.WriteLock
            do {
                lock = try await WebDAVSyncService.acquireWriteLock(
                    serverURL: target.serverURL, remotePath: target.manifestPath,
                    username: target.username, password: target.password, session: target.session
                )
            } catch WebDAVSyncError.missingRemoteValidator {
                guard !alreadyRead else { throw WebDAVSyncError.missingRemoteValidator }
                let (summary, actual) = try await pull()
                guard WebDAVSyncService.isStrongETag(actual.etag) else { throw WebDAVSyncError.missingRemoteValidator }
                try await upload(actual)
                return summary
            }
            func unlock() async throws {
                // An unstructured task allows cleanup even when background sync was cancelled.
                try await Task {
                    try await WebDAVSyncService.releaseWriteLock(
                        lock, username: target.username, password: target.password, session: target.session
                    )
                }.value
            }
            let summary: ImportSummary
            do {
                try requireCurrentConfiguration(target.preferences)
                let (latest, actual) = try await pull()
                summary = latest
                try await upload(actual, lock: lock)
            } catch {
                try? await unlock()
                throw error
            }
            try await unlock()
            return summary
        }

        do {
            return try await push(expectedRemoteMeta, alreadyRead: alreadyMerged)
        } catch WebDAVSyncError.preconditionFailed {
            try requireCurrentConfiguration(target.preferences)
            let latest = try await WebDAVSyncService.fetchRemoteMetadata(
                serverURL: target.serverURL, remotePath: target.manifestPath,
                username: target.username, password: target.password, session: target.session
            )
            try requireCurrentConfiguration(target.preferences)
            remoteMetadata = latest
            if latest.exists, WebDAVSyncService.isStrongETag(latest.etag) {
                let (summary, actual) = try await pull()
                let lockedMerge = try await push(actual, alreadyRead: true)
                return lockedMerge ?? summary
            }
            return try await push(latest)
        }
    }

    private func runMeasuredTargetSession<T>(
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        context: ModelContext,
        preferences suppliedPreferences: AppPreferences?,
        session: URLSession?,
        _ body: (WebDAVSyncTarget) async throws -> T
    ) async throws -> T {
        guard !isSyncing else { throw CancellationError() }
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        let preferences = suppliedPreferences ?? .shared
        let target = WebDAVSyncTarget(
            serverURL: serverURL,
            remotePath: remotePath,
            username: username,
            password: password,
            passphrase: passphrase,
            preferences: preferences,
            session: session
        )
        return try await runSyncSession(preferences: preferences) {
            try await WebDAVTransferMeter.measure {
                try await body(target)
            }
        }
    }

    func forceOverwriteRemote(
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        context: ModelContext,
        preferences suppliedPreferences: AppPreferences? = nil,
        session: URLSession? = nil
    ) async throws {
        try await runMeasuredTargetSession(
            serverURL: serverURL, remotePath: remotePath, username: username, password: password,
            passphrase: passphrase, context: context, preferences: suppliedPreferences, session: session
        ) { target in
            try await exportAndPush(
                target: target,
                expectedRemoteMeta: .missing,
                writeLock: nil,
                overwriteUnconditionally: true,
                requireTrustedSnapshot: false,
                context: context
            )
        }
    }

    func forceDownloadAndMerge(
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        context: ModelContext,
        preferences suppliedPreferences: AppPreferences? = nil,
        trustedSnapshot: UUID? = nil,
        allowLegacyRecovery: Bool = false,
        session: URLSession? = nil
    ) async throws -> ImportSummary {
        try await runMeasuredTargetSession(
            serverURL: serverURL, remotePath: remotePath, username: username, password: password,
            passphrase: passphrase, context: context, preferences: suppliedPreferences, session: session
        ) { target in
            let metadata = try await WebDAVSyncService.fetchRemoteMetadata(
                serverURL: target.serverURL, remotePath: target.manifestPath,
                username: target.username, password: target.password, session: target.session
            )
            try requireCurrentConfiguration(target.preferences)
            if !metadata.exists {
                guard allowLegacyRecovery,
                      try trustedSnapshotCode(serverURL: target.serverURL, remotePath: target.remotePath, username: target.username) == nil else {
                    throw WebDAVSyncError.snapshotTrustRequired
                }
                guard let summary = try await pullLegacyAndMerge(target: target, context: context) else {
                    throw WebDAVSyncError.remoteNotFound
                }
                defaults.set(true, forKey: try target.legacyApprovalKey())
                markLocalDataChanged()
                return summary
            }

            let (summary, _) = try await pullAndMerge(target: target, context: context, trustedSnapshot: trustedSnapshot)
            return summary
        }
    }

    /// Only called after the current manifest returned 404. A malformed or inaccessible current
    /// backup must remain visible as an error and must not be replaced by an older snapshot.
    private func pullLegacyAndMerge(target: WebDAVSyncTarget, context: ModelContext) async throws -> ImportSummary? {
        guard let legacyPath = FugueV2WebDAVSyncEngine.legacyFilePath(from: target.remotePath) else { return nil }
        let data: Data
        do {
            let (body, metadata) = try await WebDAVSyncService.downloadEncryptedBackup(
                serverURL: target.serverURL, remotePath: legacyPath,
                username: target.username, password: target.password, session: target.session
            )
            guard !metadata.wasRedirected else { throw WebDAVSyncError.unverifiedPublication }
            data = body
        } catch WebDAVSyncError.remoteNotFound {
            return nil
        }
        try requireCurrentConfiguration(target.preferences)
        let passphrase = target.passphrase
        let payload = try await Task.detached(priority: .userInitiated) {
            try EncryptedBackupService.decryptPayload(data: data, password: passphrase)
        }.value
        try requireCurrentConfiguration(target.preferences)
        return try applyRemotePayload(payload, to: context, scope: target.profileScope)
    }

    private func pullAndMerge(
        target: WebDAVSyncTarget,
        context: ModelContext,
        updateLastSyncAt: Bool = true,
        trustedSnapshot: UUID? = nil
    ) async throws -> (ImportSummary, WebDAVRemoteMetadata) {
        let savedCheckpoint = try trustedSnapshotCode(serverURL: target.serverURL, remotePath: target.remotePath, username: target.username)
        let checkpoint = savedCheckpoint ?? trustedSnapshot
        let pulled = try await FugueV2WebDAVSyncEngine.pull(
            serverURL: target.serverURL,
            remotePath: target.remotePath,
            username: target.username,
            password: target.password,
            passphrase: target.passphrase,
            coldCache: coldCache,
            validateSnapshot: { lineage in
                try self.requireCurrentConfiguration(target.preferences)
                try FugueV2WebDAVSyncEngine.validateSnapshot(lineage, exists: true, checkpoint: checkpoint)
                if let trustedSnapshot, trustedSnapshot != checkpoint {
                    try FugueV2WebDAVSyncEngine.validateSnapshot(lineage, exists: true, checkpoint: trustedSnapshot)
                }
            },
            session: target.session
        )
        try requireCurrentConfiguration(target.preferences)
        guard let accepted = pulled.snapshotLineage?.id else { throw WebDAVSyncError.snapshotRollback }
        try recordCheckpoint(accepted, for: target)
        let summary = try applyRemotePayload(pulled.payload, to: context, scope: target.profileScope)

        if summary.keptLocalProfileChanges { markLocalDataChanged() }
        recordSyncedRemoteMetadata(
            pulled.manifestMetadata,
            updateLastSyncAt: updateLastSyncAt && !summary.keptLocalProfileChanges,
            preferences: target.preferences
        )
        defaults.removeObject(forKey: StorageKeys.requiresInitialPullAfterRebuild)
        return (summary, pulled.manifestMetadata)
    }

    private func applyRemotePayload(
        _ payload: EncryptedBackupService.FullPayload,
        to context: ModelContext,
        scope: String
    ) throws -> ImportSummary {
        let summary = try changeTracker.applyRemotePayload(
            payload,
            to: context,
            profileScope: scope,
            restoreSecret: restoreSecret,
            refreshOnlyWhenChanged: false,
            forceWidgetReload: true
        )
        guard summary.failedCredentialWrites == 0 else { throw WebDAVSyncError.credentialRestorePending }
        guard !summary.englishCoachWriteFailed, !summary.friendMemoryWriteFailed else { throw WebDAVSyncError.learningDataRestorePending }
        return summary
    }

    private func exportAndPush(
        target: WebDAVSyncTarget,
        expectedRemoteMeta: WebDAVRemoteMetadata,
        writeLock: WebDAVSyncService.WriteLock?,
        overwriteUnconditionally: Bool,
        requireTrustedSnapshot: Bool,
        context: ModelContext
    ) async throws {
        let preferences = target.preferences
        try requireCurrentConfiguration(preferences)
        if !overwriteUnconditionally,
           expectedRemoteMeta.exists,
           !WebDAVSyncService.isStrongETag(expectedRemoteMeta.etag),
           writeLock == nil {
            throw WebDAVSyncError.missingRemoteValidator
        }
        let pushGen = localChangeGeneration
        let workspaceChangeID = preferences.webDAVWorkspaceChangeID
        let payload = try await BackupService.makeV2Payload(
            context: context,
            tombstoneStore: .shared,
            includeSecrets: true
        )

        let pushed = try await FugueV2WebDAVSyncEngine.push(
            fullPayload: payload,
            serverURL: target.serverURL,
            remotePath: target.remotePath,
            username: target.username,
            password: target.password,
            passphrase: target.passphrase,
            expectedManifestMeta: expectedRemoteMeta,
            writeLock: writeLock,
            overwriteUnconditionally: overwriteUnconditionally,
            validateConfiguration: { try self.requireCurrentConfiguration(preferences) },
            localCheckpoint: try trustedSnapshotCode(serverURL: target.serverURL, remotePath: target.remotePath, username: target.username),
            requireTrustedSnapshot: requireTrustedSnapshot,
            session: target.session
        )

        // A later HEAD could already describe a different device's upload.
        try requireCurrentConfiguration(preferences)
        try recordCheckpoint(pushed.checkpoint, for: target)
        try SyncTombstoneStore.shared.profileBaselines.record(SyncProfileBaseline(archive: payload.archive),
                                                              scope: target.profileScope)
        recordSyncedRemoteMetadata(pushed.metadata, uploadedWorkspaceChangeID: workspaceChangeID, preferences: preferences)
        changeTracker.markSynced(upTo: pushGen)
        defaults.removeObject(forKey: StorageKeys.requiresInitialPullAfterRebuild)
    }
}
