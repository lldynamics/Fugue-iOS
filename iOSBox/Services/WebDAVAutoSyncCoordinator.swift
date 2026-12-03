import Foundation
import FugueCore
import FuguePersistence
import SwiftData
import UIKit

enum WebDAVSyncTrigger: Equatable, Sendable {
    case foreground
    case background
    case manualSmart
}

enum WebDAVSyncDecision: Equatable, Sendable {
    case skipCooldown
    case pullThenMerge
    case pushOnly
    case pullMergeThenPush
    case upToDate
}

enum WebDAVAutoSyncPolicy {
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
        trigger: WebDAVSyncTrigger,
        remote: WebDAVRemoteMetadata,
        knownETag: String,
        knownModifiedAt: Date?,
        localDirty: Bool,
        lastSyncAt: Date?,
        cooldownSeconds: TimeInterval,
        now: Date
    ) -> WebDAVSyncDecision {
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

private final class WebDAVBackgroundSyncGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var expired = false

    func attachTask(_ task: Task<Void, Never>) {
        let shouldCancel = lock.withLock { () -> Bool in
            self.task = task
            return expired
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func setBackgroundTaskID(_ id: UIBackgroundTaskIdentifier) {
        lock.withLock {
            backgroundTaskID = id
        }
    }

    func expire() {
        let (taskToCancel, idToEnd) = lock.withLock { () -> (Task<Void, Never>?, UIBackgroundTaskIdentifier) in
            expired = true
            let currentID = backgroundTaskID
            backgroundTaskID = .invalid
            return (task, currentID)
        }
        taskToCancel?.cancel()
        Self.endBackgroundTaskOnMain(idToEnd)
    }

    func finish() {
        let idToEnd = lock.withLock { () -> UIBackgroundTaskIdentifier in
            task = nil
            let currentID = backgroundTaskID
            backgroundTaskID = .invalid
            return currentID
        }
        Self.endBackgroundTaskOnMain(idToEnd)
    }

    private static func endBackgroundTaskOnMain(_ id: UIBackgroundTaskIdentifier) {
        guard id != .invalid else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(id)
            }
        } else {
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(id)
            }
        }
    }
}

@MainActor
@Observable
final class WebDAVAutoSyncCoordinator {
    static let shared = WebDAVAutoSyncCoordinator()

    private enum StorageKeys {
        static let localChangeGeneration = "iosbox.webdav.localChangeGeneration"
        static let syncedChangeGeneration = "iosbox.webdav.syncedChangeGeneration"
        static let requiresInitialPullAfterRebuild = "iosbox.webdav.requiresInitialPullAfterRebuild"
    }

    /// Resets remote ETag/Last-Modified baselines after a corrupted local store is rebuilt so the
    /// next WebDAV sync pulls & merges the intact cloud backup instead of overwriting it with an empty store.
    static func resetSyncMetadataForRebuiltStore(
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
        if defaults === UserDefaults.standard {
            shared.remoteMetadata = nil
            shared.localChangeGeneration = 0
            shared.syncedChangeGeneration = 0
        }
    }

    @ObservationIgnored private let coldCache: WebDAVColdArchiveCache
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let restoreSecret: (String, String) -> Bool
    @ObservationIgnored private var activeConfigurationGeneration: UInt64?

    private func checkpointURL(_ scope: String) throws -> URL? {
        guard defaults === UserDefaults.standard else { return nil }
        guard let tombstones = SyncTombstoneStore.defaultFileURL() else { throw BackupError.storageUnavailable }
        return tombstones.deletingLastPathComponent()
            .appendingPathComponent("WebDAVCheckpoints", isDirectory: true)
            .appendingPathComponent(scope)
    }

    private func legacyApprovalKey(serverURL: String, remotePath: String, username: String) throws -> String {
        "iosbox.webdav.legacyRestored.\(try FugueV2WebDAVSyncEngine.snapshotScope(serverURL: serverURL, remotePath: remotePath, username: username))"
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

    private func recordCheckpoint(_ id: UUID, serverURL: String, remotePath: String, username: String) throws {
        let scope = try FugueV2WebDAVSyncEngine.snapshotScope(serverURL: serverURL, remotePath: remotePath, username: username)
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

    private(set) var isSyncing = false
    private(set) var localChangeGeneration: UInt64 {
        didSet { defaults.set(NSNumber(value: localChangeGeneration), forKey: StorageKeys.localChangeGeneration) }
    }
    private(set) var syncedChangeGeneration: UInt64 {
        didSet { defaults.set(NSNumber(value: syncedChangeGeneration), forKey: StorageKeys.syncedChangeGeneration) }
    }
    @ObservationIgnored private var isApplyingRemoteMerge = false
    private(set) var lastStatusMessage: String?
    private(set) var lastSyncError: String?
    private(set) var remoteMetadata: WebDAVRemoteMetadata?

    init(defaults: UserDefaults = .standard,
         coldCache: WebDAVColdArchiveCache = .init(directory: URL.cachesDirectory.appendingPathComponent("WebDAVColdArchives")),
         restoreSecret: @escaping (String, String) -> Bool = KeychainService.shared.restoreSecretIfMissing) {
        self.defaults = defaults
        self.coldCache = coldCache
        self.restoreSecret = restoreSecret
        let savedLocal = (defaults.object(forKey: StorageKeys.localChangeGeneration) as? NSNumber)?.uint64Value ?? 0
        let savedSynced = (defaults.object(forKey: StorageKeys.syncedChangeGeneration) as? NSNumber)?.uint64Value ?? 0
        self.localChangeGeneration = savedLocal
        self.syncedChangeGeneration = savedSynced
    }

    var hasLocalChangesPending: Bool {
        localChangeGeneration != syncedChangeGeneration
    }

    func markLocalDataChanged() {
        guard !isApplyingRemoteMerge else { return }
        localChangeGeneration &+= 1
        S3FugueSyncCoordinator.shared.markLocalDataChanged()
    }

    func markWorkspaceChanged(in context: ModelContext) {
        guard !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return }
        AppPreferences.shared.webDAVWorkspaceChangeID = UUID().uuidString
        S3FugueSyncCoordinator.shared.markLocalDataChanged()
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
        trigger: WebDAVSyncTrigger,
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

        let backgroundGuard = WebDAVBackgroundSyncGuard()
        if trigger == .background {
            let taskID = UIApplication.shared.beginBackgroundTask(withName: "WebDAVAutoSync") {
                backgroundGuard.expire()
            }
            backgroundGuard.setBackgroundTaskID(taskID)
        }
        defer { backgroundGuard.finish() }

        activeConfigurationGeneration = preferences.webDAVConfigurationGeneration
        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false; activeConfigurationGeneration = nil }

        let syncTask = Task { @MainActor in
            await WebDAVTransferMeter.measure {
                await self.performSync(
                    trigger: trigger,
                    serverURL: serverURL,
                    remotePath: remotePath,
                    username: username,
                    password: password,
                    passphrase: passphrase,
                    context: context,
                    preferences: preferences,
                    session: session
                )
            }
        }
        backgroundGuard.attachTask(syncTask)
        await withTaskCancellationHandler {
            await syncTask.value
        } onCancel: {
            syncTask.cancel()
        }
    }

    private func performSync(
        trigger: WebDAVSyncTrigger,
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        context: ModelContext,
        preferences: AppPreferences,
        session: URLSession?
    ) async {
        do {
            try requireCurrentConfiguration(preferences)
            try PendingSyncDeletions.flush(in: context.container, to: .shared)
            let generationAtStart = localChangeGeneration
            let manifestPath = "\(FugueV2WebDAVSyncEngine.v2DirectoryPath(from: remotePath))/\(FugueV2Constants.manifestEncryptedFileName)"
            let remoteMeta = try await WebDAVSyncService.fetchRemoteMetadata(
                serverURL: serverURL,
                remotePath: manifestPath,
                username: username,
                password: password,
                session: session
            )
            try requireCurrentConfiguration(preferences)
            remoteMetadata = remoteMeta
            let checkpoint = try trustedSnapshotCode(serverURL: serverURL, remotePath: remotePath, username: username)
            if remoteMeta.exists && checkpoint == nil { throw WebDAVSyncError.snapshotTrustRequired }
            if !remoteMeta.exists && checkpoint != nil { throw WebDAVSyncError.snapshotRollback }

            let cooldown = TimeInterval(preferences.webDAVAutoSyncIntervalMinutes * 60)
            let requiresRebuildPull = defaults.bool(forKey: StorageKeys.requiresInitialPullAfterRebuild)
            let decision = WebDAVAutoSyncPolicy.decide(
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
               let legacy = FugueV2WebDAVSyncEngine.legacyFilePath(from: remotePath),
               try !defaults.bool(forKey: legacyApprovalKey(serverURL: serverURL, remotePath: remotePath, username: username)),
               try await WebDAVSyncService.fetchRemoteMetadata(serverURL: serverURL, remotePath: legacy,
                                                                username: username, password: password, session: session).exists {
                throw WebDAVSyncError.snapshotTrustRequired
            }

            switch decision {
            case .skipCooldown:
                return

            case .upToDate:
                if remoteMeta.exists {
                    let manifest = try await FugueV2WebDAVSyncEngine.fetchManifest(
                        serverURL: serverURL, remotePath: remotePath, username: username, password: password,
                        passphrase: passphrase, session: session
                    )
                    guard manifest?.snapshotLineage?.id == checkpoint else { throw WebDAVSyncError.snapshotRollback }
                }
                let message = String(localized: "云端备份已处于最新一致状态。")
                try requireCurrentConfiguration(preferences)
                lastStatusMessage = message
                preferences.webDAVLastAutoSyncSummary = message
                return

            case .pullThenMerge:
                let (summary, pulledMeta) = try await pullAndMerge(
                    serverURL: serverURL,
                    remotePath: remotePath,
                    username: username,
                    password: password,
                    passphrase: passphrase,
                    context: context,
                    preferences: preferences,
                    session: session
                )
                if summary.keptLocalProfileChanges {
                    _ = try await pushWithSingleConflictRetry(serverURL: serverURL, remotePath: remotePath,
                                                             username: username, password: password, passphrase: passphrase,
                                                             expectedRemoteMeta: pulledMeta, alreadyMerged: true, context: context,
                                                             preferences: preferences, session: session)
                } else {
                    try requireCurrentConfiguration(preferences)
                    syncedChangeGeneration = generationAtStart
                }
                let message = String(localized: "已从云端合并：\(summary.title)")
                try requireCurrentConfiguration(preferences)
                lastStatusMessage = message
                preferences.webDAVLastAutoSyncSummary = message

            case .pushOnly:
                let conflictSummary = try await pushWithSingleConflictRetry(
                    serverURL: serverURL,
                    remotePath: remotePath,
                    username: username,
                    password: password,
                    passphrase: passphrase,
                    expectedRemoteMeta: remoteMeta.exists
                        ? WebDAVRemoteMetadata(exists: true, etag: preferences.webDAVLastRemoteETag,
                                               lastModified: preferences.webDAVLastRemoteModifiedAt, contentLength: nil)
                        : .missing,
                    context: context,
                    preferences: preferences,
                    session: session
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
                    (initialMerge, version) = try await pullAndMerge(
                        serverURL: serverURL, remotePath: remotePath, username: username, password: password,
                        passphrase: passphrase, context: context, preferences: preferences, session: session, updateLastSyncAt: false)
                }
                let retriedMerge = try await pushWithSingleConflictRetry(
                    serverURL: serverURL, remotePath: remotePath, username: username, password: password,
                    passphrase: passphrase, expectedRemoteMeta: version, alreadyMerged: initialMerge != nil,
                    context: context, preferences: preferences, session: session)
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
        syncedChangeGeneration = localChangeGeneration
        preferences.webDAVAutoSyncEnabled = false
        preferences.webDAVLastRemoteETag = ""
        preferences.webDAVLastRemoteModifiedAt = nil
        preferences.webDAVLastAutoSyncSummary = ""
        preferences.webDAVLastSyncAt = nil
    }

    private func pushWithSingleConflictRetry(
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        expectedRemoteMeta: WebDAVRemoteMetadata,
        alreadyMerged: Bool = false,
        context: ModelContext,
        preferences: AppPreferences,
        session: URLSession?
    ) async throws -> ImportSummary? {
        func pull() async throws -> (ImportSummary, WebDAVRemoteMetadata) {
            try await pullAndMerge(serverURL: serverURL, remotePath: remotePath, username: username, password: password,
                                   passphrase: passphrase, context: context, preferences: preferences, session: session,
                                   updateLastSyncAt: false)
        }

        func upload(_ version: WebDAVRemoteMetadata, lock: WebDAVSyncService.WriteLock? = nil) async throws {
            try requireCurrentConfiguration(preferences)
            let generation = localChangeGeneration
            try await exportAndPush(serverURL: serverURL, remotePath: remotePath, username: username, password: password,
                                    passphrase: passphrase, expectedRemoteMeta: version, writeLock: lock,
                                    context: context, preferences: preferences, session: session)
            try requireCurrentConfiguration(preferences)
            syncedChangeGeneration = generation
        }

        func push(_ version: WebDAVRemoteMetadata, alreadyRead: Bool = false) async throws -> ImportSummary? {
            let manifestPath = "\(FugueV2WebDAVSyncEngine.v2DirectoryPath(from: remotePath))/\(FugueV2Constants.manifestEncryptedFileName)"
            if !version.exists || WebDAVSyncService.isStrongETag(version.etag) {
                try await upload(version)
                return nil
            }
            let lock: WebDAVSyncService.WriteLock
            do {
                lock = try await WebDAVSyncService.acquireWriteLock(serverURL: serverURL, remotePath: manifestPath,
                                                                    username: username, password: password, session: session)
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
                    try await WebDAVSyncService.releaseWriteLock(lock, username: username, password: password, session: session)
                }.value
            }
            let summary: ImportSummary
            do {
                try requireCurrentConfiguration(preferences)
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
            try requireCurrentConfiguration(preferences)
            let manifestPath = "\(FugueV2WebDAVSyncEngine.v2DirectoryPath(from: remotePath))/\(FugueV2Constants.manifestEncryptedFileName)"
            let latest = try await WebDAVSyncService.fetchRemoteMetadata(serverURL: serverURL, remotePath: manifestPath,
                                                                         username: username, password: password, session: session)
            try requireCurrentConfiguration(preferences)
            remoteMetadata = latest
            if latest.exists, WebDAVSyncService.isStrongETag(latest.etag) {
                let (summary, actual) = try await pull()
                let lockedMerge = try await push(actual, alreadyRead: true)
                return lockedMerge ?? summary
            }
            return try await push(latest)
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
        guard !isSyncing else { throw CancellationError() }
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        let preferences = suppliedPreferences ?? .shared
        activeConfigurationGeneration = preferences.webDAVConfigurationGeneration
        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false; activeConfigurationGeneration = nil }

        try await WebDAVTransferMeter.measure {
            let pushGen = localChangeGeneration
            let workspaceChangeID = preferences.webDAVWorkspaceChangeID
            let payload = try await BackupService.makeV2Payload(
                context: context,
                tombstoneStore: .shared, includeSecrets: true
            )
            let pushed = try await FugueV2WebDAVSyncEngine.push(
                fullPayload: payload,
                serverURL: serverURL,
                remotePath: remotePath,
                username: username,
                password: password,
                passphrase: passphrase,
                expectedManifestMeta: .missing,
                overwriteUnconditionally: true,
                validateConfiguration: { try self.requireCurrentConfiguration(preferences) },
                localCheckpoint: try trustedSnapshotCode(serverURL: serverURL, remotePath: remotePath, username: username),
                session: session
            )
            try requireCurrentConfiguration(preferences)
            try recordCheckpoint(pushed.checkpoint, serverURL: serverURL, remotePath: remotePath, username: username)
            try SyncTombstoneStore.shared.profileBaselines.record(SyncProfileBaseline(archive: payload.archive),
                                                                  scope: Self.profileScope(serverURL, remotePath, username))
            recordSyncedRemoteMetadata(pushed.metadata, uploadedWorkspaceChangeID: workspaceChangeID, preferences: preferences)
            syncedChangeGeneration = pushGen
            defaults.removeObject(forKey: StorageKeys.requiresInitialPullAfterRebuild)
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
        guard !isSyncing else { throw CancellationError() }
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        let preferences = suppliedPreferences ?? .shared
        activeConfigurationGeneration = preferences.webDAVConfigurationGeneration
        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false; activeConfigurationGeneration = nil }

        return try await WebDAVTransferMeter.measure {
            let manifestPath = "\(FugueV2WebDAVSyncEngine.v2DirectoryPath(from: remotePath))/\(FugueV2Constants.manifestEncryptedFileName)"
            let metadata = try await WebDAVSyncService.fetchRemoteMetadata(
                serverURL: serverURL, remotePath: manifestPath, username: username, password: password, session: session
            )
            try requireCurrentConfiguration(preferences)
            if !metadata.exists {
                guard allowLegacyRecovery,
                      try trustedSnapshotCode(serverURL: serverURL, remotePath: remotePath, username: username) == nil else {
                    throw WebDAVSyncError.snapshotTrustRequired
                }
                guard let summary = try await pullLegacyAndMerge(serverURL: serverURL, remotePath: remotePath,
                                                                 username: username, password: password, passphrase: passphrase,
                                                                 context: context, preferences: preferences, session: session) else {
                    throw WebDAVSyncError.remoteNotFound
                }
                defaults.set(true, forKey: try legacyApprovalKey(serverURL: serverURL, remotePath: remotePath, username: username))
                markLocalDataChanged()
                return summary
            }

            let (summary, _) = try await pullAndMerge(
                serverURL: serverURL,
                remotePath: remotePath,
                username: username,
                password: password,
                passphrase: passphrase,
                context: context,
                preferences: preferences,
                session: session,
                trustedSnapshot: trustedSnapshot
            )
            return summary
        }
    }

    /// Only called after the current manifest returned 404. A malformed or inaccessible current
    /// backup must remain visible as an error and must not be replaced by an older snapshot.
    private func pullLegacyAndMerge(
        serverURL: String, remotePath: String, username: String, password: String, passphrase: String,
        context: ModelContext, preferences: AppPreferences, session: URLSession?
    ) async throws -> ImportSummary? {
        guard let legacyPath = FugueV2WebDAVSyncEngine.legacyFilePath(from: remotePath) else { return nil }
        let data: Data
        do {
            let (body, metadata) = try await WebDAVSyncService.downloadEncryptedBackup(
                serverURL: serverURL, remotePath: legacyPath, username: username, password: password, session: session
            )
            guard !metadata.wasRedirected else { throw WebDAVSyncError.unverifiedPublication }
            data = body
        } catch WebDAVSyncError.remoteNotFound {
            return nil
        }
        try requireCurrentConfiguration(preferences)
        let payload = try await Task.detached(priority: .userInitiated) {
            try EncryptedBackupService.decryptPayload(data: data, password: passphrase)
        }.value
        try requireCurrentConfiguration(preferences)
        return try applyRemotePayload(payload, to: context, scope: Self.profileScope(serverURL, remotePath, username))
    }

    private func pullAndMerge(
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        context: ModelContext,
        preferences: AppPreferences,
        session: URLSession?,
        updateLastSyncAt: Bool = true,
        trustedSnapshot: UUID? = nil
    ) async throws -> (ImportSummary, WebDAVRemoteMetadata) {
        let savedCheckpoint = try trustedSnapshotCode(serverURL: serverURL, remotePath: remotePath, username: username)
        let checkpoint = savedCheckpoint ?? trustedSnapshot
        let pulled = try await FugueV2WebDAVSyncEngine.pull(
            serverURL: serverURL,
            remotePath: remotePath,
            username: username,
            password: password,
            passphrase: passphrase,
            coldCache: coldCache,
            validateSnapshot: { lineage in
                try self.requireCurrentConfiguration(preferences)
                try FugueV2WebDAVSyncEngine.validateSnapshot(lineage, exists: true, checkpoint: checkpoint)
                if let trustedSnapshot, trustedSnapshot != checkpoint {
                    try FugueV2WebDAVSyncEngine.validateSnapshot(lineage, exists: true, checkpoint: trustedSnapshot)
                }
            },
            session: session
        )
        try requireCurrentConfiguration(preferences)
        guard let accepted = pulled.snapshotLineage?.id else { throw WebDAVSyncError.snapshotRollback }
        try recordCheckpoint(accepted, serverURL: serverURL, remotePath: remotePath, username: username)
        let summary = try applyRemotePayload(pulled.payload, to: context, scope: Self.profileScope(serverURL, remotePath, username))

        if summary.keptLocalProfileChanges { markLocalDataChanged() }
        recordSyncedRemoteMetadata(
            pulled.manifestMetadata,
            updateLastSyncAt: updateLastSyncAt && !summary.keptLocalProfileChanges,
            preferences: preferences
        )
        defaults.removeObject(forKey: StorageKeys.requiresInitialPullAfterRebuild)
        return (summary, pulled.manifestMetadata)
    }

    private func applyRemotePayload(_ payload: EncryptedBackupService.FullPayload, to context: ModelContext,
                                    scope: String) throws -> ImportSummary {
        isApplyingRemoteMerge = true
        defer { isApplyingRemoteMerge = false }
        let summary = try EncryptedBackupService.applyDecryptedPayload(
            payload, to: context, tombstonePolicy: .enforce(.shared), profileScope: scope, restoreSecret: restoreSecret
        )
        SearchIndexer.shared.scheduleRebuild(in: context.container)
        WidgetSnapshotService.shared.sync(context: context, forceReload: true)
        guard summary.failedCredentialWrites == 0 else { throw WebDAVSyncError.credentialRestorePending }
        guard !summary.englishCoachWriteFailed, !summary.friendMemoryWriteFailed else { throw WebDAVSyncError.learningDataRestorePending }
        return summary
    }

    private static func profileScope(_ serverURL: String, _ remotePath: String, _ username: String) -> String {
        [serverURL, remotePath, username].joined(separator: "\u{001F}")
    }

    private func exportAndPush(
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        expectedRemoteMeta: WebDAVRemoteMetadata,
        writeLock: WebDAVSyncService.WriteLock?,
        context: ModelContext,
        preferences: AppPreferences,
        session: URLSession?
    ) async throws {
        try requireCurrentConfiguration(preferences)
        if expectedRemoteMeta.exists, !WebDAVSyncService.isStrongETag(expectedRemoteMeta.etag), writeLock == nil {
            throw WebDAVSyncError.missingRemoteValidator
        }
        let workspaceChangeID = preferences.webDAVWorkspaceChangeID
        let payload = try await BackupService.makeV2Payload(
            context: context,
            tombstoneStore: .shared, includeSecrets: true
        )

        let pushed = try await FugueV2WebDAVSyncEngine.push(
            fullPayload: payload,
            serverURL: serverURL,
            remotePath: remotePath,
            username: username,
            password: password,
            passphrase: passphrase,
            expectedManifestMeta: expectedRemoteMeta,
            writeLock: writeLock,
            validateConfiguration: { try self.requireCurrentConfiguration(preferences) },
            localCheckpoint: try trustedSnapshotCode(serverURL: serverURL, remotePath: remotePath, username: username),
            requireTrustedSnapshot: true,
            session: session
        )

        // A later HEAD could already describe a different device's upload.
        try requireCurrentConfiguration(preferences)
        try recordCheckpoint(pushed.checkpoint, serverURL: serverURL, remotePath: remotePath, username: username)
        try SyncTombstoneStore.shared.profileBaselines.record(SyncProfileBaseline(archive: payload.archive),
                                                              scope: Self.profileScope(serverURL, remotePath, username))
        recordSyncedRemoteMetadata(pushed.metadata, uploadedWorkspaceChangeID: workspaceChangeID, preferences: preferences)
        defaults.removeObject(forKey: StorageKeys.requiresInitialPullAfterRebuild)
    }
}
