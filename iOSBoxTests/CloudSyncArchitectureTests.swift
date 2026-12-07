import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import SwiftData
import Testing
@testable import iOSBox

@Suite("CloudSync Architecture Tests", .serialized)
@MainActor
struct CloudSyncArchitectureTests {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.iosbox.tests.cloudsync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeOnDiskContainer() throws -> (container: ModelContainer, directory: URL) {
        let directory = try TestStoreDirectory.make()
        let storeURL = directory.appendingPathComponent("cloud-sync-arch.store")
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let config = ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return (container, directory)
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
    }

    // MARK: - 1. CloudSyncChangeTracker

    @Test("CloudSyncChangeTracker persists dirty generation across relaunch and preserves concurrent writes")
    func changeTrackerPersistenceAndConcurrency() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let localKey = "test.localGen"
        let syncedKey = "test.syncedGen"

        let tracker1 = CloudSyncChangeTracker(
            defaults: defaults,
            localGenerationKey: localKey,
            syncedGenerationKey: syncedKey
        )
        #expect(!tracker1.hasPendingChanges)

        tracker1.markLocalChanged()
        #expect(tracker1.hasPendingChanges)
        let firstGeneration = tracker1.localGeneration
        #expect(firstGeneration == 1)

        // Relaunching with the same defaults preserves pending dirty state.
        let tracker2 = CloudSyncChangeTracker(
            defaults: defaults,
            localGenerationKey: localKey,
            syncedGenerationKey: syncedKey
        )
        #expect(tracker2.hasPendingChanges)
        #expect(tracker2.localGeneration == 1)
        #expect(tracker2.syncedGeneration == 0)

        // Simulate a concurrent local write happening during an active sync snapshot at generation 1.
        tracker2.markLocalChanged()
        #expect(tracker2.localGeneration == 2)

        tracker2.markSynced(upTo: firstGeneration)
        #expect(tracker2.syncedGeneration == 1)
        #expect(tracker2.hasPendingChanges)

        // Marking up to the latest generation clears pending state.
        tracker2.markAllSynced()
        #expect(tracker2.syncedGeneration == 2)
        #expect(!tracker2.hasPendingChanges)

        // Reset zeroes both counters.
        tracker2.reset()
        #expect(tracker2.localGeneration == 0)
        #expect(tracker2.syncedGeneration == 0)
        #expect(!tracker2.hasPendingChanges)
    }

    @Test("CloudSyncChangeTracker.withRemoteMergeSuppressed prevents echo writes while active")
    func changeTrackerRemoteMergeSuppression() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let tracker = CloudSyncChangeTracker(
            defaults: defaults,
            localGenerationKey: "test.suppress.local",
            syncedGenerationKey: "test.suppress.synced"
        )
        #expect(!tracker.isApplyingRemoteMerge)

        tracker.withRemoteMergeSuppressed {
            #expect(tracker.isApplyingRemoteMerge)
            tracker.withRemoteMergeSuppressed { tracker.markLocalChanged() }
            tracker.markLocalChanged()
        }

        #expect(!tracker.isApplyingRemoteMerge)
        #expect(tracker.localGeneration == 0)
        #expect(!tracker.hasPendingChanges)

        tracker.markLocalChanged()
        #expect(tracker.localGeneration == 1)
        #expect(tracker.hasPendingChanges)
    }

    // MARK: - 2. CloudSyncRuntime Isolation & Broadcast

    @Test("CloudSyncRuntime isolates instances, broadcasts local changes, and resets both channels on store rebuild")
    func cloudSyncRuntimeIsolationAndBroadcast() throws {
        let (defaultsA, suiteA) = makeIsolatedDefaults()
        let (defaultsB, suiteB) = makeIsolatedDefaults()
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let runtimeA = CloudSyncRuntime(defaults: defaultsA)
        let runtimeB = CloudSyncRuntime(defaults: defaultsB)

        // Mutating runtimeA does not leak into runtimeB.
        runtimeA.markLocalDataChanged()
        #expect(runtimeA.webDAV.hasLocalChangesPending)
        #expect(runtimeA.s3.hasLocalChangesPending)
        #expect(!runtimeB.webDAV.hasLocalChangesPending)
        #expect(!runtimeB.s3.hasLocalChangesPending)

        // In-memory contexts are ignored by markWorkspaceChanged(in:preferences:).
        let memoryContainer = try makeInMemoryContainer()
        let prefsB = AppPreferences(defaults: defaultsB)
        runtimeB.markWorkspaceChanged(in: memoryContainer.mainContext, preferences: prefsB)
        #expect(prefsB.webDAVWorkspaceChangeID.isEmpty)
        #expect(!runtimeB.webDAV.hasLocalChangesPending)
        #expect(!runtimeB.s3.hasLocalChangesPending)

        // Persistent contexts propagate workspace changes to both channels.
        let (diskContainer, _) = try makeOnDiskContainer()
        runtimeB.markWorkspaceChanged(in: diskContainer.mainContext, preferences: prefsB)
        #expect(!prefsB.webDAVWorkspaceChangeID.isEmpty)
        #expect(runtimeB.s3.hasLocalChangesPending)

        // Store rebuild reset clears dirty state on both channels and arms WebDAV initial pull guard.
        let prefsA = AppPreferences(defaults: defaultsA)
        prefsA.webDAVWorkspaceChangeID = "pending-workspace-change"
        runtimeA.resetAfterStoreRebuild(preferences: prefsA, in: defaultsA)
        #expect(prefsA.webDAVWorkspaceChangeID.isEmpty)
        #expect(!runtimeA.webDAV.hasLocalChangesPending)
        #expect(!runtimeA.s3.hasLocalChangesPending)
        #expect(defaultsA.bool(forKey: "iosbox.webdav.requiresInitialPullAfterRebuild"))
        #expect(!defaultsB.bool(forKey: "iosbox.webdav.requiresInitialPullAfterRebuild"))
    }

    // MARK: - 3. S3SyncCredentialsStore

    @Test("S3SyncCredentialsStore enforces passphrase policy and restores backup credentials non-destructively")
    func s3CredentialsStorePolicyAndNonDestructiveRestore() {
        let (defaults, suite) = makeIsolatedDefaults()
        let keychain = KeychainService.shared
        let priorCredentials = S3SyncCredentialsStore.loadCredentials(keychain: keychain)
        defer {
            defaults.removePersistentDomain(forName: suite)
            if priorCredentials.accessKey.isEmpty {
                keychain.deleteSecret(account: S3SyncCredentialsStore.accessKeyAccount)
            } else {
                keychain.saveSecret(priorCredentials.accessKey, account: S3SyncCredentialsStore.accessKeyAccount)
            }
            if priorCredentials.secretKey.isEmpty {
                keychain.deleteSecret(account: S3SyncCredentialsStore.secretKeyAccount)
            } else {
                keychain.saveSecret(priorCredentials.secretKey, account: S3SyncCredentialsStore.secretKeyAccount)
            }
            if priorCredentials.passphrase.isEmpty {
                keychain.deleteSecret(account: S3SyncCredentialsStore.passphraseAccount)
            } else {
                keychain.saveSecret(priorCredentials.passphrase, account: S3SyncCredentialsStore.passphraseAccount)
            }
        }

        keychain.deleteSecret(account: S3SyncCredentialsStore.accessKeyAccount)
        keychain.deleteSecret(account: S3SyncCredentialsStore.secretKeyAccount)
        keychain.deleteSecret(account: S3SyncCredentialsStore.passphraseAccount)
        #expect(S3SyncCredentialsStore.exportCredentialsForBackup(keychain: keychain) == nil)

        let config = S3SyncConfig(
            endpointURL: "https://s3.example.com",
            region: "us-east-1",
            bucket: "fugue-test",
            prefix: "Fugue/v2",
            usePathStyle: true
        )
        S3SyncCredentialsStore.saveConfig(config, defaults: defaults)
        #expect(S3SyncCredentialsStore.loadConfig(defaults: defaults) == config)

        // Short passphrase (< 8 chars) is rejected by isConfigured and omitted from backup exports.
        #expect(S3SyncCredentialsStore.saveCredentials(
            accessKey: "AKIA_TEST",
            secretKey: "SECRET_TEST",
            passphrase: "short",
            keychain: keychain
        ))
        #expect(!S3SyncCredentialsStore.isConfigured(defaults: defaults, keychain: keychain))
        let partialExport = S3SyncCredentialsStore.exportCredentialsForBackup(keychain: keychain)
        #expect(partialExport?["accessKey"] == "AKIA_TEST")
        #expect(partialExport?["secretKey"] == "SECRET_TEST")
        #expect(partialExport?["passphrase"] == nil)

        // Valid >= 8-char passphrase makes configuration valid and exportable.
        #expect(S3SyncCredentialsStore.saveCredentials(
            accessKey: "AKIA_LIVE",
            secretKey: "SECRET_LIVE",
            passphrase: "correct-horse-battery",
            keychain: keychain
        ))
        #expect(S3SyncCredentialsStore.isConfigured(defaults: defaults, keychain: keychain))
        let exported = S3SyncCredentialsStore.exportCredentialsForBackup(keychain: keychain)
        #expect(exported?["accessKey"] == "AKIA_LIVE")
        #expect(exported?["secretKey"] == "SECRET_LIVE")
        #expect(exported?["passphrase"] == "correct-horse-battery")

        // Restoring backup credentials never overwrites existing config or non-empty keychain secrets.
        let backupConfig = S3SyncConfig(
            endpointURL: "https://other.example.com",
            region: "eu-west-1",
            bucket: "other-bucket",
            prefix: "Other",
            usePathStyle: false
        )
        S3SyncCredentialsStore.restoreFromEncryptedBackup(
            config: backupConfig,
            secrets: [
                "accessKey": "AKIA_BACKUP",
                "secretKey": "SECRET_BACKUP",
                "passphrase": "backup-passphrase"
            ],
            defaults: defaults,
            keychain: keychain
        )
        #expect(S3SyncCredentialsStore.loadConfig(defaults: defaults) == config)
        let afterNoOverwrite = S3SyncCredentialsStore.loadCredentials(keychain: keychain)
        #expect(afterNoOverwrite.accessKey == "AKIA_LIVE")
        #expect(afterNoOverwrite.secretKey == "SECRET_LIVE")
        #expect(afterNoOverwrite.passphrase == "correct-horse-battery")

        // When missing, restoreFromEncryptedBackup fills in config and secrets.
        let (emptyDefaults, emptySuite) = makeIsolatedDefaults()
        defer { emptyDefaults.removePersistentDomain(forName: emptySuite) }
        keychain.deleteSecret(account: S3SyncCredentialsStore.accessKeyAccount)
        keychain.deleteSecret(account: S3SyncCredentialsStore.secretKeyAccount)
        keychain.deleteSecret(account: S3SyncCredentialsStore.passphraseAccount)

        S3SyncCredentialsStore.restoreFromEncryptedBackup(
            config: backupConfig,
            secrets: [
                "accessKey": "AKIA_RESTORED",
                "secretKey": "SECRET_RESTORED",
                "passphrase": "restored-passphrase"
            ],
            defaults: emptyDefaults,
            keychain: keychain
        )
        #expect(S3SyncCredentialsStore.loadConfig(defaults: emptyDefaults) == backupConfig)
        let restored = S3SyncCredentialsStore.loadCredentials(keychain: keychain)
        #expect(restored.accessKey == "AKIA_RESTORED")
        #expect(restored.secretKey == "SECRET_RESTORED")
        #expect(restored.passphrase == "restored-passphrase")
    }

    // MARK: - 4. WebDAVColdArchiveCache

    @Test("WebDAVColdArchiveCache verifies integrity, rejects tampering or wrong keys, and evicts superseded digests")
    func coldArchiveCacheRoundTripTamperAndEviction() throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cold-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let cache = WebDAVColdArchiveCache(directory: cacheDir)
        let key = SymmetricKey(size: .bits256)
        let wrongKey = SymmetricKey(size: .bits256)

        let payload1 = Data("{\"hello\":\"fugue\"}".utf8)
        let digest1 = FugueV2Crypto.sha256Hex(of: payload1)
        let cipher1 = try FugueV2Crypto.compressAndSeal(payload1, using: key, aadContext: "cold-archive")

        cache.store(cipher1, scope: "serverA", digest: digest1)
        let readBack = cache.read(
            scope: "serverA",
            digest: digest1,
            key: key,
            limit: FugueV2Constants.maximumArchiveBytes
        )
        #expect(readBack == payload1)

        // Wrong key fails authentication.
        #expect(cache.read(
            scope: "serverA",
            digest: digest1,
            key: wrongKey,
            limit: FugueV2Constants.maximumArchiveBytes
        ) == nil)

        // Tampered ciphertext fails GCM tag verification.
        var tampered = cipher1
        tampered[tampered.count - 1] ^= 0xFF
        try tampered.write(to: cache.location(scope: "serverA", digest: digest1))
        #expect(cache.read(
            scope: "serverA",
            digest: digest1,
            key: key,
            limit: FugueV2Constants.maximumArchiveBytes
        ) == nil)

        // Storing a second digest in the same scope evicts the prior digest entry.
        let payload2 = Data("{\"hello\":\"fugue-v2\"}".utf8)
        let digest2 = FugueV2Crypto.sha256Hex(of: payload2)
        let cipher2 = try FugueV2Crypto.compressAndSeal(payload2, using: key, aadContext: "cold-archive")

        cache.store(cipher2, scope: "serverA", digest: digest2)
        #expect(!FileManager.default.fileExists(atPath: cache.location(scope: "serverA", digest: digest1).path))
        #expect(cache.read(
            scope: "serverA",
            digest: digest2,
            key: key,
            limit: FugueV2Constants.maximumArchiveBytes
        ) == payload2)
    }

    // MARK: - 5. CASMaintenanceCoordinator

    @Test("CASMaintenanceCoordinator retains message and draft digests while sweeping expired orphans")
    func casMaintenanceCoordinatorSweepOrphans() async throws {
        let (container, _) = try makeOnDiskContainer()
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cas-maint-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let casStore = CASBlobStore(rootDirectory: tempRoot.appendingPathComponent("CAS", isDirectory: true))
        let draftDir = tempRoot.appendingPathComponent("Drafts", isDirectory: true)
        try FileManager.default.createDirectory(at: draftDir, withIntermediateDirectories: true)

        let messageBytes = Data("referenced-by-chat-message".utf8)
        let draftBytes = Data("referenced-by-chat-draft".utf8)
        let orphanBytes = Data("unreferenced-orphan-blob".utf8)

        let messageDigest = try casStore.storeData(messageBytes)
        let draftDigest = try casStore.storeData(draftBytes)
        let orphanDigest = try casStore.storeData(orphanBytes)

        // Reference messageDigest from a persisted ChatMessage attachment.
        let conversation = Conversation(title: "CAS Test")
        let message = ChatMessage(
            role: .user,
            content: "Has attachment",
            attachments: [
                MessageAttachment(
                    kind: .document,
                    fileName: "kept.txt",
                    mimeType: "text/plain",
                    byteSize: messageBytes.count,
                    blobDigest: messageDigest
                )
            ]
        )
        message.conversation = conversation
        container.mainContext.insert(conversation)
        container.mainContext.insert(message)
        try container.mainContext.save()

        // Reference draftDigest from a persisted draft JSON file in draftDir.
        let draft = ChatDraft(
            text: "draft with attachment",
            attachments: [
                MessageAttachment(
                    kind: .document,
                    fileName: "draft.txt",
                    mimeType: "text/plain",
                    byteSize: draftBytes.count,
                    blobDigest: draftDigest
                )
            ]
        )
        let draftURL = draftDir.appendingPathComponent("\(UUID().uuidString).json")
        try JSONEncoder().encode(draft).write(to: draftURL)

        // Fresh orphan inside the 24h grace period is retained.
        let skippedReport = await CASMaintenanceCoordinator.sweepOrphans(
            in: container,
            draftDirectory: draftDir,
            casStore: casStore,
            gracePeriod: 86_400
        )
        #expect(skippedReport.scannedCount == 3)
        #expect(skippedReport.deletedCount == 0)
        #expect(casStore.contains(digest: orphanDigest))

        // Expired orphan (gracePeriod < 0) is swept while referenced digests survive.
        let sweptReport = await CASMaintenanceCoordinator.sweepOrphans(
            in: container,
            draftDirectory: draftDir,
            casStore: casStore,
            gracePeriod: -1
        )
        #expect(sweptReport.scannedCount == 3)
        #expect(sweptReport.deletedCount == 1)
        #expect(sweptReport.reclaimedBytes == Int64(orphanBytes.count))
        #expect(!casStore.contains(digest: orphanDigest))
        #expect(casStore.contains(digest: messageDigest))
        #expect(casStore.contains(digest: draftDigest))
    }

    @Test("WebDAVObjectTransport resolves paths and conforms to SyncObjectTransport")
    func webDAVObjectTransportConformance() {
        let transport: any SyncObjectTransport = WebDAVObjectTransport(
            serverURL: "https://dav.example.com",
            root: "/Fugue/v2/",
            username: "user",
            password: "secret"
        )
        let webdav = transport as! WebDAVObjectTransport
        #expect(webdav.fullPath(for: "/blobs/abc") == "Fugue/v2/blobs/abc")
        #expect(webdav.fullPath(for: "manifest.enc") == "Fugue/v2/manifest.enc")
    }
}
