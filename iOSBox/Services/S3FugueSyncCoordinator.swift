import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import Observation
import SwiftData
import UIKit

/// End-to-end encrypted `Fugue/v2` sync engine over any `SyncObjectTransport` (AWS S3, Cloudflare R2, Backblaze B2, MinIO).
/// All state payloads and CAS blobs are compressed and encrypted on-device with PBKDF2 + AES-256-GCM before upload.
@MainActor
@Observable
final class S3FugueSyncCoordinator {
    static let shared = S3FugueSyncCoordinator()

    nonisolated static let configDefaultsKey = "iosbox.pref.s3SyncConfig"
    nonisolated static let lastSyncEpochKey = "iosbox.pref.s3LastSyncEpoch"
    nonisolated static let autoSyncEnabledKey = "iosbox.pref.s3AutoSyncEnabled"
    nonisolated static let autoSyncIntervalMinutesKey = "iosbox.pref.s3AutoSyncIntervalMinutes"
    nonisolated static let lastRemoteETagKey = "iosbox.pref.s3LastRemoteETag"
    nonisolated static let localChangeGenerationKey = "iosbox.s3.localChangeGeneration"
    nonisolated static let syncedChangeGenerationKey = "iosbox.s3.syncedChangeGeneration"

    nonisolated static let accessKeyAccount = "sync/s3/accessKey"
    nonisolated static let secretKeyAccount = "sync/s3/secretKey"
    nonisolated static let passphraseAccount = "sync/s3/passphrase"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let keychain: KeychainService
    @ObservationIgnored private var isApplyingRemoteMerge = false

    var isSyncing = false
    var lastSyncAt: Date?
    var lastSummary: String?
    var lastError: String?

    var autoSyncEnabled: Bool {
        didSet { defaults.set(autoSyncEnabled, forKey: Self.autoSyncEnabledKey) }
    }

    var autoSyncIntervalMinutes: Int {
        didSet {
            let clamped = max(5, min(1_440, autoSyncIntervalMinutes))
            if clamped != autoSyncIntervalMinutes {
                autoSyncIntervalMinutes = clamped
                return
            }
            defaults.set(clamped, forKey: Self.autoSyncIntervalMinutesKey)
        }
    }

    private(set) var lastRemoteETag: String {
        didSet { defaults.set(lastRemoteETag, forKey: Self.lastRemoteETagKey) }
    }

    private(set) var localChangeGeneration: UInt64 {
        didSet { defaults.set(NSNumber(value: localChangeGeneration), forKey: Self.localChangeGenerationKey) }
    }

    private(set) var syncedChangeGeneration: UInt64 {
        didSet { defaults.set(NSNumber(value: syncedChangeGeneration), forKey: Self.syncedChangeGenerationKey) }
    }

    init(
        defaults: UserDefaults = .standard,
        keychain: KeychainService = .shared
    ) {
        self.defaults = defaults
        self.keychain = keychain
        let epoch = defaults.double(forKey: Self.lastSyncEpochKey)
        if epoch > 0 { lastSyncAt = Date(timeIntervalSince1970: epoch) }
        self.autoSyncEnabled = defaults.bool(forKey: Self.autoSyncEnabledKey)
        let savedInterval = defaults.integer(forKey: Self.autoSyncIntervalMinutesKey)
        self.autoSyncIntervalMinutes = savedInterval >= 5 ? min(savedInterval, 1_440) : 15
        self.lastRemoteETag = defaults.string(forKey: Self.lastRemoteETagKey) ?? ""
        self.localChangeGeneration = (defaults.object(forKey: Self.localChangeGenerationKey) as? NSNumber)?.uint64Value ?? 0
        self.syncedChangeGeneration = (defaults.object(forKey: Self.syncedChangeGenerationKey) as? NSNumber)?.uint64Value ?? 0
    }

    static func resetAfterStoreRebuild(in defaults: UserDefaults) {
        for key in [lastRemoteETagKey, lastSyncEpochKey, localChangeGenerationKey, syncedChangeGenerationKey] {
            defaults.removeObject(forKey: key)
        }
        if defaults === UserDefaults.standard {
            shared.lastRemoteETag = ""
            shared.lastSyncAt = nil
            shared.localChangeGeneration = 0
            shared.syncedChangeGeneration = 0
        }
    }

    var hasLocalChangesPending: Bool {
        localChangeGeneration != syncedChangeGeneration
    }

    func markLocalDataChanged() {
        guard !isApplyingRemoteMerge else { return }
        localChangeGeneration &+= 1
    }

    var isConfigured: Bool {
        Self.isConfigured(defaults: defaults, keychain: keychain)
    }

    nonisolated static func isConfigured(
        defaults: UserDefaults = .standard,
        keychain: KeychainService = .shared
    ) -> Bool {
        let cfg = loadConfig(defaults: defaults)
        guard (try? cfg.validatedEndpointURL()) != nil else {
            return false
        }
        let creds = loadCredentials(keychain: keychain)
        return !creds.accessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !creds.secretKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && FugueV2Crypto.isValidExportPassword(creds.passphrase)
    }

    nonisolated static func loadConfig(defaults: UserDefaults = .standard) -> S3SyncConfig {
        guard let data = defaults.data(forKey: configDefaultsKey),
              let decoded = try? JSONDecoder().decode(S3SyncConfig.self, from: data) else {
            return S3SyncConfig()
        }
        return decoded
    }

    nonisolated static func saveConfig(_ config: S3SyncConfig, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: configDefaultsKey)
        }
    }

    nonisolated static func loadCredentials(keychain: KeychainService = .shared) -> (accessKey: String, secretKey: String, passphrase: String) {
        (
            keychain.loadSecret(account: accessKeyAccount),
            keychain.loadSecret(account: secretKeyAccount),
            keychain.loadSecret(account: passphraseAccount)
        )
    }

    nonisolated static func saveCredentials(
        accessKey: String,
        secretKey: String,
        passphrase: String,
        keychain: KeychainService = .shared
    ) -> Bool {
        let a = keychain.saveRevocableSecret(accessKey.trimmingCharacters(in: .whitespacesAndNewlines), account: accessKeyAccount)
        let b = keychain.saveRevocableSecret(secretKey.trimmingCharacters(in: .whitespacesAndNewlines), account: secretKeyAccount)
        let c = keychain.saveRevocableSecret(passphrase, account: passphraseAccount)
        return a && b && c
    }

    /// Exports non-empty S3/R2 credentials for password-encrypted backups only. Never called for plain backups.
    nonisolated static func exportCredentialsForBackup(keychain: KeychainService = .shared) -> [String: String]? {
        let creds = loadCredentials(keychain: keychain)
        var out: [String: String] = [:]
        let ak = creds.accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let sk = creds.secretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ak.isEmpty { out["accessKey"] = ak }
        if !sk.isEmpty { out["secretKey"] = sk }
        if FugueV2Crypto.isValidExportPassword(creds.passphrase) { out["passphrase"] = creds.passphrase }
        return out.isEmpty ? nil : out
    }

    /// Restores S3/R2 config & Keychain credentials from an encrypted backup only if local S3 sync is not yet configured.
    nonisolated static func restoreFromEncryptedBackup(
        config: S3SyncConfig?,
        secrets: [String: String]?,
        defaults: UserDefaults = .standard,
        keychain: KeychainService = .shared
    ) {
        if let config,
           (try? config.validatedEndpointURL()) != nil {
            let current = loadConfig(defaults: defaults)
            if current.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && current.bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                saveConfig(config, defaults: defaults)
            }
        }
        guard let secrets else { return }
        if let ak = secrets["accessKey"]?.trimmingCharacters(in: .whitespacesAndNewlines), !ak.isEmpty {
            _ = keychain.restoreSecretIfMissing(ak, account: accessKeyAccount)
        }
        if let sk = secrets["secretKey"]?.trimmingCharacters(in: .whitespacesAndNewlines), !sk.isEmpty {
            _ = keychain.restoreSecretIfMissing(sk, account: secretKeyAccount)
        }
        if let pass = secrets["passphrase"], FugueV2Crypto.isValidExportPassword(pass) {
            _ = keychain.restoreSecretIfMissing(pass, account: passphraseAccount)
        }
    }

    // MARK: - Transport-Agnostic Encrypted Push & Pull

    struct PushReport: Equatable, Sendable {
        var uploadedBlobs: Int
        var skippedBlobs: Int
        var uploadedCold: Bool
        var uploadedHot: Bool
        var manifestETag: String?
    }

    nonisolated static func pushPayload(
        _ fullPayload: EncryptedBackupService.FullPayload,
        password: String,
        transport: any SyncObjectTransport,
        casStore: CASBlobStore = .shared,
        expectedManifestETag: String? = nil
    ) async throws -> PushReport {
        guard FugueV2Crypto.isValidExportPassword(password) else {
            throw EncryptedBackupError.emptyPassword
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // 1. Load or initialize kdf.json (reusing existing remote salt so all devices share key derivation).
        let kdf: FugueV2KDFDocument
        let remoteKDFMeta = try await transport.headObject(relativePath: FugueV2Constants.kdfFileName)
        if remoteKDFMeta.exists {
            let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
            kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
            guard kdf.isEncrypted, let salt = Data(base64Encoded: kdf.saltBase64), salt.count >= 16 else {
                throw EncryptedBackupError.invalidEnvelope
            }
        } else {
            let salt = try FugueV2Crypto.randomSalt()
            let fresh = FugueV2KDFDocument(
                formatVersion: FugueV2Constants.revisionedFormatVersion,
                saltBase64: salt.base64EncodedString(),
                isEncrypted: true
            )
            let kdfBytes = try encoder.encode(fresh)
            do {
                _ = try await transport.putObject(
                    relativePath: FugueV2Constants.kdfFileName,
                    data: kdfBytes,
                    contentType: "application/json",
                    ifMatch: nil,
                    ifNoneMatch: "*"
                )
                kdf = fresh
            } catch S3SyncError.preconditionFailed {
                let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
                kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
            }
        }

        guard let salt = Data(base64Encoded: kdf.saltBase64) else {
            throw EncryptedBackupError.invalidEnvelope
        }
        let key = try FugueV2Crypto.deriveKey(password: password, salt: salt, iterations: kdf.iterations)

        // 2. Check existing remote manifest to deduplicate cold archive and blobs.
        var previousManifest: FugueV2Manifest?
        let remoteManifestMeta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
        if remoteManifestMeta.exists {
            let (encManifest, meta) = try await transport.getObject(
                relativePath: FugueV2Constants.manifestEncryptedFileName,
                maxBytes: 4 * 1024 * 1024
            )
            // A manifest created after an empty observation must be merged before publishing.
            guard let expectedManifestETag, !expectedManifestETag.isEmpty, meta.etag == expectedManifestETag else {
                throw S3SyncError.preconditionFailed
            }
            let manifestPlain: Data
            if let v3 = try? FugueV2Crypto.openAndDecompress(encManifest, using: key, aadContext: "revisioned-manifest") {
                manifestPlain = v3
            } else {
                manifestPlain = try FugueV2Crypto.openAndDecompress(encManifest, using: key, aadContext: "manifest")
            }
            previousManifest = try decoder.decode(FugueV2Manifest.self, from: manifestPlain)
        }

        // 3. Partition payload into hot, cold, and CAS blob digests.
        let partitioned = try FugueV2Packager.partitionPayload(
            fullPayload,
            isEncrypted: true,
            casStore: casStore,
            previousRemoteRevision: previousManifest
        )

        // 4. Deduplicate existing blobs using remote manifest + S3 ListObjectsV2.
        var knownRemoteBlobPaths = Set<String>()
        if let listed = try? await transport.listObjects(prefix: FugueV2Constants.blobsDirectoryName + "/", maxKeys: 1000) {
            knownRemoteBlobPaths.formUnion(listed)
        }

        var uploadedBlobs = 0
        var skippedBlobs = 0
        for digest in partitioned.blobDigests {
            try Task.checkCancellation()
            let blobName = FugueV2Crypto.blobFileName(digest, key: key, keyed: true)
            let relPath = "\(FugueV2Constants.blobsDirectoryName)/\(blobName)"
            if knownRemoteBlobPaths.contains(relPath) {
                skippedBlobs += 1
                continue
            }
            let head = try await transport.headObject(relativePath: relPath)
            if head.exists {
                skippedBlobs += 1
                continue
            }
            guard let raw = casStore.loadData(forDigest: digest),
                  FugueV2Crypto.sha256Hex(of: raw) == digest else {
                throw BackupError.unrecognizedFormat
            }
            let sealed = try FugueV2Crypto.sealBlob(raw, digest: digest, using: key)
            do {
                _ = try await transport.putObject(
                    relativePath: relPath,
                    data: sealed,
                    contentType: "application/octet-stream",
                    ifMatch: nil,
                    ifNoneMatch: "*"
                )
            } catch S3SyncError.preconditionFailed {
                // Immutable content-addressed object already uploaded concurrently.
            }
            uploadedBlobs += 1
        }

        // 5. Upload revisioned cold & hot state objects.
        var uploadedCold = false
        if let coldData = partitioned.coldData, let coldDigest = partitioned.manifest.coldRevisionDigest {
            let coldPath = "cold-\(coldDigest).enc"
            let coldHead = try await transport.headObject(relativePath: coldPath)
            if !coldHead.exists {
                let sealedCold = try FugueV2Crypto.compressAndSeal(coldData, using: key, aadContext: "cold-archive")
                _ = try await transport.putObject(
                    relativePath: coldPath,
                    data: sealedCold,
                    contentType: "application/octet-stream",
                    ifMatch: nil,
                    ifNoneMatch: nil
                )
                uploadedCold = true
            }
        }

        var uploadedHot = false
        let hotPath = "hot-\(partitioned.manifest.hotRevisionDigest).enc"
        let hotHead = try await transport.headObject(relativePath: hotPath)
        if !hotHead.exists {
            let sealedHot = try FugueV2Crypto.compressAndSeal(partitioned.hotData, using: key, aadContext: "hot-state")
            _ = try await transport.putObject(
                relativePath: hotPath,
                data: sealedHot,
                contentType: "application/octet-stream",
                ifMatch: nil,
                ifNoneMatch: nil
            )
            uploadedHot = true
        }

        // 6. Publish manifest atomically with conditional ETag guard (If-Match / If-None-Match).
        var manifest = partitioned.manifest
        manifest.formatVersion = FugueV2Constants.revisionedFormatVersion
        manifest.usesKeyedBlobNames = true
        manifest.usesRevisionPaths = true
        let manifestData = try encoder.encode(manifest)
        let sealedManifest = try FugueV2Crypto.compressAndSeal(
            manifestData,
            using: key,
            aadContext: "revisioned-manifest"
        )
        let putMeta = try await transport.putObject(
            relativePath: FugueV2Constants.manifestEncryptedFileName,
            data: sealedManifest,
            contentType: "application/octet-stream",
            ifMatch: expectedManifestETag,
            ifNoneMatch: expectedManifestETag == nil ? "*" : nil
        )

        return PushReport(
            uploadedBlobs: uploadedBlobs,
            skippedBlobs: skippedBlobs,
            uploadedCold: uploadedCold,
            uploadedHot: uploadedHot,
            manifestETag: putMeta.etag
        )
    }

    nonisolated static func pullPayload(
        password: String,
        transport: any SyncObjectTransport,
        casStore: CASBlobStore = .shared,
        reusableStore: CASBlobStore? = nil
    ) async throws -> (payload: EncryptedBackupService.FullPayload, manifestETag: String?, downloadedBlobs: Int) {
        guard FugueV2Crypto.isValidExportPassword(password) else {
            throw EncryptedBackupError.emptyPassword
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
        let kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
        guard kdf.isEncrypted, let salt = Data(base64Encoded: kdf.saltBase64) else {
            throw EncryptedBackupError.invalidEnvelope
        }
        let key = try FugueV2Crypto.deriveKey(password: password, salt: salt, iterations: kdf.iterations)

        let (encManifest, manifestMeta) = try await transport.getObject(
            relativePath: FugueV2Constants.manifestEncryptedFileName,
            maxBytes: 4 * 1024 * 1024
        )
        let manifestPlain: Data
        if let v3 = try? FugueV2Crypto.openAndDecompress(encManifest, using: key, aadContext: "revisioned-manifest") {
            manifestPlain = v3
        } else {
            manifestPlain = try FugueV2Crypto.openAndDecompress(encManifest, using: key, aadContext: "manifest")
        }
        let manifest = try decoder.decode(FugueV2Manifest.self, from: manifestPlain)
        try FugueV2Packager.validateManifest(manifest, encrypted: true)

        let keyedNames = manifest.usesKeyedBlobNames == true
        var downloadedBlobs = 0
        for digest in manifest.knownBlobDigests {
            try Task.checkCancellation()
            if (try? casStore.retainVerifiedBlob(digest: digest)) == true { continue }
            if let cached = reusableStore?.loadData(forDigest: digest, maximumBytes: BackupService.maximumFileBytes),
               CASBlobStore.sha256Hex(of: cached) == digest {
                try casStore.restoreData(cached, digest: digest)
                continue
            }
            let blobName = FugueV2Crypto.blobFileName(digest, key: key, keyed: keyedNames)
            let relPath = "\(FugueV2Constants.blobsDirectoryName)/\(blobName)"
            let (encBlob, _) = try await transport.getObject(relativePath: relPath, maxBytes: BackupService.maximumFileBytes)
            let plain = try FugueV2Crypto.openBlob(encBlob, digest: digest, using: key)
            try casStore.restoreData(plain, digest: digest)
            downloadedBlobs += 1
        }

        let hotPath = manifest.usesRevisionPaths == true
            ? "hot-\(manifest.hotRevisionDigest).enc"
            : FugueV2Constants.hotStateEncryptedFileName
        let (encHot, _) = try await transport.getObject(relativePath: hotPath, maxBytes: FugueV2Constants.maximumArchiveBytes)
        let hotData = try FugueV2Crypto.openAndDecompress(encHot, using: key, aadContext: "hot-state")

        let coldData: Data?
        if let coldDigest = manifest.coldRevisionDigest {
            let coldPath = manifest.usesRevisionPaths == true
                ? "cold-\(coldDigest).enc"
                : FugueV2Constants.coldArchiveEncryptedFileName
            let (encCold, _) = try await transport.getObject(relativePath: coldPath, maxBytes: FugueV2Constants.maximumArchiveBytes)
            coldData = try FugueV2Crypto.openAndDecompress(encCold, using: key, aadContext: "cold-archive")
        } else {
            coldData = nil
        }

        let payload = try FugueV2Packager.assembleFullPayload(
            hotData: hotData,
            coldData: coldData,
            manifest: manifest,
            loadChapters: false,
            casStore: casStore
        )
        return (payload, manifestMeta.etag, downloadedBlobs)
    }

    // MARK: - High-Level Workspace Operations & Auto-Sync

    func testConnection(config: S3SyncConfig, accessKey: String, secretKey: String) async throws -> Bool {
        let transport = try S3SyncTransport(config: config, accessKeyID: accessKey, secretAccessKey: secretKey)
        let meta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
        return meta.exists
    }

    @discardableResult
    func syncIfNeeded(
        trigger: WebDAVSyncTrigger,
        context: ModelContext,
        transportOverride: (any SyncObjectTransport)? = nil,
        passphraseOverride: String? = nil,
        casStore: CASBlobStore = .shared,
        now: Date = .now
    ) async -> WebDAVSyncDecision {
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
        if let transportOverride, let passphraseOverride {
            transport = transportOverride
            passphrase = passphraseOverride
        } else {
            let config = Self.loadConfig(defaults: defaults)
            let creds = Self.loadCredentials(keychain: keychain)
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
        }

        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        let syncTask = Task<WebDAVSyncDecision, Never> { @MainActor in
            await self.performSync(
                trigger: trigger,
                transport: transport,
                passphrase: passphrase,
                casStore: casStore,
                context: context,
                now: now
            )
        }
        if trigger == .background {
            bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "FugueS3AutoSync") {
                syncTask.cancel()
            }
        }
        defer {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
            }
        }
        return await syncTask.value
    }

    private func performSync(
        trigger: WebDAVSyncTrigger,
        transport: any SyncObjectTransport,
        passphrase: String,
        casStore: CASBlobStore,
        context: ModelContext,
        now: Date
    ) async -> WebDAVSyncDecision {
        isSyncing = true
        lastError = nil
        defer { isSyncing = false }

        let targetGeneration = localChangeGeneration
        let localDirty = hasLocalChangesPending

        do {
            let remoteMeta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
            let remoteETag = remoteMeta.etag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let knownETag = lastRemoteETag.trimmingCharacters(in: .whitespacesAndNewlines)
            let remoteChanged = remoteMeta.exists && (remoteETag.isEmpty || knownETag.isEmpty || remoteETag != knownETag)

            let decision: WebDAVSyncDecision
            if !remoteMeta.exists {
                decision = (localDirty || trigger == .manualSmart || lastSyncAt == nil) ? .pushOnly : .upToDate
            } else if remoteChanged && (localDirty || trigger == .manualSmart) {
                decision = .pullMergeThenPush
            } else if remoteChanged {
                decision = .pullThenMerge
            } else if localDirty || trigger == .manualSmart {
                decision = .pushOnly
            } else {
                decision = .upToDate
            }

            if decision == .upToDate {
                lastSyncAt = now
                defaults.set(now.timeIntervalSince1970, forKey: Self.lastSyncEpochKey)
                lastSummary = String(localized: "云端与本机已是最新状态。")
                return .upToDate
            }

            var pulledCount = 0
            var expectedETag: String? = remoteMeta.exists ? remoteMeta.etag : nil

            if decision == .pullThenMerge || decision == .pullMergeThenPush {
                let staging = BackupBlobStaging()
                let pulled = try await Self.pullPayload(password: passphrase, transport: transport, casStore: staging.store, reusableStore: casStore)
                expectedETag = pulled.manifestETag
                isApplyingRemoteMerge = true
                defer { isApplyingRemoteMerge = false }
                let summary = try EncryptedBackupService.applyDecryptedPayload(
                    pulled.payload,
                    to: context,
                    tombstonePolicy: .enforce(.shared),
                    staging: staging
                )
                pulledCount = summary.conversations + summary.restoredConversations + summary.books
                if let etag = pulled.manifestETag {
                    lastRemoteETag = etag
                }
            }

            if decision == .pushOnly || decision == .pullMergeThenPush {
                let report = try await pushWithConflictRetry(
                    passphrase: passphrase,
                    transport: transport,
                    casStore: casStore,
                    expectedETag: expectedETag,
                    context: context
                )
                if let etag = report.manifestETag {
                    lastRemoteETag = etag
                }
                syncedChangeGeneration = targetGeneration
                lastSummary = String(localized: "同步完成：合并 \(pulledCount) 项，上传 \(report.uploadedBlobs) 个新对象（复用 \(report.skippedBlobs) 个）。")
            } else {
                syncedChangeGeneration = targetGeneration
                lastSummary = String(localized: "已拉取并合并云端更新（\(pulledCount) 项）。")
            }

            lastSyncAt = now
            defaults.set(now.timeIntervalSince1970, forKey: Self.lastSyncEpochKey)
            return decision
        } catch is CancellationError {
            return .skipCooldown
        } catch {
            lastError = error.localizedDescription
            return .skipCooldown
        }
    }

    private func pushWithConflictRetry(
        passphrase: String,
        transport: any SyncObjectTransport,
        casStore: CASBlobStore,
        expectedETag: String?,
        context: ModelContext
    ) async throws -> PushReport {
        var currentExpected = expectedETag
        for attempt in 0..<2 {
            let fullPayload = try await BackupService.makeV2Payload(
                context: context,
                tombstoneStore: .shared,
                includeSecrets: true,
                casStore: casStore
            )
            do {
                return try await Self.pushPayload(
                    fullPayload,
                    password: passphrase,
                    transport: transport,
                    casStore: casStore,
                    expectedManifestETag: currentExpected
                )
            } catch S3SyncError.preconditionFailed where attempt == 0 {
                // Another device published a newer revision concurrently: pull & merge before retrying push.
                let staging = BackupBlobStaging()
                let pulled = try await Self.pullPayload(password: passphrase, transport: transport, casStore: staging.store, reusableStore: casStore)
                currentExpected = pulled.manifestETag
                isApplyingRemoteMerge = true
                defer { isApplyingRemoteMerge = false }
                _ = try EncryptedBackupService.applyDecryptedPayload(
                    pulled.payload,
                    to: context,
                    tombstonePolicy: .enforce(.shared),
                    staging: staging
                )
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
        let transport = try S3SyncTransport(config: config, accessKeyID: accessKey, secretAccessKey: secretKey)
        isSyncing = true
        lastError = nil
        defer { isSyncing = false }

        let targetGeneration = localChangeGeneration
        do {
            let remoteMeta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
            var pulledCount = 0
            var expectedETag: String? = nil

            if remoteMeta.exists {
                let staging = BackupBlobStaging()
                let pulled = try await Self.pullPayload(password: passphrase, transport: transport, casStore: staging.store, reusableStore: .shared)
                expectedETag = pulled.manifestETag
                isApplyingRemoteMerge = true
                defer { isApplyingRemoteMerge = false }
                let summary = try EncryptedBackupService.applyDecryptedPayload(
                    pulled.payload,
                    to: context,
                    tombstonePolicy: .enforce(.shared),
                    staging: staging
                )
                pulledCount = summary.conversations + summary.restoredConversations + summary.books
            }

            let report = try await pushWithConflictRetry(
                passphrase: passphrase,
                transport: transport,
                casStore: .shared,
                expectedETag: expectedETag,
                context: context
            )
            let now = Date()
            lastSyncAt = now
            defaults.set(now.timeIntervalSince1970, forKey: Self.lastSyncEpochKey)
            if let etag = report.manifestETag {
                lastRemoteETag = etag
            }
            syncedChangeGeneration = targetGeneration
            let msg = String(localized: "同步完成：合并 \(pulledCount) 项，上传 \(report.uploadedBlobs) 个新对象（复用 \(report.skippedBlobs) 个）。")
            lastSummary = msg
            return msg
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }
}
