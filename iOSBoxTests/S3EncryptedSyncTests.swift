import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import os
import SwiftData
import Testing
@testable import iOSBox

private final class InMemoryObjectTransport: SyncObjectTransport, Sendable {
    struct Entry: Sendable {
        var data: Data
        var etag: String
    }

    private let state = OSAllocatedUnfairLock(initialState: [String: Entry]())
    private let putCounter = OSAllocatedUnfairLock(initialState: 0)
    private let failNextManifestPutOnce = OSAllocatedUnfairLock(initialState: false)
    private let blobReadLimits = OSAllocatedUnfairLock(initialState: [Int]())
    private let readPaths = OSAllocatedUnfairLock(initialState: [String]())

    var allPaths: [String] {
        state.withLock { Array($0.keys).sorted() }
    }

    var allBytes: [Data] {
        state.withLock { $0.values.map(\.data) }
    }

    var putCount: Int {
        putCounter.withLock { $0 }
    }

    var observedBlobReadLimits: [Int] { blobReadLimits.withLock { $0 } }

    func takeReadPaths() -> [String] {
        readPaths.withLock { paths in
            defer { paths.removeAll(keepingCapacity: true) }
            return paths
        }
    }

    func injectOneTimeManifestConflict() {
        failNextManifestPutOnce.withLock { $0 = true }
    }

    func headObject(relativePath: String) async throws -> SyncObjectMetadata {
        state.withLock { dict in
            guard let entry = dict[relativePath] else { return .missing }
            return SyncObjectMetadata(exists: true, etag: entry.etag, lastModified: Date(), contentLength: Int64(entry.data.count))
        }
    }

    func getObject(relativePath: String, maxBytes: Int) async throws -> (data: Data, metadata: SyncObjectMetadata) {
        readPaths.withLock { $0.append(relativePath) }
        if relativePath.hasPrefix(FugueV2Constants.blobsDirectoryName + "/") {
            blobReadLimits.withLock { $0.append(maxBytes) }
        }
        return try state.withLock { dict in
            guard let entry = dict[relativePath] else { throw S3SyncError.notFound }
            guard entry.data.count <= maxBytes else { throw S3SyncError.payloadTooLarge }
            return (entry.data, SyncObjectMetadata(exists: true, etag: entry.etag, lastModified: Date(), contentLength: Int64(entry.data.count)))
        }
    }

    func putObject(relativePath: String, data: Data, contentType: String, ifMatch: String?, ifNoneMatch: String?) async throws -> SyncObjectMetadata {
        if relativePath == FugueV2Constants.manifestEncryptedFileName {
            let shouldFail = failNextManifestPutOnce.withLock { flag -> Bool in
                if flag { flag = false; return true }
                return false
            }
            if shouldFail {
                throw S3SyncError.preconditionFailed
            }
        }
        return try state.withLock { dict in
            let existing = dict[relativePath]
            if ifNoneMatch == "*", existing != nil {
                throw S3SyncError.preconditionFailed
            }
            if let ifMatch, existing?.etag != ifMatch {
                throw S3SyncError.preconditionFailed
            }
            let newETag = "\"\(FugueV2Crypto.sha256Hex(of: data).prefix(16))\""
            dict[relativePath] = Entry(data: data, etag: newETag)
            putCounter.withLock { $0 += 1 }
            return SyncObjectMetadata(exists: true, etag: newETag, lastModified: Date(), contentLength: Int64(data.count))
        }
    }

    func listObjects(prefix: String, maxKeys: Int) async throws -> [String] {
        state.withLock { dict in
            dict.keys.filter { $0.hasPrefix(prefix) }.sorted().prefix(maxKeys).map { $0 }
        }
    }

    func deleteObject(relativePath: String, ifMatch: String?) async throws {
        try state.withLock { dict in
            if let ifMatch, dict[relativePath]?.etag != ifMatch {
                throw S3SyncError.preconditionFailed
            }
            dict.removeValue(forKey: relativePath)
        }
    }
}

@Suite("S3/R2 FugueV2 Encrypted Sync Integration", .serialized)
@MainActor
struct S3EncryptedSyncTests {
    @Test("An incremental S3 text edit reuses checkpointed attachments and cold revisions, and verifies repairs")
    func incrementalPushReadback() async throws {
        let staging = BackupBlobStaging()
        let cloud = InMemoryObjectTransport()
        let password = "correct-horse-battery"
        var cold = BackupService.snapshot(Conversation(title: "Archived conversation"))
        cold.updatedAt = Date(timeIntervalSinceNow: -90 * 86_400)
        cold.createdAt = cold.updatedAt
        let hot = BackupService.snapshot(Conversation(title: "Active conversation"))
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
                                    appVersion: "test", providers: [], presets: [], conversations: [cold, hot])
        let attachment = MessageAttachment(kind: .document, fileName: "notes.txt", mimeType: "text/plain",
                                           dataBase64: nil, extractedText: String(repeating: "x", count: 4096), byteSize: 4096)
        var payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "",
                                                         drafts: [hot.id: ChatDraft(attachments: [attachment])])

        let first = try await FugueV2S3SyncEngine.pushPayload(payload, password: password, transport: cloud,
                                                               casStore: staging.store, pushVerification: .incremental)
        let blob = try #require(cloud.allPaths.first { $0.hasPrefix("blobs/") })
        let coldPath = try #require(cloud.allPaths.first { $0.hasPrefix("cold-") })
        let initialReads = cloud.takeReadPaths()
        #expect(initialReads.contains(blob) && initialReads.contains(coldPath))

        payload.archive.conversations[1].title += " edited"
        let edited = try await FugueV2S3SyncEngine.pushPayload(payload, password: password, transport: cloud,
            casStore: staging.store, expectedManifestETag: first.manifestETag, checkpoint: first.checkpoint, pushVerification: .incremental)
        let editReads = cloud.takeReadPaths()
        #expect(edited.skippedBlobs == 1 && !edited.uploadedCold && edited.uploadedHot)
        #expect(!editReads.contains(blob) && !editReads.contains(coldPath))
        #expect(editReads.contains { $0.hasPrefix("hot-") })
        #expect(editReads.contains(FugueV2Constants.manifestEncryptedFileName))

        // An ETag match alone cannot authorize a direct push over a successor we have not merged.
        let previousPutCount = cloud.putCount
        await #expect(throws: S3SyncError.preconditionFailed) {
            _ = try await FugueV2S3SyncEngine.pushPayload(payload, password: password, transport: cloud,
                casStore: staging.store, expectedManifestETag: edited.manifestETag, checkpoint: first.checkpoint,
                pushVerification: .incremental, requireExactCheckpoint: true)
        }
        #expect(cloud.putCount == previousPutCount)

        // An ancestor is sufficient to validate lineage, but cannot authorize skipping object reads.
        let merged = try await FugueV2S3SyncEngine.pushPayload(payload, password: password, transport: cloud,
            casStore: staging.store, expectedManifestETag: edited.manifestETag, checkpoint: first.checkpoint, pushVerification: .incremental)
        let mergedReads = cloud.takeReadPaths()
        #expect(mergedReads.contains(blob) && mergedReads.contains(coldPath))

        try await cloud.deleteObject(relativePath: blob, ifMatch: nil)
        try await cloud.deleteObject(relativePath: coldPath, ifMatch: nil)
        let repaired = try await FugueV2S3SyncEngine.pushPayload(payload, password: password, transport: cloud,
            casStore: staging.store, expectedManifestETag: merged.manifestETag, checkpoint: merged.checkpoint, pushVerification: .incremental)
        let repairReads = cloud.takeReadPaths()
        #expect(repaired.uploadedBlobs == 1 && repaired.uploadedCold)
        #expect(repairReads.contains(blob) && repairReads.contains(coldPath))
    }

    @Test("Encrypted push/pull over SyncObjectTransport hides plaintext, deduplicates blobs, and enforces If-Match")
    func encryptedPushPullAndDeduplication() async throws {
        let casDir1 = FileManager.default.temporaryDirectory.appendingPathComponent("s3-cas1-\(UUID().uuidString)", isDirectory: true)
        let casDir2 = FileManager.default.temporaryDirectory.appendingPathComponent("s3-cas2-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: casDir1)
            try? FileManager.default.removeItem(at: casDir2)
        }
        let cas1 = CASBlobStore(rootDirectory: casDir1)
        let cas2 = CASBlobStore(rootDirectory: casDir2)
        let transport = InMemoryObjectTransport()

        let secretMarker = "TOP_SECRET_CONVERSATION_TOKEN_987654"
        let msg = MessageBackup(
            id: UUID(),
            role: "user",
            content: secretMarker,
            reasoningContent: "",
            attachments: [
                MessageAttachment(
                    kind: .document,
                    fileName: "notes.txt",
                    mimeType: "text/plain",
                    dataBase64: nil,
                    extractedText: String(repeating: "Confidential blob text ", count: 120),
                    byteSize: 2760
                )
            ],
            providerID: nil,
            providerName: "Mock",
            modelID: "m1",
            modelDisplayName: "M1",
            accentHex: "#000000",
            comparisonGroupID: nil,
            isSelectedInGroup: true,
            errorMessage: nil,
            finishReason: nil,
            promptTokens: nil,
            completionTokens: nil,
            cachedTokens: nil,
            latencyMs: nil,
            thinkingDurationMs: nil,
            synthesisSourceDigest: nil,
            latestRequestID: nil,
            assistanceMetadata: nil,
            parentMessageID: nil,
            sortIndex: 1,
            createdAt: Date()
        )
        let conv = ConversationBackup(
            id: UUID(),
            title: "Secret Sync Chat",
            isPinned: false,
            assistantID: nil,
            assistantEmoji: "💬",
            systemPrompt: "",
            temperature: 0.7,
            useCustomTemperature: false,
            topP: 1,
            maxOutputTokens: 2048,
            contextMessageLimit: 20,
            enableThinking: false,
            thinkingBudgetTokens: 1024,
            isArenaMode: false,
            primaryTarget: nil,
            arenaTargets: [],
            assistanceSettings: nil,
            activeLeafMessageID: msg.id,
            folderTag: nil,
            createdAt: Date(),
            updatedAt: Date(),
            messages: [msg],
            organizationEdits: nil,
            legacyImportID: nil,
            messageChanges: nil
        )
        let archive = BackupArchive(
            formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: Date(),
            appVersion: "1.0",
            providers: [],
            presets: [],
            conversations: [conv]
        )
        let payload = EncryptedBackupService.FullPayload(
            archive: archive,
            providerSecrets: [],
            tavilyAPIKey: "tvly-top-secret-key"
        )

        // First push uploads blob + hot state + manifest.
        let first = try await FugueV2S3SyncEngine.pushPayload(payload, password: "correct-horse-battery", transport: transport, casStore: cas1)
        #expect(first.uploadedBlobs == 1)
        #expect(first.uploadedHot == true)
        #expect(first.manifestETag != nil)

        // Verify zero plaintext leakage across all stored objects on the transport.
        for data in transport.allBytes {
            let text = String(decoding: data, as: UTF8.self)
            #expect(!text.contains(secretMarker))
            #expect(!text.contains("tvly-top-secret-key"))
        }

        // Second push reuses remote CAS blobs without re-uploading.
        let second = try await FugueV2S3SyncEngine.pushPayload(
            payload,
            password: "correct-horse-battery",
            transport: transport,
            casStore: cas1,
            expectedManifestETag: first.manifestETag,
            checkpoint: first.checkpoint
        )
        #expect(second.uploadedBlobs == 0)
        #expect(second.skippedBlobs == 1)

        // Stale ETag must fail with preconditionFailed (preventing silent overwrite).
        await #expect(throws: S3SyncError.preconditionFailed) {
            _ = try await FugueV2S3SyncEngine.pushPayload(
                payload,
                password: "correct-horse-battery",
                transport: transport,
                casStore: cas1,
                expectedManifestETag: "\"stale-etag\""
            )
        }

        // Pull into a clean CAS store decrypts and restores full payload + blob.
        let pulled = try await FugueV2S3SyncEngine.pullPayload(password: "correct-horse-battery", transport: transport, casStore: cas2, checkpoint: first.checkpoint)
        #expect(pulled.downloadedBlobs == 1)
        #expect(try #require(transport.observedBlobReadLimits.last) < 8 * 1024)
        let staging = BackupBlobStaging()
        let repeated = try await FugueV2S3SyncEngine.pullPayload(password: "correct-horse-battery", transport: transport,
                                                                     casStore: staging.store, reusableStore: cas2, checkpoint: second.checkpoint)
        #expect(repeated.downloadedBlobs == 0)
        #expect(repeated.payload.archive.conversations.first?.id == conv.id)
        #expect(pulled.payload.tavilyAPIKey == "tvly-top-secret-key")
        #expect(pulled.payload.archive.conversations.first?.messages.first?.content == secretMarker)
    }

    @Test("S3SyncChannel auto-sync respects cooldown, skips unchanged ETag, and auto-recovers from 412 conflict")
    func autoSyncPolicyAndConflictRetry() async throws {
        let suiteName = "s3-autosync-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let casDir = FileManager.default.temporaryDirectory.appendingPathComponent("s3-auto-cas-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: casDir) }
        let cas = CASBlobStore(rootDirectory: casDir)

        let schema = Schema(versionedSchema: CurrentSchema.self)
        let dbA = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let dbB = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))

        let chatA = Conversation(title: "Device A Conversation")
        dbA.mainContext.insert(chatA)
        try dbA.mainContext.save()

        let transport = InMemoryObjectTransport()
        let coordinatorA = S3SyncChannel(defaults: defaults)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // Disabled auto-sync skips foreground triggers.
        let skipped = await coordinatorA.syncIfNeeded(
            trigger: .foreground,
            context: dbA.mainContext,
            transportOverride: transport,
            passphraseOverride: "sync-pass-1234",
            casStore: cas,
            now: t0
        )
        #expect(skipped == .skipCooldown)

        // Enable auto-sync: initial push uploads encrypted snapshot.
        coordinatorA.autoSyncEnabled = true
        coordinatorA.autoSyncIntervalMinutes = 10
        coordinatorA.markLocalDataChanged()
        let first = await coordinatorA.syncIfNeeded(
            trigger: .foreground,
            context: dbA.mainContext,
            transportOverride: transport,
            passphraseOverride: "sync-pass-1234",
            casStore: cas,
            now: t0
        )
        #expect(first == .pushOnly)
        #expect(!coordinatorA.lastRemoteETag.isEmpty)
        let putsAfterFirst = transport.putCount

        // Within cooldown (5m < 10m): skips without hitting network.
        let cooldown = await coordinatorA.syncIfNeeded(
            trigger: .foreground,
            context: dbA.mainContext,
            transportOverride: transport,
            passphraseOverride: "sync-pass-1234",
            casStore: cas,
            now: t0.addingTimeInterval(5 * 60)
        )
        #expect(cooldown == .skipCooldown)
        #expect(transport.putCount == putsAfterFirst)

        // After cooldown with unchanged ETag and no local edits: upToDate with zero writes.
        let upToDate = await coordinatorA.syncIfNeeded(
            trigger: .foreground,
            context: dbA.mainContext,
            transportOverride: transport,
            passphraseOverride: "sync-pass-1234",
            casStore: cas,
            now: t0.addingTimeInterval(15 * 60)
        )
        #expect(upToDate == .upToDate)
        #expect(transport.putCount == putsAfterFirst)

        // Device B pulls Device A's conversation via auto-sync.
        let suiteB = "s3-autosync-b-\(UUID().uuidString)"
        let defaultsB = try #require(UserDefaults(suiteName: suiteB))
        defer { defaultsB.removePersistentDomain(forName: suiteB) }
        let coordinatorB = S3SyncChannel(defaults: defaultsB)
        coordinatorB.autoSyncEnabled = true
        // Pair B with a checkpoint verified out of band from A.
        defaultsB.set(defaults.string(forKey: "iosbox.s3.snapshot.override"), forKey: "iosbox.s3.snapshot.override")
        let pulledB = await coordinatorB.syncIfNeeded(
            trigger: .foreground,
            context: dbB.mainContext,
            transportOverride: transport,
            passphraseOverride: "sync-pass-1234",
            casStore: cas,
            now: t0.addingTimeInterval(20 * 60)
        )
        #expect(pulledB == .pullThenMerge)
        let chatsOnB = try dbB.mainContext.fetch(FetchDescriptor<Conversation>())
        #expect(chatsOnB.contains { $0.id == chatA.id })

        // Inject a one-time HTTP 412 manifest conflict and verify automatic pull-merge-retry succeeds.
        coordinatorA.markLocalDataChanged()
        transport.injectOneTimeManifestConflict()
        let retried = await coordinatorA.syncIfNeeded(
            trigger: .foreground,
            context: dbA.mainContext,
            transportOverride: transport,
            passphraseOverride: "sync-pass-1234",
            casStore: cas,
            now: t0.addingTimeInterval(35 * 60)
        )
        #expect(retried == .pushOnly)
        #expect(coordinatorA.lastError == nil)
    }

    @Test("S3 config restore from encrypted backup never overwrites existing local configuration")
    func encryptedS3ConfigRestorePreservesLocal() throws {
        let suiteName = "s3-restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let keychain = KeychainService(serviceName: "com.iosbox.test.s3-restore.\(UUID().uuidString)")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let incoming = S3SyncConfig(
            endpointURL: "https://abc.r2.cloudflarestorage.com",
            region: "auto",
            bucket: "fugue-sync",
            prefix: "Fugue/v2",
            usePathStyle: true
        )
        #expect(!S3SyncCredentialsStore.restoreFromEncryptedBackup(config: incoming, secrets: nil, defaults: defaults, keychain: keychain, approvedDestination: true))
        #expect(S3SyncCredentialsStore.loadConfig(defaults: defaults, keychain: keychain).bucket.isEmpty)
        S3SyncCredentialsStore.saveConfig(incoming, defaults: defaults, keychain: keychain)

        // Second restore with different bucket must NOT clobber existing local config.
        let other = S3SyncConfig(
            endpointURL: "https://other.r2.cloudflarestorage.com",
            region: "auto",
            bucket: "other-bucket",
            prefix: "Fugue/v2",
            usePathStyle: true
        )
        #expect(!S3SyncCredentialsStore.restoreFromEncryptedBackup(config: other, secrets: nil, defaults: defaults, keychain: keychain, approvedDestination: true))
        #expect(S3SyncCredentialsStore.loadConfig(defaults: defaults, keychain: keychain).bucket == "fugue-sync")
    }
}

// Delivers a stale first HEAD response after the other device has published.
private final class DiagnosticFirstManifestRead: SyncObjectTransport, Sendable {
    private let backing: InMemoryObjectTransport
    private let hasFired = OSAllocatedUnfairLock(initialState: false)
    private let afterFirstRead: @MainActor @Sendable () async throws -> Void

    init(backing: InMemoryObjectTransport, afterFirstRead: @escaping @MainActor @Sendable () async throws -> Void) {
        self.backing = backing
        self.afterFirstRead = afterFirstRead
    }

    func headObject(relativePath: String) async throws -> SyncObjectMetadata {
        let observed = try await backing.headObject(relativePath: relativePath)
        if relativePath == FugueV2Constants.manifestEncryptedFileName {
            let shouldFire = hasFired.withLock { fired in
                guard !fired else { return false }
                fired = true
                return true
            }
            if shouldFire {
                try #require(!observed.exists)
                try await afterFirstRead()
            }
        }
        return observed
    }

    func getObject(relativePath: String, maxBytes: Int) async throws -> (data: Data, metadata: SyncObjectMetadata) {
        try await backing.getObject(relativePath: relativePath, maxBytes: maxBytes)
    }

    func putObject(relativePath: String, data: Data, contentType: String, ifMatch: String?, ifNoneMatch: String?) async throws -> SyncObjectMetadata {
        try await backing.putObject(relativePath: relativePath, data: data, contentType: contentType, ifMatch: ifMatch, ifNoneMatch: ifNoneMatch)
    }

    func listObjects(prefix: String, maxKeys: Int) async throws -> [String] {
        try await backing.listObjects(prefix: prefix, maxKeys: maxKeys)
    }

    func deleteObject(relativePath: String, ifMatch: String?) async throws {
        try await backing.deleteObject(relativePath: relativePath, ifMatch: ifMatch)
    }
}

/// Simulates a stale KDF HEAD or a forged revision-existence response.
private final class S3MisleadingTransport: SyncObjectTransport, Sendable {
    let backing: InMemoryObjectTransport
    let hideKDF: Bool
    let forgeRevision: Bool
    let replaceKDFOnPublication: Bool
    init(_ backing: InMemoryObjectTransport, hideKDF: Bool = false, forgeRevision: Bool = false, replaceKDFOnPublication: Bool = false) {
        self.backing = backing; self.hideKDF = hideKDF; self.forgeRevision = forgeRevision
        self.replaceKDFOnPublication = replaceKDFOnPublication
    }
    func headObject(relativePath: String) async throws -> SyncObjectMetadata {
        if hideKDF && relativePath == FugueV2Constants.kdfFileName { return .missing }
        if forgeRevision && relativePath.hasPrefix("hot-") {
            return SyncObjectMetadata(exists: true, etag: "\"forged\"", lastModified: nil, contentLength: nil)
        }
        return try await backing.headObject(relativePath: relativePath)
    }
    func getObject(relativePath: String, maxBytes: Int) async throws -> (data: Data, metadata: SyncObjectMetadata) {
        try await backing.getObject(relativePath: relativePath, maxBytes: maxBytes)
    }
    func putObject(relativePath: String, data: Data, contentType: String, ifMatch: String?, ifNoneMatch: String?) async throws -> SyncObjectMetadata {
        let result = try await backing.putObject(relativePath: relativePath, data: data, contentType: contentType, ifMatch: ifMatch, ifNoneMatch: ifNoneMatch)
        if replaceKDFOnPublication && relativePath == FugueV2Constants.manifestEncryptedFileName {
            let changed = FugueV2KDFDocument(saltBase64: Data(repeating: 9, count: 16).base64EncodedString(), isEncrypted: true)
            _ = try await backing.putObject(relativePath: FugueV2Constants.kdfFileName, data: JSONEncoder().encode(changed),
                                             contentType: "application/json", ifMatch: nil, ifNoneMatch: nil)
        }
        return result
    }
    func listObjects(prefix: String, maxKeys: Int) async throws -> [String] { try await backing.listObjects(prefix: prefix, maxKeys: maxKeys) }
    func deleteObject(relativePath: String, ifMatch: String?) async throws { try await backing.deleteObject(relativePath: relativePath, ifMatch: ifMatch) }
}

private actor S3PauseGate {
    private(set) var started = false
    private var continuation: CheckedContinuation<Void, Never>?
    func hold() async {
        started = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private struct S3PausedTransport: SyncObjectTransport {
    let base: InMemoryObjectTransport
    let gate: S3PauseGate
    func headObject(relativePath: String) async throws -> SyncObjectMetadata {
        await gate.hold()
        return try await base.headObject(relativePath: relativePath)
    }
    func getObject(relativePath: String, maxBytes: Int) async throws -> (data: Data, metadata: SyncObjectMetadata) {
        try await base.getObject(relativePath: relativePath, maxBytes: maxBytes)
    }
    func putObject(relativePath: String, data: Data, contentType: String, ifMatch: String?, ifNoneMatch: String?) async throws -> SyncObjectMetadata {
        try await base.putObject(relativePath: relativePath, data: data, contentType: contentType, ifMatch: ifMatch, ifNoneMatch: ifNoneMatch)
    }
    func listObjects(prefix: String, maxKeys: Int) async throws -> [String] { try await base.listObjects(prefix: prefix, maxKeys: maxKeys) }
    func deleteObject(relativePath: String, ifMatch: String?) async throws { try await base.deleteObject(relativePath: relativePath, ifMatch: ifMatch) }
}

private struct S3LoseManifestReply: SyncObjectTransport {
    let base: InMemoryObjectTransport
    func headObject(relativePath: String) async throws -> SyncObjectMetadata { try await base.headObject(relativePath: relativePath) }
    func getObject(relativePath: String, maxBytes: Int) async throws -> (data: Data, metadata: SyncObjectMetadata) {
        try await base.getObject(relativePath: relativePath, maxBytes: maxBytes)
    }
    func putObject(relativePath: String, data: Data, contentType: String, ifMatch: String?, ifNoneMatch: String?) async throws -> SyncObjectMetadata {
        let result = try await base.putObject(relativePath: relativePath, data: data, contentType: contentType, ifMatch: ifMatch, ifNoneMatch: ifNoneMatch)
        if relativePath == FugueV2Constants.manifestEncryptedFileName { throw URLError(.networkConnectionLost) }
        return result
    }
    func listObjects(prefix: String, maxKeys: Int) async throws -> [String] { try await base.listObjects(prefix: prefix, maxKeys: maxKeys) }
    func deleteObject(relativePath: String, ifMatch: String?) async throws { try await base.deleteObject(relativePath: relativePath, ifMatch: ifMatch) }
}

extension S3EncryptedSyncTests {
    @Test("Legacy manifests remain readable and authenticated blob sizes must match the digest list")
    func authenticatedBlobSizesValidate() throws {
        let digest = String(repeating: "a", count: 64)
        let manifest = FugueV2Manifest(appVersion: "test", deviceID: "fixture", hotRevisionDigest: digest,
                                       coldRevisionDigest: nil, knownBlobDigests: [digest],
                                       hotConversationIDs: [], coldConversationIDs: [], isEncrypted: true)
        let decoded = try JSONDecoder().decode(FugueV2Manifest.self, from: JSONEncoder().encode(manifest))
        #expect(decoded.blobPlainSizes == nil)
        try FugueV2Packager.validateManifest(decoded, encrypted: true)
        var invalid = decoded
        invalid.blobPlainSizes = []
        #expect(throws: FugueV2CryptoError.self) { try FugueV2Packager.validateManifest(invalid, encrypted: true) }
        invalid.blobPlainSizes = [Int.max]
        #expect(throws: FugueV2CryptoError.self) { try FugueV2Packager.validateManifest(invalid, encrypted: true) }
    }

    @Test("Interrupted first S3 publication resumes only with this device's KDF proof")
    func initialPublicationResumesFromLocalProof() async throws {
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
                                    appVersion: "test", providers: [], presets: [], conversations: [])
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        let transport = InMemoryObjectTransport()
        let proof = SyncInitializationProof(kind: "s3-test", scope: UUID().uuidString)
        let unrelated = SyncInitializationProof(kind: "s3-test", scope: UUID().uuidString)
        defer { proof.clear(); unrelated.clear() }
        transport.injectOneTimeManifestConflict()
        await #expect(throws: S3SyncError.preconditionFailed) {
            _ = try await FugueV2S3SyncEngine.pushPayload(payload, password: "long-enough-password", transport: transport,
                                                            initializationProof: proof)
        }
        #expect(transport.allPaths.contains(FugueV2Constants.kdfFileName))
        #expect(!transport.allPaths.contains(FugueV2Constants.manifestEncryptedFileName))
        await #expect(throws: S3SyncError.unverifiedInitialization) {
            _ = try await FugueV2S3SyncEngine.pushPayload(payload, password: "long-enough-password", transport: transport,
                                                            initializationProof: unrelated)
        }
        _ = try await FugueV2S3SyncEngine.pushPayload(payload, password: "long-enough-password", transport: transport,
                                                      initializationProof: proof)
        #expect(transport.allPaths.contains(FugueV2Constants.manifestEncryptedFileName))
    }

    @Test("S3 recovers an initial manifest only after its exact locally recorded publication authenticates")
    func initialPublicationRecoveryRequiresExactProof() async throws {
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
                                    appVersion: "test", providers: [], presets: [], conversations: [])
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        let cloud = InMemoryObjectTransport()
        let proof = SyncInitializationProof(kind: "s3-test", scope: UUID().uuidString)
        let unrelated = SyncInitializationProof(kind: "s3-test", scope: UUID().uuidString)
        defer { proof.clear(); unrelated.clear() }
        cloud.injectOneTimeManifestConflict()
        await #expect(throws: S3SyncError.preconditionFailed) {
            _ = try await FugueV2S3SyncEngine.pushPayload(payload, password: "long-enough-password", transport: cloud,
                                                         initializationProof: proof)
        }
        let report = try await FugueV2S3SyncEngine.pushPayload(payload, password: "long-enough-password", transport: cloud,
                                                              initializationProof: proof)
        #expect(try await FugueV2S3SyncEngine.recoverInitialCheckpoint(password: "long-enough-password", transport: cloud, proof: proof) == report.checkpoint)
        #expect(try await FugueV2S3SyncEngine.recoverInitialCheckpoint(password: "long-enough-password", transport: cloud, proof: unrelated) == nil)
        await #expect(throws: (any Error).self) {
            _ = try await FugueV2S3SyncEngine.recoverInitialCheckpoint(password: "wrong-password", transport: cloud, proof: proof)
        }
        let original = try await cloud.getObject(relativePath: FugueV2Constants.manifestEncryptedFileName, maxBytes: 4 * 1024 * 1024).data
        _ = try await cloud.putObject(relativePath: FugueV2Constants.manifestEncryptedFileName, data: Data("another snapshot".utf8),
                                      contentType: "application/octet-stream", ifMatch: nil, ifNoneMatch: nil)
        #expect(try await FugueV2S3SyncEngine.recoverInitialCheckpoint(password: "long-enough-password", transport: cloud, proof: proof) == nil)
        _ = try await cloud.putObject(relativePath: FugueV2Constants.manifestEncryptedFileName, data: original,
                                      contentType: "application/octet-stream", ifMatch: nil, ifNoneMatch: nil)
        #expect(try await FugueV2S3SyncEngine.recoverInitialCheckpoint(password: "long-enough-password", transport: cloud, proof: proof) == report.checkpoint)
    }

    @Test("Definite conditional-write rejections do not exhaust initialization retries")
    func rejectedInitialProposalsDoNotAccumulate() throws {
        let proof = SyncInitializationProof(kind: "s3-test", scope: UUID().uuidString)
        defer { proof.clear() }
        let kdf = try proof.prepare(FugueV2KDFDocument(saltBase64: Data(repeating: 1, count: 16).base64EncodedString(), isEncrypted: true))
        let uncertain = Data("uncertain request".utf8)
        let earlier = UUID()
        try proof.recordPublication(uncertain, kdf: kdf, checkpoint: earlier)
        for index in 0..<40 {
            let body = Data("rejected-\(index)".utf8)
            let checkpoint = UUID()
            try proof.recordPublication(body, kdf: kdf, checkpoint: checkpoint)
            try proof.discardRejectedPublication(body, kdf: kdf, checkpoint: checkpoint)
            #expect(try proof.checkpoint(for: body, kdf: kdf) == nil)
        }
        #expect(try proof.checkpoint(for: uncertain, kdf: kdf) == earlier)
    }

    @Test("S3 trust scopes preserve case-sensitive endpoint paths")
    func trustScopeDistinguishesPaths() {
        let a = S3SyncConfig(endpointURL: "https://S3.example.com/TeamA", bucket: "test-bucket")
        let b = S3SyncConfig(endpointURL: "https://s3.example.com/teama", bucket: "test-bucket")
        let same = S3SyncConfig(endpointURL: "https://s3.example.com/TeamA", bucket: "test-bucket")
        #expect(FugueV2S3SyncEngine.cacheScope(for: a) != FugueV2S3SyncEngine.cacheScope(for: b))
        #expect(FugueV2S3SyncEngine.cacheScope(for: a) == FugueV2S3SyncEngine.cacheScope(for: same))
    }

    @Test("S3 conflict enforces the KDF floor and a forged revision HEAD cannot publish")
    func rejectsWeakConflictAndMissingRevision() async throws {
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
                                    appVersion: "test", providers: [], presets: [], conversations: [])
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        for iterations in [FugueV2Constants.minimumIterations, FugueV2Constants.pbkdf2Iterations] {
            let backing = InMemoryObjectTransport()
            let document = FugueV2KDFDocument(formatVersion: 3, iterations: iterations,
                                               saltBase64: Data(repeating: 1, count: 16).base64EncodedString(), isEncrypted: true)
            _ = try await backing.putObject(relativePath: FugueV2Constants.kdfFileName, data: JSONEncoder().encode(document),
                                             contentType: "application/json", ifMatch: nil, ifNoneMatch: "*")
            let transport = S3MisleadingTransport(backing, hideKDF: true)
            if iterations == FugueV2Constants.minimumIterations {
                await #expect(throws: FugueV2CryptoError.self) {
                    _ = try await FugueV2S3SyncEngine.pushPayload(payload, password: "long-enough-password", transport: transport)
                }
                #expect(!backing.allPaths.contains(FugueV2Constants.manifestEncryptedFileName))
            } else {
                await #expect(throws: S3SyncError.unverifiedInitialization) {
                    _ = try await FugueV2S3SyncEngine.pushPayload(payload, password: "long-enough-password", transport: transport)
                }
                #expect(!backing.allPaths.contains(FugueV2Constants.manifestEncryptedFileName))
                await #expect(throws: S3SyncError.unverifiedInitialization) {
                    _ = try await FugueV2S3SyncEngine.pushPayload(payload, password: "long-enough-password", transport: backing)
                }
            }
        }
        let backing = InMemoryObjectTransport()
        await #expect(throws: S3SyncError.notFound) {
            _ = try await FugueV2S3SyncEngine.pushPayload(payload, password: "long-enough-password",
                                                           transport: S3MisleadingTransport(backing, forgeRevision: true))
        }
        #expect(!backing.allPaths.contains(FugueV2Constants.manifestEncryptedFileName))
        let changed = InMemoryObjectTransport()
        await #expect(throws: CloudSyncError.unverifiedPublication) {
            _ = try await FugueV2S3SyncEngine.pushPayload(payload, password: "long-enough-password",
                transport: S3MisleadingTransport(changed, replaceKDFOnPublication: true))
        }
    }

    @MainActor
    private final class DiagnosticDevice {
        let suite: String
        let defaults: UserDefaults
        let cas: CASBlobStore
        let cloud: InMemoryObjectTransport
        var coordinator: S3SyncChannel
        var database: ModelContainer
        let passphrase = "synthetic-diagnostic-2026"

        init(cloud: InMemoryObjectTransport) throws {
            let suite = "audit.s3." + UUID().uuidString
            self.suite = suite
            let defaults = try #require(UserDefaults(suiteName: suite))
            self.defaults = defaults
            self.cloud = cloud
            self.cas = CASBlobStore(rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
            self.coordinator = S3SyncChannel(defaults: defaults)
            self.database = try Self.emptyDatabase()
            coordinator.autoSyncEnabled = true
            coordinator.autoSyncIntervalMinutes = 5
        }

        static func emptyDatabase() throws -> ModelContainer {
            let schema = Schema(versionedSchema: CurrentSchema.self)
            return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        }

        func clean() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cas.rootDirectory)
        }

        func create(_ title: String) throws -> UUID {
            let chat = Conversation(title: title)
            database.mainContext.insert(chat)
            try database.mainContext.save()
            coordinator.markLocalDataChanged()
            return chat.id
        }

        func sync(minute: Int, via transport: (any SyncObjectTransport)? = nil) async -> CloudSyncDecision {
            await coordinator.syncIfNeeded(trigger: .foreground, context: database.mainContext,
                                           transportOverride: transport ?? cloud, passphraseOverride: passphrase,
                                           casStore: cas, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(minute * 60)))
        }

        func cloudIDs() async throws -> [UUID] {
            let code = try #require(defaults.string(forKey: "iosbox.s3.snapshot.override").flatMap(UUID.init(uuidString:)))
            let snapshot = try await FugueV2S3SyncEngine.pullPayload(password: passphrase, transport: cloud, casStore: cas, checkpoint: code)
            return snapshot.payload.archive.conversations.map(\.id)
        }
    }

    @Test("Disabling and re-enabling auto sync cancels a pending old operation")
    func autoSyncRevocationStopsPendingOperation() async throws {
        let cloud = InMemoryObjectTransport()
        let device = try DiagnosticDevice(cloud: cloud)
        defer { device.clean() }
        _ = try device.create("Local data")
        let gate = S3PauseGate()
        let task = Task { @MainActor in await device.sync(minute: 0, via: S3PausedTransport(base: cloud, gate: gate)) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await gate.started) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.started)
        device.coordinator.autoSyncEnabled = false
        device.coordinator.autoSyncEnabled = true
        await gate.release()
        #expect(await task.value == .skipCooldown)
        #expect(cloud.allPaths.isEmpty)
        #expect(device.coordinator.hasLocalChangesPending)
    }

    @Test("S3 retries after the server commits but the first publication reply is lost")
    func recoversAfterLostManifestReply() async throws {
        let cloud = InMemoryObjectTransport()
        let device = try DiagnosticDevice(cloud: cloud)
        let proof = SyncInitializationProof(kind: "s3", scope: "override")
        proof.clear()
        defer { proof.clear(); device.clean() }
        let id = try device.create("Local record before interruption")
        _ = await device.sync(minute: 0, via: S3LoseManifestReply(base: cloud))
        #expect(device.coordinator.lastError != nil)
        #expect(cloud.allPaths.contains(FugueV2Constants.manifestEncryptedFileName))
        #expect(device.defaults.string(forKey: "iosbox.s3.snapshot.override") == nil)
        _ = await device.sync(minute: 1)
        #expect(device.coordinator.lastError == nil)
        #expect(device.defaults.string(forKey: "iosbox.s3.snapshot.override") != nil)
        #expect(try await device.cloudIDs() == [id])
        #expect(try !proof.hasPendingPublication())
    }

    @Test("S3 destination and credentials switch together and survive interrupted saves")
    func pairedConfigurationHandlesWriteFailures() throws {
        let old = S3SyncConfig(endpointURL: "https://old.invalid", bucket: "fixture-bucket")
        let next = S3SyncConfig(endpointURL: "https://new.invalid", bucket: "fixture-bucket")
        let suite = "s3-pair-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = KeychainService(serviceName: "com.iosbox.test.s3-pair.\(UUID().uuidString)")
        var createdAccounts: [String] = []
        defer { for account in createdAccounts { keychain.deleteSecret(account: account) } }
        func save(_ value: String, _ account: String) -> Bool {
            createdAccounts.append(account)
            return keychain.saveRevocableExactSecret(value, account: account)
        }
        #expect(S3SyncCredentialsStore.savePairedConfiguration(old, accessKey: "old-access", secretKey: "old-secret",
            passphrase: "old-passphrase", defaults: defaults, keychain: keychain, save: save))
        let oldSnapshot = try S3SyncCredentialsStore.snapshot(defaults: defaults, keychain: keychain)
        let beforeRevision = S3SyncCredentialsStore.authorizationRevision(defaults: defaults)
        #expect(S3SyncCredentialsStore.savePairedConfiguration(old, accessKey: "old-access", secretKey: "old-secret",
            passphrase: "old-passphrase", defaults: defaults, keychain: keychain, save: { _, _ in false }))
        #expect(S3SyncCredentialsStore.authorizationRevision(defaults: defaults) == beforeRevision)
        for pretendSuccess in [false] {
            let ok = S3SyncCredentialsStore.savePairedConfiguration(next, accessKey: "new-access", secretKey: "new-secret",
                passphrase: "  exact passphrase  ", defaults: defaults, keychain: keychain,
                save: { _, _ in pretendSuccess })
            #expect(!ok)
            #expect(S3SyncCredentialsStore.loadConfig(defaults: defaults, keychain: keychain) == old)
            #expect(S3SyncCredentialsStore.loadCredentials(keychain: keychain, defaults: defaults).passphrase == "old-passphrase")
        }
        #expect(S3SyncCredentialsStore.savePairedConfiguration(next, accessKey: "new-access", secretKey: "new-secret",
            passphrase: "  exact passphrase  ", defaults: defaults, keychain: keychain, save: save))
        #expect(S3SyncCredentialsStore.loadConfig(defaults: defaults, keychain: keychain) == next)
        #expect(S3SyncCredentialsStore.loadCredentials(keychain: keychain, defaults: defaults).passphrase == "  exact passphrase  ")
        #expect(oldSnapshot.config == old && oldSnapshot.backupSecrets?["accessKey"] == "old-access")
        #expect(!S3SyncCredentialsStore.savePairedConfiguration(old, accessKey: "old-access", secretKey: "old-secret",
            passphrase: "old-passphrase", defaults: defaults, keychain: keychain, expectedOriginal: oldSnapshot))
        #expect(S3SyncCredentialsStore.loadConfig(defaults: defaults, keychain: keychain) == next)
        #expect(S3SyncCredentialsStore.savePairedConfiguration(old, accessKey: "old-access", secretKey: "old-secret",
            passphrase: "old-passphrase", defaults: defaults, keychain: keychain, save: save))
        #expect(!S3SyncCredentialsStore.savePairedConfiguration(next, accessKey: "new-access", secretKey: "new-secret",
            passphrase: "  exact passphrase  ", defaults: defaults, keychain: keychain,
            expectedOriginal: oldSnapshot, expectedRevision: beforeRevision))
        #expect(S3SyncCredentialsStore.savePairedConfiguration(next, accessKey: "new-access", secretKey: "new-secret",
            passphrase: "  exact passphrase  ", defaults: defaults, keychain: keychain, save: save))
        defaults.removePersistentDomain(forName: suite)
        #expect(S3SyncCredentialsStore.loadConfig(defaults: defaults, keychain: keychain) == next)
        #expect(S3SyncCredentialsStore.isConfigured(defaults: defaults, keychain: keychain))
        let account = "s3-exact-test/\(UUID().uuidString)"
        defer { KeychainService.shared.deleteSecret(account: account) }
        #expect(KeychainService.shared.saveRevocableExactSecret("  exact passphrase  ", account: account))
        KeychainService.shared.clearCache()
        #expect(KeychainService.shared.loadSecret(account: account) == "  exact passphrase  ")
    }

    @Test("Interleaved first writes preserve both devices’ conversations")
    func initialWriteInterleavingPreservesBothChats() async throws {
        let cloud = InMemoryObjectTransport()
        let a = try DiagnosticDevice(cloud: cloud)
        let b = try DiagnosticDevice(cloud: cloud)
        defer { a.clean(); b.clean() }
        let idA = try a.create("Device A synthetic record")
        let idB = try b.create("Device B synthetic record")
        let concurrent = DiagnosticFirstManifestRead(backing: cloud) {
            // B publishes after the server has answered A's first HEAD while A's response is in flight.
            let published = await b.sync(minute: 0)
            try #require(published == .pushOnly)
            try #require(b.coordinator.lastError == nil)
            let firstIDs = try await b.cloudIDs()
            try #require(firstIDs == [idB])
        }
        let rejected = await a.sync(minute: 0, via: concurrent)
        #expect(rejected == .skipCooldown)
        #expect(a.coordinator.lastError != nil)
        // The first untrusted concurrent writer cannot be merged until paired.
        a.defaults.set(b.defaults.string(forKey: "iosbox.s3.snapshot.override"), forKey: "iosbox.s3.snapshot.override")
        let published = await a.sync(minute: 1)
        #expect(published == .pullMergeThenPush)
        #expect(a.coordinator.lastError == nil)
        let finalIDs = try await a.cloudIDs()
        #expect(Set(finalIDs) == [idA, idB])
    }

    @Test("Rebuilt stores recover existing S3 data before publishing")
    func rebuiltStoreRecoversExistingCloud() async throws {
        let cloud = InMemoryObjectTransport()
        let device = try DiagnosticDevice(cloud: cloud)
        defer { device.clean() }
        let oldID = try device.create("Pre-rebuild synthetic record")
        let first = await device.sync(minute: 0)
        try #require(first == .pushOnly)
        let initialIDs = try await device.cloudIDs()
        try #require(initialIDs == [oldID])
        let baseline = device.coordinator.lastRemoteETag
        try #require(!baseline.isEmpty)

        // Use the same reseeding and sync-reset entry points as makeContainer() after confirmed corruption.
        // The replacement is a fresh in-memory store. No database files are damaged for this test.
        DataSeeder.resetSeedFlagsForRebuiltStore(in: device.defaults)
        PersistenceController.resetSyncAfterStoreRebuild(in: device.defaults)
        device.database = try DiagnosticDevice.emptyDatabase()
        device.coordinator = S3SyncChannel(defaults: device.defaults)
        #expect(device.coordinator.lastRemoteETag.isEmpty)
        let checked = await device.sync(minute: 10)
        try #require(checked == .pullThenMerge)
        let localCount = try device.database.mainContext.fetchCount(FetchDescriptor<Conversation>())
        #expect(localCount == 1)
        let checkedIDs = try await device.cloudIDs()
        try #require(checkedIDs == [oldID])

        let newID = try device.create("Post-rebuild synthetic record")
        let republished = await device.sync(minute: 20)
        #expect(republished == .pushOnly)
        #expect(device.coordinator.lastError == nil)
        let finalIDs = try await device.cloudIDs()
        #expect(Set(finalIDs) == [oldID, newID])
    }

    @Test("Publishing S3 snapshots retains prior hot and cold revisions and reuses the local cold archive cache")
    func retainsPriorRevisionsAndReusesColdArchiveCache() async throws {
        let casDir = FileManager.default.temporaryDirectory.appendingPathComponent("s3-revisions-cas-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("s3-revisions-cache-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: casDir)
            try? FileManager.default.removeItem(at: cacheDir)
        }
        let cas = CASBlobStore(rootDirectory: casDir)
        let coldCache = ColdArchiveCache(directory: cacheDir)
        let transport = InMemoryObjectTransport()
        let password = "correct-horse-battery"

        func makePayload(revision: Int, coldDate: Date) -> EncryptedBackupService.FullPayload {
            let coldConv = ConversationBackup(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                title: "Cold revision \(revision)",
                isPinned: false,
                assistantID: nil,
                assistantEmoji: "📚",
                systemPrompt: "",
                temperature: 0.7,
                useCustomTemperature: false,
                topP: 1,
                maxOutputTokens: 2048,
                contextMessageLimit: 20,
                enableThinking: false,
                thinkingBudgetTokens: 1024,
                isArenaMode: false,
                primaryTarget: nil,
                arenaTargets: [],
                assistanceSettings: nil,
                activeLeafMessageID: nil,
                folderTag: nil,
                createdAt: coldDate,
                updatedAt: coldDate,
                messages: []
            )
            let hotConv = ConversationBackup(
                id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
                title: "Hot revision \(revision)",
                isPinned: false,
                assistantID: nil,
                assistantEmoji: "💬",
                systemPrompt: "",
                temperature: 0.7,
                useCustomTemperature: false,
                topP: 1,
                maxOutputTokens: 2048,
                contextMessageLimit: 20,
                enableThinking: false,
                thinkingBudgetTokens: 1024,
                isArenaMode: false,
                primaryTarget: nil,
                arenaTargets: [],
                assistanceSettings: nil,
                activeLeafMessageID: nil,
                folderTag: nil,
                createdAt: Date(),
                updatedAt: Date(),
                messages: []
            )
            let archive = BackupArchive(
                formatVersion: BackupArchive.currentFormatVersion,
                exportedAt: Date(),
                appVersion: "1.0",
                providers: [],
                presets: [],
                conversations: [coldConv, hotConv]
            )
            return EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        }

        func revisionPaths(_ prefix: String) -> Set<String> {
            Set(transport.allPaths.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".enc") })
        }

        let oldDate = Date(timeIntervalSinceNow: -90 * 86_400)
        let sharedPayload = makePayload(revision: 1, coldDate: oldDate)
        let key = SymmetricKey(data: Data(repeating: 7, count: 32))
        let namespaceA = FugueV2S3SyncEngine.coldRevisionNamespace(key: key, scope: "root-a")
        let namespaceB = FugueV2S3SyncEngine.coldRevisionNamespace(key: key, scope: "root-b")
        let a = try FugueV2Packager.partitionPayload(sharedPayload, isEncrypted: true, casStore: cas, s3RevisionNamespace: namespaceA)
        let again = try FugueV2Packager.partitionPayload(sharedPayload, isEncrypted: true, casStore: cas, s3RevisionNamespace: namespaceA)
        let b = try FugueV2Packager.partitionPayload(sharedPayload, isEncrypted: true, casStore: cas, s3RevisionNamespace: namespaceB)
        #expect(a.manifest.coldRevisionDigest == again.manifest.coldRevisionDigest)
        #expect(a.manifest.coldRevisionDigest != b.manifest.coldRevisionDigest)
        let recovered = try FugueV2Packager.assembleFullPayload(hotData: a.hotData, coldData: a.coldData, manifest: a.manifest,
                                                                loadChapters: false, casStore: cas)
        #expect(recovered.archive.conversations.count == 2)
        let r1 = try await FugueV2S3SyncEngine.pushPayload(makePayload(revision: 1, coldDate: oldDate), password: password, transport: transport, casStore: cas)
        let oldManifest = try await transport.getObject(relativePath: FugueV2Constants.manifestEncryptedFileName, maxBytes: 4 * 1024 * 1024).data
        let firstHot = try #require(revisionPaths("hot-").first)
        let firstCold = try #require(revisionPaths("cold-").first)
        let r2 = try await FugueV2S3SyncEngine.pushPayload(makePayload(revision: 2, coldDate: oldDate), password: password, transport: transport, casStore: cas, expectedManifestETag: r1.manifestETag, checkpoint: r1.checkpoint)
        let r3 = try await FugueV2S3SyncEngine.pushPayload(makePayload(revision: 3, coldDate: oldDate), password: password, transport: transport, casStore: cas, expectedManifestETag: r2.manifestETag, checkpoint: r2.checkpoint)
        let latestManifest = try await transport.getObject(relativePath: FugueV2Constants.manifestEncryptedFileName, maxBytes: 4 * 1024 * 1024).data
        _ = try await transport.putObject(relativePath: FugueV2Constants.manifestEncryptedFileName, data: oldManifest,
                                          contentType: "application/octet-stream", ifMatch: nil, ifNoneMatch: nil)
        await #expect(throws: CloudSyncError.snapshotRollback) {
            _ = try await FugueV2S3SyncEngine.pullPayload(password: password, transport: transport, casStore: cas, checkpoint: r3.checkpoint)
        }
        _ = try await transport.putObject(relativePath: FugueV2Constants.manifestEncryptedFileName, data: latestManifest,
                                          contentType: "application/octet-stream", ifMatch: nil, ifNoneMatch: nil)

        // The latest publication must not remove snapshots an older download may still need.
        #expect(revisionPaths("hot-").count == 3)
        #expect(revisionPaths("cold-").count == 3)
        #expect(try await transport.headObject(relativePath: firstHot).exists)
        #expect(try await transport.headObject(relativePath: firstCold).exists)

        // First pull populates local cold cache; second pull hits cache without re-fetching cold object.
        let pull1 = try await FugueV2S3SyncEngine.pullPayload(
            password: password,
            transport: transport,
            casStore: cas,
            coldCache: coldCache,
            coldCacheScope: "test-scope",
            checkpoint: r2.checkpoint
        )
        #expect(pull1.reusedCachedColdArchive == false)
        #expect(pull1.manifestETag == r3.manifestETag)
        #expect(Set(pull1.payload.archive.conversations.map(\.title)) == ["Cold revision 3", "Hot revision 3"])

        let pull2 = try await FugueV2S3SyncEngine.pullPayload(
            password: password,
            transport: transport,
            casStore: cas,
            coldCache: coldCache,
            coldCacheScope: "test-scope",
            cachedKey: pull1.derivedKey,
            checkpoint: r3.checkpoint
        )
        #expect(pull2.reusedCachedColdArchive == true)
        #expect(Set(pull2.payload.archive.conversations.map(\.title)) == ["Cold revision 3", "Hot revision 3"])
    }
}
