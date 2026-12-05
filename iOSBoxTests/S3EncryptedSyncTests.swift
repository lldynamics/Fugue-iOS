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

    var allPaths: [String] {
        state.withLock { Array($0.keys).sorted() }
    }

    var allBytes: [Data] {
        state.withLock { $0.values.map(\.data) }
    }

    var putCount: Int {
        putCounter.withLock { $0 }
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
        try state.withLock { dict in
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
            expectedManifestETag: first.manifestETag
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
        let pulled = try await FugueV2S3SyncEngine.pullPayload(password: "correct-horse-battery", transport: transport, casStore: cas2)
        #expect(pulled.downloadedBlobs == 1)
        let staging = BackupBlobStaging()
        let repeated = try await FugueV2S3SyncEngine.pullPayload(password: "correct-horse-battery", transport: transport,
                                                                     casStore: staging.store, reusableStore: cas2)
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
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let incoming = S3SyncConfig(
            endpointURL: "https://abc.r2.cloudflarestorage.com",
            region: "auto",
            bucket: "fugue-sync",
            prefix: "Fugue/v2",
            usePathStyle: true
        )
        S3SyncCredentialsStore.restoreFromEncryptedBackup(config: incoming, secrets: nil, defaults: defaults)
        #expect(S3SyncCredentialsStore.loadConfig(defaults: defaults).bucket == "fugue-sync")

        // Second restore with different bucket must NOT clobber existing local config.
        let other = S3SyncConfig(
            endpointURL: "https://other.r2.cloudflarestorage.com",
            region: "auto",
            bucket: "other-bucket",
            prefix: "Fugue/v2",
            usePathStyle: true
        )
        S3SyncCredentialsStore.restoreFromEncryptedBackup(config: other, secrets: nil, defaults: defaults)
        #expect(S3SyncCredentialsStore.loadConfig(defaults: defaults).bucket == "fugue-sync")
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

extension S3EncryptedSyncTests {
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
            let snapshot = try await FugueV2S3SyncEngine.pullPayload(password: passphrase, transport: cloud, casStore: cas)
            return snapshot.payload.archive.conversations.map(\.id)
        }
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
        let published = await a.sync(minute: 0, via: concurrent)
        #expect(published == .pushOnly)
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

    @Test("S3 sync prunes superseded hot/cold revisions while retaining active and immediate predecessor, and reuses local cold cache")
    func revisionGCAndColdArchiveCache() async throws {
        let casDir = FileManager.default.temporaryDirectory.appendingPathComponent("s3-gc-cas-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("s3-gc-cache-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: casDir)
            try? FileManager.default.removeItem(at: cacheDir)
        }
        let cas = CASBlobStore(rootDirectory: casDir)
        let coldCache = ColdArchiveCache(directory: cacheDir)
        let transport = InMemoryObjectTransport()
        let password = "correct-horse-battery"

        func makePayload(hotTitle: String, coldDate: Date) -> EncryptedBackupService.FullPayload {
            let coldConv = ConversationBackup(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                title: "Historical Cold Chat",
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
                title: hotTitle,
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

        let oldDate = Date(timeIntervalSinceNow: -90 * 86_400)
        let r1 = try await FugueV2S3SyncEngine.pushPayload(makePayload(hotTitle: "Rev 1", coldDate: oldDate), password: password, transport: transport, casStore: cas)
        let r2 = try await FugueV2S3SyncEngine.pushPayload(makePayload(hotTitle: "Rev 2", coldDate: oldDate), password: password, transport: transport, casStore: cas, expectedManifestETag: r1.manifestETag)
        let r3 = try await FugueV2S3SyncEngine.pushPayload(makePayload(hotTitle: "Rev 3", coldDate: oldDate), password: password, transport: transport, casStore: cas, expectedManifestETag: r2.manifestETag)

        // After 3 distinct hot revisions, Rev 1 must be pruned while Rev 2 & Rev 3 remain.
        #expect(r3.prunedRevisions == 1)
        let remainingHot = transport.allPaths.filter { $0.hasPrefix("hot-") && $0.hasSuffix(".enc") }
        #expect(remainingHot.count == 2)

        // First pull populates local cold cache; second pull hits cache without re-fetching cold object.
        let pull1 = try await FugueV2S3SyncEngine.pullPayload(
            password: password,
            transport: transport,
            casStore: cas,
            coldCache: coldCache,
            coldCacheScope: "test-scope"
        )
        #expect(pull1.reusedCachedColdArchive == false)
        #expect(pull1.payload.archive.conversations.count == 2)

        let pull2 = try await FugueV2S3SyncEngine.pullPayload(
            password: password,
            transport: transport,
            casStore: cas,
            coldCache: coldCache,
            coldCacheScope: "test-scope",
            cachedKey: pull1.derivedKey
        )
        #expect(pull2.reusedCachedColdArchive == true)
        #expect(pull2.payload.archive.conversations.count == 2)
    }
}
