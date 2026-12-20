import CryptoKit
import Foundation
import FuguePersistence
import SwiftData
import XCTest
@testable import iOSBox
import FugueCore

@MainActor
final class WebDAVMergeRegressionTests: XCTestCase {
    func testColdArchiveCacheSkipsSecondDownloadRecoversDamageAndSeparatesAccounts() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let cache = WebDAVColdArchiveCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let remote = try database()
        let chat = Conversation(title: "Archived conversation")
        chat.updatedAt = Date().addingTimeInterval(-90 * 86_400)
        remote.mainContext.insert(chat)
        try remote.mainContext.save()
        let archive = try BackupService.makeArchive(context: remote.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let published = try await push(.init(archive: archive, providerSecrets: [], tavilyAPIKey: ""), to: fixture)
        let digest = try XCTUnwrap(published.manifest.coldRevisionDigest)
        let get = "GET " + WebDAVRevisionKind.cold.fileName(digest: digest)
        let coordinator = WebDAVSyncChannel(defaults: fixture.defaults, coldCache: cache)
        let prefs = fixture.preferences
        func download() async throws {
            _ = try await coordinator.forceDownloadAndMerge(serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath,
                username: prefs.webDAVUsername, password: "stub", passphrase: fixture.passphrase,
                context: fixture.database.mainContext, preferences: prefs, trustedSnapshot: published.checkpoint, session: fixture.session)
        }
        _ = fixture.server.takeRequests()
        try await download()
        XCTAssertTrue(fixture.server.takeRequests().contains(get))
        try await download()
        XCTAssertFalse(fixture.server.takeRequests().contains(get))
        let scope = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: cache.directory, includingPropertiesForKeys: nil).first)
        let file = scope.appendingPathComponent(digest)
        XCTAssertEqual(try Data(contentsOf: file), fixture.server.snapshot()[WebDAVRevisionKind.cold.fileName(digest: digest)])
        try Data("damaged cache".utf8).write(to: file)
        try await download()
        XCTAssertTrue(fixture.server.takeRequests().contains(get))
        prefs.webDAVUsername = "different-fixture-account"
        try await download()
        XCTAssertTrue(fixture.server.takeRequests().contains(get))
    }

    private func database(at url: URL? = nil) throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let configuration = url.map { ModelConfiguration(schema: schema, url: $0, cloudKitDatabase: .none) }
            ?? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: configuration)
    }

    func testOfflineMemoryUnionKeepsEveryRecordAndThePromptLimit() throws {
        let url = try TestStoreDirectory.make().appendingPathComponent("memory.store")
        let remote = try database()
        let bindings = PresetKnowledgeStore(fileURL: nil)
        let localIDs = Set((0..<PersonalMemory.maximumCount).map { _ in UUID() })
        let remoteMemory = PersonalMemory(content: "Remote preference")
        let remoteChat = Conversation(title: "Remote chat can still sync")
        remote.mainContext.insert(remoteMemory)
        remote.mainContext.insert(remoteChat)
        try remote.mainContext.save()
        let archive = try BackupService.makeArchive(context: remote.mainContext, knowledgeStore: bindings)
        do {
            let local = try database(at: url)
            for id in localIDs { local.mainContext.insert(PersonalMemory(id: id, content: "Local preference")) }
            try local.mainContext.save()
            let summary = try BackupService.apply(.full(archive), to: local.mainContext, knowledgeStore: bindings,
                                                  tombstonePolicy: .enforce(SyncTombstoneStore(fileURL: nil)))
            XCTAssertEqual(summary.memories, 1)
            XCTAssertEqual(summary.conversations, 1)
        }
        let reopened = try database(at: url)
        let saved = try reopened.mainContext.fetch(FetchDescriptor<PersonalMemory>())
        XCTAssertEqual(Set(saved.map(\.id)), localIDs.union([remoteMemory.id]))
        XCTAssertTrue(saved.allSatisfy(\.isEnabled))
        XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<Conversation>()).map(\.id), [remoteChat.id])
        XCTAssertEqual(try PersonalMemory.prompt(in: reopened.mainContext).count, PersonalMemory.maximumCount)
        XCTAssertEqual(try PersonalMemory.prompt(in: reopened.mainContext, allowedIDs: [remoteMemory.id]).count, 1)
        XCTAssertEqual(try BackupService.makeArchive(context: reopened.mainContext, knowledgeStore: bindings).memories?.count, saved.count)
    }

    func testLegacyRemoteIsMergedBeforeConditionalV2CreationAndLeftIntact() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let remote = try database()
        let remoteChat = Conversation(title: "Legacy remote chat")
        remote.mainContext.insert(remoteChat)
        try remote.mainContext.save()
        let archive = try BackupService.makeArchive(context: remote.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let original = try EncryptedBackupService.encryptPayload(.init(archive: archive, providerSecrets: [], tavilyAPIKey: ""),
                                                               password: fixture.passphrase)
        let legacyName = "fugue-sync.enc.json"
        fixture.server.setFiles([legacyName: original])
        let coordinator = WebDAVSyncChannel(defaults: fixture.defaults)

        let summary = try await coordinator.forceDownloadAndMerge(
            serverURL: fixture.preferences.webDAVServerURL, remotePath: fixture.preferences.webDAVRemotePath,
            username: fixture.preferences.webDAVUsername, password: "stub", passphrase: fixture.passphrase,
            context: fixture.database.mainContext, preferences: fixture.preferences, allowLegacyRecovery: true, session: fixture.session
        )
        XCTAssertEqual(summary.conversations, 1)
        XCTAssertTrue(fixture.server.manifestPutConditions().isEmpty)
        XCTAssertNil(fixture.preferences.webDAVLastSyncAt)

        let local = Conversation(title: "Local offline chat")
        fixture.database.mainContext.insert(local)
        try fixture.database.mainContext.save()
        await coordinator.syncIfNeeded(trigger: .manualSmart, context: fixture.database.mainContext,
                                       preferences: fixture.preferences, credentials: ("stub", fixture.passphrase), session: fixture.session)
        XCTAssertNil(coordinator.lastSyncError)
        XCTAssertEqual(fixture.server.manifestPutConditions(), ["*"])
        let files = fixture.server.snapshot()
        XCTAssertEqual(files[legacyName], original)
        let migrated = try FugueV2TestServerHelpers.decryptV2Files(files, passphrase: fixture.passphrase)
        XCTAssertEqual(Set(migrated.archive.conversations.map(\.id)), [remoteChat.id, local.id])

        // A damaged current manifest must surface an error and must not trigger legacy import or publication.
        var damagedFiles = files
        damagedFiles[FugueV2Constants.manifestEncryptedFileName] = Data("damaged".utf8)
        fixture.server.setFiles(damagedFiles)
        let previousLegacyReads = fixture.server.legacyReadCount()
        await coordinator.syncIfNeeded(trigger: .manualSmart, context: fixture.database.mainContext,
                                       preferences: fixture.preferences, credentials: ("stub", fixture.passphrase), session: fixture.session)
        XCTAssertNotNil(coordinator.lastSyncError)
        XCTAssertEqual(fixture.server.manifestPutConditions(), ["*"])
        XCTAssertEqual(fixture.server.legacyReadCount(), previousLegacyReads)
    }

    func testFailedRemoteCredentialRestoreLeavesManifestPendingAndDoesNotUpload() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let remote = try database()
        let remoteChat = Conversation(title: "Remote content still imported")
        remote.mainContext.insert(remoteChat)
        try remote.mainContext.save()
        let archive = try BackupService.makeArchive(context: remote.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "remote-fixture-secret")
        let published = try await push(payload, to: fixture)
        let original = fixture.server.snapshot()
        fixture.preferences.webDAVLastRemoteETag = "\"previous\""
        let previousDate = Date(timeIntervalSince1970: 1_000)
        fixture.preferences.webDAVLastSyncAt = previousDate
        var attempts = 0
        let coordinator = WebDAVSyncChannel(defaults: fixture.defaults, restoreSecret: { _, _ in
            attempts += 1
            return false
        })

        for _ in 0..<2 {
            do {
                let prefs = fixture.preferences
                _ = try await coordinator.forceDownloadAndMerge(serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath,
                    username: prefs.webDAVUsername, password: "stub", passphrase: fixture.passphrase,
                    context: fixture.database.mainContext, preferences: prefs, trustedSnapshot: published.checkpoint, session: fixture.session)
                XCTFail("A failed credential write must remain visible")
            } catch {
                XCTAssertEqual(error as? CloudSyncError, .credentialRestorePending)
            }
            XCTAssertEqual(fixture.preferences.webDAVLastRemoteETag, "\"previous\"")
            XCTAssertEqual(fixture.preferences.webDAVLastSyncAt, previousDate)
            XCTAssertEqual(fixture.server.manifestPutConditions(), ["*"])
            XCTAssertEqual(fixture.server.snapshot(), original)
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(try fixture.database.mainContext.fetch(FetchDescriptor<Conversation>()).map(\.id), [remoteChat.id])
    }

    func testNewProviderActivationRetriesAfterReopeningWithoutEnablingUserDisabledProviders() throws {
        let url = try TestStoreDirectory.make().appendingPathComponent("activation.store")
        let source = try database()
        let provider = ProviderConfig(name: "Local fixture", protocolType: .openAICompatible, baseURL: "http://127.0.0.1:11434/v1",
                                      models: [ModelSpec(id: "test")])
        source.mainContext.insert(provider)
        try source.mainContext.save()
        let id = provider.id
        let archive = try BackupService.makeArchive(context: source.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let bundle = EncryptedBackupService.ProviderSecretBundle(providerID: id, rawBaseURL: provider.baseURL, isEnabled: true,
                                                                  apiKey: "fixture", secretHeaders: [:])
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [bundle], tavilyAPIKey: "")
        let tombstones = SyncTombstoneStore(fileURL: nil)
        let knowledge = PresetKnowledgeStore(fileURL: nil)

        try autoreleasepool {
            let destination = try database(at: url)
            let summary = try EncryptedBackupService.applyDecryptedPayload(payload, to: destination.mainContext,
                knowledgeStore: knowledge, tombstonePolicy: .enforce(tombstones), restoreSecret: { _, _ in false })
            XCTAssertEqual(summary.failedCredentialWrites, 1)
            XCTAssertFalse(try XCTUnwrap(destination.mainContext.fetch(FetchDescriptor<ProviderConfig>()).first).isEnabled)
            XCTAssertNotNil(try PendingProviderActivation.find(id, in: destination.mainContext))
        }
        let reopened = try database(at: url)
        let context = reopened.mainContext
        func restore() throws -> ImportSummary {
            try EncryptedBackupService.applyDecryptedPayload(payload, to: context, knowledgeStore: knowledge,
                tombstonePolicy: .enforce(tombstones), restoreSecret: { _, _ in true })
        }
        XCTAssertEqual(try restore().failedCredentialWrites, 0)
        let restored = try XCTUnwrap(context.fetch(FetchDescriptor<ProviderConfig>()).first)
        XCTAssertTrue(restored.isEnabled)
        XCTAssertNil(try PendingProviderActivation.find(id, in: context))
        restored.isEnabled = false
        try context.save()
        _ = try restore()
        XCTAssertFalse(restored.isEnabled)
    }

    func testFirstPullRequiresIndependentCheckpointAndAReplayCannotReplaceIt() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let remote = try database()
        let archive = try BackupService.makeArchive(context: remote.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        var payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        let first = try await push(payload, to: fixture)
        let older = fixture.server.snapshot()
        payload.archive.appVersion = "trusted successor"
        let latest = try await push(payload, to: fixture)
        let coordinator = WebDAVSyncChannel(defaults: fixture.defaults)
        let prefs = fixture.preferences

        func pull(trust: UUID? = nil) async throws {
            _ = try await coordinator.forceDownloadAndMerge(serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath,
                username: prefs.webDAVUsername, password: "stub", passphrase: fixture.passphrase,
                context: fixture.database.mainContext, preferences: prefs, trustedSnapshot: trust, session: fixture.session)
        }

        do { try await pull(); XCTFail("First sync must require trust from outside the server") }
        catch { XCTAssertEqual(error as? CloudSyncError, .snapshotTrustRequired) }
        try await pull(trust: first.checkpoint)
        XCTAssertEqual(try coordinator.trustedSnapshotCode(serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath,
                                                            username: prefs.webDAVUsername), latest.checkpoint)
        fixture.server.setFiles(older)
        do { try await pull(); XCTFail("An authenticated predecessor must not be merged again") }
        catch { XCTAssertEqual(error as? CloudSyncError, .snapshotRollback) }
    }

    func testPublicationRejectsUnstoredManifestAndCorruptedReusedRevision() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let remote = try database()
        let archive = try BackupService.makeArchive(context: remote.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        fixture.server.skipNextKDFWrite()
        do { _ = try await push(payload, to: fixture); XCTFail("Publication requires a readable encryption descriptor") }
        catch { XCTAssertEqual(error as? CloudSyncError, .unverifiedPublication) }
        XCTAssertTrue(fixture.server.manifestPutConditions().isEmpty)
        let first = try await push(payload, to: fixture)
        fixture.server.rejectNextManifestPut(status: 201)
        do { _ = try await push(payload, to: fixture); XCTFail("A successful status must be followed by verified readback") }
        catch { XCTAssertEqual(error as? CloudSyncError, .unverifiedPublication) }
        var corrupt = fixture.server.snapshot()
        corrupt[WebDAVRevisionKind.hot.fileName(digest: first.manifest.hotRevisionDigest)] = Data("damaged object".utf8)
        fixture.server.setFiles(corrupt)
        do { _ = try await push(payload, to: fixture); XCTFail("A corrupt reusable object must prevent publication") }
        catch { XCTAssertEqual(error as? CloudSyncError, .unverifiedPublication) }
    }

    func testOrphanedKDFDoesNotAuthorizeFirstPublication() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let document = FugueV2KDFDocument(saltBase64: Data(repeating: 1, count: 16).base64EncodedString(), isEncrypted: true)
        let original = try JSONEncoder().encode(document)
        fixture.server.setFiles([FugueV2Constants.kdfFileName: original])
        let remote = try database()
        let archive = try BackupService.makeArchive(context: remote.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        do { _ = try await push(payload, to: fixture); XCTFail("Unauthenticated initialization was accepted") }
        catch { XCTAssertEqual(error as? WebDAVSyncError, .unverifiedInitialization) }
        XCTAssertEqual(fixture.server.snapshot(), [FugueV2Constants.kdfFileName: original])
        XCTAssertTrue(fixture.server.manifestPutConditions().isEmpty)
    }

    func testInterruptedFirstPublicationResumesWithLocalInitializationProof() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let remote = try database()
        let archive = try BackupService.makeArchive(context: remote.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        fixture.server.rejectNextManifestPut(status: 503)
        do { _ = try await push(payload, to: fixture); XCTFail("Expected interrupted publication") }
        catch { }
        let before = fixture.server.snapshot()
        XCTAssertNotNil(before[FugueV2Constants.kdfFileName])
        XCTAssertNil(before[FugueV2Constants.manifestEncryptedFileName])
        _ = try await push(payload, to: fixture)
        let after = fixture.server.snapshot()
        XCTAssertEqual(after[FugueV2Constants.kdfFileName], before[FugueV2Constants.kdfFileName])
        XCTAssertNotNil(after[FugueV2Constants.manifestEncryptedFileName])
    }

    func testLostFirstPublicationReplyRecoversOnlyExactAuthenticatedSnapshot() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let remote = try database()
        let archive = try BackupService.makeArchive(context: remote.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        fixture.server.loseNextManifestPutReply()
        do { _ = try await push(payload, to: fixture); XCTFail("Expected the response to be lost") }
        catch { }
        let original = fixture.server.snapshot()
        XCTAssertNotNil(original[FugueV2Constants.manifestEncryptedFileName])
        let coordinator = WebDAVSyncChannel(defaults: fixture.defaults)
        let prefs = fixture.preferences
        func download(passphrase: String) async throws {
            _ = try await coordinator.forceDownloadAndMerge(serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath,
                username: prefs.webDAVUsername, password: "stub", passphrase: passphrase,
                context: fixture.database.mainContext, preferences: prefs, session: fixture.session)
        }
        do { try await download(passphrase: "incorrect-passphrase"); XCTFail("Wrong passphrase must not establish trust") }
        catch { }
        var changed = original
        changed[FugueV2Constants.manifestEncryptedFileName] = Data("different snapshot".utf8)
        fixture.server.setFiles(changed)
        do { try await download(passphrase: fixture.passphrase); XCTFail("Different snapshot must require independent trust") }
        catch { XCTAssertEqual(error as? CloudSyncError, .snapshotTrustRequired) }
        XCTAssertNil(try coordinator.trustedSnapshotCode(serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath,
                                                        username: prefs.webDAVUsername))
        fixture.server.setFiles(original)
        try await download(passphrase: fixture.passphrase)
        XCTAssertNotNil(try coordinator.trustedSnapshotCode(serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath,
                                                             username: prefs.webDAVUsername))
        let proof = SyncInitializationProof(kind: "webdav", scope: try FugueV2WebDAVSyncEngine.snapshotScope(
            serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath, username: prefs.webDAVUsername))
        XCTAssertFalse(try proof.hasPendingPublication())
    }

    func testAutomaticSyncStopsWhenAuthorizationIsDisabledAndReenabledDuringARequest() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let coordinator = WebDAVSyncChannel(defaults: fixture.defaults)
        fixture.preferences.webDAVAutoSyncEnabled = true
        fixture.server.delayNextHead()
        let task = Task { @MainActor in
            await coordinator.syncIfNeeded(trigger: .foreground, context: fixture.database.mainContext,
                                           preferences: fixture.preferences,
                                           credentials: ("stub", fixture.passphrase), session: fixture.session)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !fixture.server.delayedHeadStarted && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(fixture.server.delayedHeadStarted)
        fixture.preferences.webDAVAutoSyncEnabled = false
        fixture.preferences.webDAVAutoSyncEnabled = true
        await task.value
        XCTAssertTrue(fixture.server.snapshot().isEmpty)
        XCTAssertFalse(fixture.server.takeRequests().contains { $0.hasPrefix("PUT ") || $0.hasPrefix("MKCOL ") })
    }

    func testWebDAVRevalidatesBetweenManifestReadsAndDirectoryCreations() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let remote = try database()
        let archive = try BackupService.makeArchive(context: remote.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        _ = try await push(.init(archive: archive, providerSecrets: [], tavilyAPIKey: ""), to: fixture)
        _ = fixture.server.takeRequests()
        let reads = WebDAVValidationCounter()
        do {
            _ = try await FugueV2WebDAVSyncEngine.fetchManifest(
                serverURL: fixture.preferences.webDAVServerURL, remotePath: fixture.preferences.webDAVRemotePath,
                username: fixture.preferences.webDAVUsername, password: "stub", passphrase: fixture.passphrase,
                validateConfiguration: { try reads.check() }, session: fixture.session
            )
            XCTFail("A revoked configuration must stop before reading the manifest")
        } catch is CancellationError { }
        let readRequests = fixture.server.takeRequests()
        XCTAssertTrue(readRequests.contains("GET " + FugueV2Constants.kdfFileName))
        XCTAssertFalse(readRequests.contains("GET " + FugueV2Constants.manifestEncryptedFileName))

        let collections = WebDAVValidationCounter()
        do {
            _ = try await WebDAVSyncService.uploadRawData(
                Data("fixture".utf8), contentType: "application/octet-stream", serverURL: fixture.preferences.webDAVServerURL,
                remotePath: "new/deep/path/object", username: fixture.preferences.webDAVUsername, password: "stub",
                validateConfiguration: { try collections.check() }, session: fixture.session
            )
            XCTFail("A revoked configuration must stop before the next directory request")
        } catch is CancellationError { }
        let uploadRequests = fixture.server.takeRequests()
        XCTAssertEqual(uploadRequests.filter { $0.hasPrefix("MKCOL ") }.count, 1)
        XCTAssertFalse(uploadRequests.contains { $0.hasPrefix("PUT ") })
    }

    func testFirstForcedOverwriteRecoversAfterACommittedReplyIsLost() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let channel = WebDAVSyncChannel(defaults: fixture.defaults)
        let prefs = fixture.preferences
        fixture.server.loseNextManifestPutReply()
        do {
            try await channel.forceOverwriteRemote(serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath,
                username: prefs.webDAVUsername, password: "stub", passphrase: fixture.passphrase,
                context: fixture.database.mainContext, preferences: prefs, session: fixture.session)
            XCTFail("Expected the reply to be lost")
        } catch { }
        XCTAssertNotNil(fixture.server.snapshot()[FugueV2Constants.manifestEncryptedFileName])
        _ = try await channel.forceDownloadAndMerge(serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath,
            username: prefs.webDAVUsername, password: "stub", passphrase: fixture.passphrase,
            context: fixture.database.mainContext, preferences: prefs, session: fixture.session)
        XCTAssertNotNil(try channel.trustedSnapshotCode(serverURL: prefs.webDAVServerURL, remotePath: prefs.webDAVRemotePath,
                                                        username: prefs.webDAVUsername))
    }

    func testRevisionCollectionWaitsFromObservedRetirementAndKeepsRecentBackups() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let history = try await seedRevisionHistory(fixture)

        // The oldest body's file and the publishing device's timestamp are both older than
        // the grace period. The server's later observation of its retirement is authoritative.
        fixture.server.setServerDate(history.observedAt.addingTimeInterval(WebDAVRevisionRetention.minimumRetirementAge - 1))
        let unchanged = try await push(history.latestPayload, to: fixture)
        XCTAssertFalse(unchanged.stats.uploadedHotState)
        XCTAssertFalse(unchanged.stats.uploadedColdArchive)
        XCTAssertTrue(fixture.server.recordedDeletes().isEmpty)

        fixture.server.setServerDate(history.eligibleAt)
        fixture.server.interruptNextDelete(.loseSuccessfulReply)
        _ = try await push(history.latestPayload, to: fixture)
        let firstCleanup = fixture.server.recordedDeletes()
        XCTAssertEqual(firstCleanup.map(\.status), [204])
        XCTAssertNil(fixture.server.snapshot()[try XCTUnwrap(firstCleanup.first?.fileName)])

        // The published journal survived the lost response. The next client claims no new
        // authority over the missing resource and can collect the other eligible revision.
        _ = try await push(history.latestPayload, to: fixture)
        let after = fixture.server.snapshot()
        XCTAssertEqual(Set(fixture.server.recordedDeletes().map(\.fileName)), Set(history.firstFiles))
        XCTAssertTrue(fixture.server.recordedDeletes().allSatisfy { $0.status == 204 })
        XCTAssertTrue(history.firstFiles.allSatisfy { after[$0] == nil })
        XCTAssertTrue(history.recentFiles.allSatisfy { after[$0] != nil })
        for (name, data) in history.protectedFiles { XCTAssertEqual(after[name], data, name) }

        _ = try await push(history.latestPayload, to: fixture)
        XCTAssertEqual(fixture.server.recordedDeletes().count, history.firstFiles.count)
        let pulled = try await pull(from: fixture)
        XCTAssertEqual(pulled.manifest.hotRevisionDigest, unchanged.manifest.hotRevisionDigest)
        XCTAssertEqual(pulled.manifest.coldRevisionDigest, unchanged.manifest.coldRevisionDigest)
        XCTAssertEqual(Set(pulled.payload.archive.conversations.map(\.title)), ["Hot 3", "Cold 3"])
    }

    func testFailedPublicationAndConcurrentManifestReplacementNeverDelete() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let history = try await seedRevisionHistory(fixture)
        fixture.server.setServerDate(history.eligibleAt)

        let beforeConflict = fixture.server.snapshot()
        fixture.server.rejectNextManifestPut()
        do {
            _ = try await push(history.latestPayload, to: fixture)
            XCTFail("Expected the manifest precondition to fail")
        } catch let error as WebDAVSyncError {
            XCTAssertEqual(error, .preconditionFailed)
        }
        XCTAssertEqual(fixture.server.snapshot(), beforeConflict)
        XCTAssertTrue(fixture.server.recordedDeletes().isEmpty)

        fixture.server.deferNextManifestPut()
        do {
            _ = try await push(history.latestPayload, to: fixture)
            XCTFail("Expected the queued write to remain unconfirmed")
        } catch let error as CloudSyncError {
            XCTAssertEqual(error, .unverifiedPublication)
        }
        XCTAssertEqual(fixture.server.snapshot(), beforeConflict)
        XCTAssertTrue(fixture.server.recordedDeletes().isEmpty)

        // Replace the pointer after the sweep's final HEAD, before the server evaluates DELETE.
        fixture.server.interruptNextDelete(.replaceManifest(history.firstManifestBytes))
        _ = try await push(history.latestPayload, to: fixture)
        XCTAssertEqual(fixture.server.recordedDeletes().map(\.status), [412])
        XCTAssertTrue(history.firstFiles.allSatisfy { fixture.server.snapshot()[$0] != nil })
        let rolledBack = try await pull(from: fixture)
        XCTAssertEqual(Set(rolledBack.payload.archive.conversations.map(\.title)), ["Hot 0", "Cold 0"])
    }

    func testRevisionReplacementAndUnsupportedDeletionLeaveSyncUsable() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let history = try await seedRevisionHistory(fixture)
        fixture.server.setServerDate(nil)
        _ = try await push(history.latestPayload, to: fixture)
        XCTAssertTrue(fixture.server.recordedDeletes().isEmpty)

        fixture.server.setServerDate(history.eligibleAt)
        fixture.server.setIgnoresTaggedCondition(true)
        _ = try await push(history.latestPayload, to: fixture)
        XCTAssertTrue(fixture.server.recordedDeletes().isEmpty)
        fixture.server.setIgnoresTaggedCondition(false)

        fixture.server.interruptNextDelete(.response(405))
        let published = try await push(history.latestPayload, to: fixture)
        XCTAssertTrue(published.stats.uploadedManifest)
        XCTAssertEqual(fixture.server.recordedDeletes().map(\.status), [405])
        let afterRejection = try await pull(from: fixture)
        XCTAssertEqual(afterRejection.manifest, published.manifest)

        // Replacing the bytes at a recorded path must invalidate the file's conditional DELETE.
        let privateBackup = Data("user replacement backup".utf8)
        fixture.server.interruptNextDelete(.replaceRevision(privateBackup))
        _ = try await push(history.latestPayload, to: fixture)
        let protectedName = try XCTUnwrap(fixture.server.recordedDeletes().last?.fileName)
        XCTAssertEqual(fixture.server.recordedDeletes().map(\.status), [405, 412])
        XCTAssertEqual(fixture.server.snapshot()[protectedName], privateBackup)

        _ = try await push(history.latestPayload, to: fixture)
        XCTAssertEqual(fixture.server.snapshot()[protectedName], privateBackup)
        XCTAssertEqual(fixture.server.recordedDeletes().map(\.status), [405, 412, 204])
        XCTAssertFalse(fixture.server.recordedDeletes().contains { $0.fileName == protectedName && $0.status == 204 })
    }

    func testStaleReaderRestartsAndOfflineWriterCannotRepublishDeletedRevision() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let history = try await seedRevisionHistory(fixture)
        fixture.server.setServerDate(history.eligibleAt)
        _ = try await push(history.latestPayload, to: fixture)
        XCTAssertTrue(history.firstFiles.allSatisfy { fixture.server.snapshot()[$0] == nil })

        fixture.server.serveManifestOnce(history.firstManifestBytes)
        let current = try await pull(from: fixture)
        XCTAssertEqual(Set(current.payload.archive.conversations.map(\.title)), ["Hot 3", "Cold 3"])

        let beforeStalePut = fixture.server.snapshot()
        do {
            _ = try await push(history.firstPayload, to: fixture, expected: history.firstMetadata)
            XCTFail("Expected an offline writer's old ETag to fail")
        } catch let error as WebDAVSyncError {
            XCTAssertEqual(error, .preconditionFailed)
        }
        XCTAssertEqual(fixture.server.snapshot(), beforeStalePut)

        // Republishing the same content after reconciliation still allocates fresh bodies.
        let reconciled = try await push(history.firstPayload, to: fixture)
        XCTAssertTrue(Set(revisionFiles(reconciled.manifest)).isDisjoint(with: history.firstFiles))
        XCTAssertTrue(history.firstFiles.allSatisfy { fixture.server.snapshot()[$0] == nil })
        let restored = try await pull(from: fixture)
        XCTAssertEqual(Set(restored.payload.archive.conversations.map(\.title)), ["Hot 0", "Cold 0"])

        // A missing body in the still-current manifest must remain an error.
        var damaged = fixture.server.snapshot()
        damaged.removeValue(forKey: WebDAVRevisionKind.hot.fileName(digest: reconciled.manifest.hotRevisionDigest))
        fixture.server.setFiles(damaged)
        do {
            _ = try await pull(from: fixture)
            XCTFail("A missing active file must not be accepted")
        } catch let error as WebDAVSyncError {
            XCTAssertEqual(error, .remoteNotFound)
        }
    }

    func testOlderV3ClientCanReadAndPublishWithoutHavingItsFilesCollected() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let history = try await seedRevisionHistory(fixture)
        fixture.server.setServerDate(history.eligibleAt)

        // Decode the upgraded snapshot using the original v3 manifest and body shapes.
        struct LegacyHotBody: Decodable { let hotConversations: [ConversationBackup] }
        let files = fixture.server.snapshot()
        let key = try remoteKey(in: files, passphrase: fixture.passphrase)
        let encryptedManifest = try XCTUnwrap(files[FugueV2Constants.manifestEncryptedFileName])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacyManifest = try decoder.decode(FugueV2Manifest.self, from: FugueV2Crypto.openRemoteManifest(encryptedManifest, using: key))
        let hotName = WebDAVRevisionKind.hot.fileName(digest: legacyManifest.hotRevisionDigest)
        let hot = try FugueV2Crypto.openAndDecompress(XCTUnwrap(files[hotName]), using: key, aadContext: "hot-state")
        XCTAssertEqual(try decoder.decode(LegacyHotBody.self, from: hot).hotConversations.map(\.title), ["Hot 3"])

        var oldWriterFiles = files
        let oldWriterManifest = try writeLegacyRevision(history.firstPayload, files: &oldWriterFiles, key: key)
        fixture.server.setFiles(oldWriterFiles)
        let oldWriterPayload = try await pull(from: fixture)
        XCTAssertEqual(Set(oldWriterPayload.payload.archive.conversations.map(\.title)), ["Hot 0", "Cold 0"])

        _ = try await push(history.latestPayload, to: fixture)
        XCTAssertTrue(fixture.server.recordedDeletes().isEmpty)
        for name in revisionFiles(oldWriterManifest) { XCTAssertEqual(fixture.server.snapshot()[name], oldWriterFiles[name]) }
        let newer = try await pull(from: fixture)
        XCTAssertEqual(Set(newer.payload.archive.conversations.map(\.title)), ["Hot 3", "Cold 3"])
    }

    func testChangedLiveBodyAndCopiedDirectoryCannotAuthorizeRetirement() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let history = try await seedRevisionHistory(fixture)
        fixture.server.setServerDate(history.eligibleAt)
        let previous = try await pull(from: fixture)
        let cold = WebDAVRevisionKind.cold.fileName(digest: try XCTUnwrap(previous.manifest.coldRevisionDigest))
        var changed = fixture.server.snapshot()
        let original = try XCTUnwrap(changed[cold])
        changed[cold] = Data("replaced live archive".utf8)
        fixture.server.setFiles(changed)
        do {
            _ = try await push(history.latestPayload, to: fixture)
            XCTFail("A changed archive cannot be reused")
        } catch let error as CloudSyncError {
            XCTAssertEqual(error, .unverifiedPublication)
        }
        XCTAssertTrue(fixture.server.recordedDeletes().isEmpty)

        // The same bytes in a copy of the directory belong to a different WebDAV namespace.
        var copy = fixture.server.snapshot()
        copy[cold] = original
        fixture.server.setFiles(copy)
        fixture.preferences.webDAVRemotePath = "Copies/Recovered/v2"
        _ = try await push(history.latestPayload, to: fixture)
        XCTAssertTrue(fixture.server.recordedDeletes().isEmpty)
        XCTAssertTrue(history.firstFiles.allSatisfy { fixture.server.snapshot()[$0] == copy[$0] })
        let restored = try await pull(from: fixture)
        XCTAssertEqual(Set(restored.payload.archive.conversations.map(\.title)), ["Hot 3", "Cold 3"])
    }

    func testPublishedAttachmentLibraryLargerThanStateLimitRestoresToAFreshDevice() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let source = BackupBlobStaging()
        let destination = BackupBlobStaging()
        let origin = try database()
        let chat = Conversation(title: "Large attachment library")
        origin.mainContext.insert(chat)

        let bytesPerFile = 8 * 1024 * 1024
        let fileCount = FugueV2Constants.maximumArchiveBytes / bytesPerFile + 1
        let marker = Data(UUID().uuidString.utf8)
        var digests: [String] = []
        var insertedFiles: [URL] = []
        defer { for file in insertedFiles { try? FileManager.default.removeItem(at: file) } }
        for index in 0..<fileCount {
            var bytes = Data(repeating: UInt8(index), count: bytesPerFile)
            bytes.replaceSubrange(0..<marker.count, with: marker)
            let digest = try source.store.storeData(bytes)
            let file = try CASBlobStore.shared.fileURL(forDigest: digest)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            if !FileManager.default.fileExists(atPath: file.path) { insertedFiles.append(file) }
            digests.append(digest)
            let attachment = MessageAttachment(kind: .document, fileName: "Sample \(index)",
                                               mimeType: "application/octet-stream", byteSize: bytes.count, blobDigest: digest)
            let message = ChatMessage(role: .user, content: "Attachment \(index)", attachments: [attachment], sortIndex: index)
            origin.mainContext.insert(message)
            message.conversation = chat
        }
        try origin.mainContext.save()
        let payload = try await BackupService.makeV2Payload(context: origin.mainContext,
            knowledgeStore: PresetKnowledgeStore(fileURL: nil), includeSecrets: false, casStore: source.store)
        let publication = try await push(payload, to: fixture, casStore: source.store)
        XCTAssertEqual(publication.stats.uploadedBlobCount, fileCount)

        let fresh = try await pull(from: fixture, casStore: destination.store)
        XCTAssertEqual(fresh.downloadedBlobCount, fileCount)
        XCTAssertEqual(fresh.payload.archive.conversations.first?.messages.flatMap(\.attachments).compactMap(\.blobDigest), digests)
        let restored = try database()
        let summary = try EncryptedBackupService.applyDecryptedPayload(fresh.payload, to: restored.mainContext,
            knowledgeStore: PresetKnowledgeStore(fileURL: nil), staging: destination)
        XCTAssertEqual(summary.conversations, 1)
        let restoredChat = try XCTUnwrap(restored.mainContext.fetch(FetchDescriptor<Conversation>()).first)
        XCTAssertEqual(restoredChat.sortedMessages.flatMap(\.attachments).compactMap(\.blobDigest), digests)
        for digest in digests { XCTAssertTrue(try CASBlobStore.shared.retainVerifiedBlob(digest: digest)) }
        let repeated = try await pull(from: fixture, casStore: destination.store)
        XCTAssertEqual(repeated.downloadedBlobCount, 0)
    }

    func testTextEditWith64UnchangedChapterBlobsChecksTheDirectoryOnce() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let temporary = BackupBlobStaging()
        let cas = temporary.store
        let chapters = (1...64).map { BookChapter(title: "Chapter \($0)", text: "Saved passage \($0)" + String(repeating: " example", count: 1024)) }
        let prepared = try PreparedBook(BookManuscript(title: "Book", chapters: chapters), casStore: cas)
        let book = BookVolume.Snapshot(id: prepared.id, title: prepared.title, chapterManifest: prepared.chapterManifest,
                                       importedAt: Date(), manuscriptID: prepared.id)
        let chat = Conversation(title: "First title")
        var archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: Date(), appVersion: "",
                                    providers: [], presets: [], conversations: [BackupService.snapshot(chat)], books: [book])
        func publish() async throws -> PushResult {
            let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
            return try await push(payload, to: fixture, casStore: cas)
        }
        let first = try await publish()
        XCTAssertEqual(first.stats.uploadedBlobCount, chapters.count)
        let initial = fixture.server.takeRequests()
        print("WebDAV fixture: first upload \(initial.count) requests, \(initial.filter { $0.hasPrefix("MKCOL ") }.count) MKCOL")
        fixture.server.measureBlobReadOverlap(true)
        defer { fixture.server.measureBlobReadOverlap(false) }
        archive.conversations[0].title = "Changed title"
        let meter = WebDAVTransferMeter()
        let second = try await WebDAVTransferMeter.$current.withValue(meter) { try await publish() }
        XCTAssertGreaterThan(meter.totals.received, 0)
        let overlappingReads = fixture.server.peakBlobReads
        fixture.server.measureBlobReadOverlap(false)
        let requests = fixture.server.takeRequests()
        print("WebDAV fixture: text edit \(requests.count) requests, \(requests.filter { $0.hasPrefix("HEAD blobs/") }.count) blob HEAD")
        XCTAssertEqual(second.stats.uploadedBlobCount, 0)
        XCTAssertEqual(second.stats.skippedBlobCount, chapters.count)
        XCTAssertTrue(second.stats.uploadedHotState)
        XCTAssertTrue(second.stats.uploadedManifest)
        XCTAssertEqual(initial.filter { $0.hasPrefix("MKCOL ") }.count, 3)
        XCTAssertEqual(requests.filter { $0.hasPrefix("PROPFIND ") }.count, 1)
        XCTAssertFalse(requests.contains { $0.hasPrefix("HEAD blobs/") || $0.hasPrefix("MKCOL ") })
        XCTAssertEqual(requests.filter { $0.hasPrefix("GET blobs/") }.count, chapters.count)
        XCTAssertGreaterThan(overlappingReads, 1)
        XCTAssertLessThanOrEqual(overlappingReads, 4)

        fixture.server.configureListing(weakTags: true)
        fixture.server.measureBlobReadOverlap(true)
        let fallbackMeter = WebDAVTransferMeter()
        _ = try await WebDAVTransferMeter.$current.withValue(fallbackMeter) { try await publish() }
        let weakChecks = fixture.server.takeRequests()
        XCTAssertEqual(weakChecks.filter { $0.hasPrefix("GET blobs/") }.count, chapters.count)
        XCTAssertGreaterThan(fixture.server.peakBlobReads, 1)
        XCTAssertLessThanOrEqual(fixture.server.peakBlobReads, 4)
        fixture.server.measureBlobReadOverlap(false)
        XCTAssertGreaterThan(fallbackMeter.totals.received, 0)
        print("WebDAV title edit: strong ETags \(meter.totals.received) bytes received; full read \(fallbackMeter.totals.received) bytes")

        // A partial directory listing is not proof of absence. Verify omissions and repair only a real gap.
        var files = fixture.server.snapshot()
        let keys = files.keys.filter { $0.hasPrefix("blobs/") }.sorted()
        XCTAssertEqual(keys.count, chapters.count)
        files.removeValue(forKey: keys[0])
        fixture.server.setFiles(files)
        fixture.server.configureListing(omitting: [keys[1]])
        let repaired = try await publish()
        let checks = fixture.server.takeRequests()
        XCTAssertEqual(Set(checks.filter { $0.hasPrefix("HEAD blobs/") }), Set(keys.prefix(2).map { "HEAD " + $0 }))
        XCTAssertEqual(checks.filter { $0.hasPrefix("PUT blobs/") }, ["PUT " + keys[0]])
        XCTAssertEqual(repaired.stats.uploadedBlobCount, 1)

        let destination = BackupBlobStaging()
        let restored = try await pull(from: fixture, casStore: destination.store)
        XCTAssertEqual(restored.downloadedBlobCount, chapters.count)
        XCTAssertTrue(try XCTUnwrap(restored.payload.archive.books?.first).chapters.isEmpty)
        XCTAssertEqual(restored.payload.archive.books?.first?.resolvedChapters(from: destination.store), chapters)
        XCTAssertEqual(restored.payload.archive.conversations.first?.title, "Changed title")
        _ = fixture.server.takeRequests()

        for status in [403, 405] {
            fixture.server.configureListing(status: status)
            let fallback = try await publish()
            let checks = fixture.server.takeRequests()
            XCTAssertEqual(checks.filter { $0.hasPrefix("HEAD blobs/") }.count, chapters.count)
            XCTAssertEqual(fallback.stats.uploadedBlobCount, 0)
        }
        fixture.server.configureListing()
        var damaged = fixture.server.snapshot()
        fixture.server.forgeListingTag(for: keys[1], original: try XCTUnwrap(damaged[keys[1]]))
        damaged[keys[1]] = Data("corrupted".utf8)
        fixture.server.setFiles(damaged)
        do {
            _ = try await publish()
            XCTFail("A changed blob must pass content verification before publication")
        } catch CloudSyncError.unverifiedPublication {}
        XCTAssertFalse(fixture.server.takeRequests().contains("PUT manifest.enc"))
    }

    func testIncrementalPushUsesExactCheckpointAndReadsRepairsBeforeManifest() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let staging = BackupBlobStaging()
        let chapters = (1...8).map { BookChapter(title: "Chapter \($0)", text: String(repeating: "text \($0) ", count: 256)) }
        let book = try PreparedBook(BookManuscript(title: "Sample", chapters: chapters), casStore: staging.store)
        let hot = Conversation(title: "Current")
        let cold = Conversation(title: "Older")
        cold.updatedAt = Date().addingTimeInterval(-90 * 86_400)
        var archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now, appVersion: "",
                                    providers: [], presets: [], conversations: [BackupService.snapshot(hot), BackupService.snapshot(cold)],
                                    books: [.init(id: book.id, title: book.title, chapterManifest: book.chapterManifest,
                                                  importedAt: .now, manuscriptID: book.id)])
        func publish(checkpoint: UUID?) async throws -> PushResult {
            let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
            return try await push(payload, to: fixture, casStore: staging.store, checkpoint: checkpoint, verification: .incremental)
        }

        let first = try await publish(checkpoint: nil)
        let initial = fixture.server.takeRequests()
        let coldPath = try "cold-" + XCTUnwrap(first.manifest.coldRevisionDigest) + ".enc"
        XCTAssertEqual(initial.filter { $0.hasPrefix("GET blobs/") }.count, chapters.count)
        XCTAssertTrue(initial.contains("GET " + coldPath))

        archive.conversations[0].title = "Edited title"
        let meter = WebDAVTransferMeter()
        let second = try await WebDAVTransferMeter.$current.withValue(meter) { try await publish(checkpoint: first.checkpoint) }
        let incremental = fixture.server.takeRequests()
        XCTAssertEqual(incremental.filter { $0.hasPrefix("PROPFIND ") }.count, 1)
        XCTAssertFalse(incremental.contains { $0.hasPrefix("GET blobs/") || $0 == "GET " + coldPath })
        XCTAssertTrue(incremental.contains("HEAD " + coldPath))
        XCTAssertTrue(incremental.contains("GET hot-" + second.manifest.hotRevisionDigest + ".enc"))
        XCTAssertEqual(incremental.filter { $0 == "GET manifest.enc" }.count, 2)
        XCTAssertEqual(incremental.filter { $0 == "GET kdf.json" }.count, 2)
        XCTAssertFalse(incremental.contains { $0.hasPrefix("DELETE ") })

        // An ancestor is authenticated but is not an exact local checkpoint for reuse.
        let strictMeter = WebDAVTransferMeter()
        let fallback = try await WebDAVTransferMeter.$current.withValue(strictMeter) { try await publish(checkpoint: first.checkpoint) }
        let strict = fixture.server.takeRequests()
        XCTAssertEqual(strict.filter { $0.hasPrefix("GET blobs/") }.count, chapters.count)
        XCTAssertTrue(strict.contains("GET " + coldPath))
        XCTAssertLessThan(meter.totals.received, strictMeter.totals.received)
        print("WebDAV incremental title edit: \(meter.totals.received) bytes received, strict fallback: \(strictMeter.totals.received)")

        var files = fixture.server.snapshot()
        let missing = try XCTUnwrap(files.keys.sorted().first { $0.hasPrefix("blobs/") })
        files.removeValue(forKey: missing)
        files.removeValue(forKey: coldPath)
        fixture.server.setFiles(files)
        let repaired = try await publish(checkpoint: fallback.checkpoint)
        let repairs = fixture.server.takeRequests()
        XCTAssertEqual(repairs.filter { $0.hasPrefix("GET blobs/") }, ["GET " + missing])
        for path in [missing, coldPath] {
            let write = try XCTUnwrap(repairs.firstIndex(of: "PUT " + path))
            let read = try XCTUnwrap(repairs.firstIndex(of: "GET " + path))
            let publish = try XCTUnwrap(repairs.firstIndex(of: "PUT manifest.enc"))
            XCTAssertLessThan(write, read)
            XCTAssertLessThan(read, publish)
        }

        fixture.server.configureListing(weakTags: true)
        fixture.server.omitHeadETag(for: coldPath)
        _ = try await publish(checkpoint: repaired.checkpoint)
        let downgraded = fixture.server.takeRequests()
        XCTAssertEqual(downgraded.filter { $0.hasPrefix("GET blobs/") }.count, chapters.count)
        XCTAssertTrue(downgraded.contains("GET " + coldPath))
    }

    func testManualIncrementalSyncDoesNotChangeTheNextSmartSyncVerification() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let context = fixture.database.mainContext
        let hot = Conversation(title: "Current title")
        let cold = Conversation(title: "Cold title")
        cold.updatedAt = Date().addingTimeInterval(-90 * 86_400)
        context.insert(hot)
        context.insert(cold)
        try context.save()
        let channel = WebDAVSyncChannel(defaults: fixture.defaults)

        await channel.syncIfNeeded(trigger: .manualSmart, context: context, preferences: fixture.preferences,
                                   credentials: ("stub", fixture.passphrase), session: fixture.session, pushVerification: .incremental)
        XCTAssertNil(channel.lastSyncError)
        let coldPath = try XCTUnwrap(fixture.server.snapshot().keys.first { $0.hasPrefix("cold-") })
        XCTAssertTrue(fixture.server.takeRequests().contains("GET " + coldPath))

        hot.title = "Edited once"
        try context.save()
        channel.markLocalDataChanged()
        await channel.syncIfNeeded(trigger: .manualSmart, context: context, preferences: fixture.preferences,
                                   credentials: ("stub", fixture.passphrase), session: fixture.session, pushVerification: .incremental)
        XCTAssertNil(channel.lastSyncError)
        let incremental = fixture.server.takeRequests()
        XCTAssertTrue(incremental.contains("HEAD " + coldPath))
        XCTAssertFalse(incremental.contains("GET " + coldPath))

        await channel.syncIfNeeded(trigger: .manualSmart, context: context, preferences: fixture.preferences,
                                   credentials: ("stub", fixture.passphrase), session: fixture.session)
        XCTAssertNil(channel.lastSyncError)
        XCTAssertTrue(fixture.server.takeRequests().contains("GET " + coldPath))
    }

    func testDirectoryListingOnlyConfirmsDirectFilesWithSuccessfulResourceType() throws {
        let directory = try XCTUnwrap(URL(string: "https://fixture.test/dav/Fugue/v2/blobs/"))
        func propstat(_ property: String, _ status: Int = 200) -> String {
            "<propstat><prop>\(property)</prop><status>HTTP/1.1 \(status)</status></propstat>"
        }
        let file = propstat("<resourcetype/>")
        func entry(_ href: String, _ properties: String) -> String {
            "<response><href>\(href)</href>\(properties)</response>"
        }
        let entries = [
            entry("/dav/Fugue/v2/blobs/a.enc", file),
            entry("https://fixture.test/dav/Fugue/v2/blobs/b.enc", file),
            entry("https://elsewhere.test/dav/Fugue/v2/blobs/c.enc", file),
            entry("/dav/other/d.enc", file),
            entry("sub/e.enc", file),
            entry("f.enc", propstat("<resourcetype><collection/></resourcetype>")),
            entry("g.enc", propstat("<resourcetype/>", 404) + propstat("<displayname>g.enc</displayname>")),
            entry("h.enc", propstat("<resourcetype xmlns=\"urn:example\"/>")),
            "<response>\(file)</response>"
        ]
        let wanted = Set(["a.enc", "b.enc", "c.enc", "d.enc", "e.enc", "f.enc", "g.enc", "h.enc"])
        let openListing = "<multistatus xmlns=\"DAV:\">" + entries.joined()
        func read(_ xml: String) -> Set<String> {
            Set(WebDAVBlobListing.files(in: Data(xml.utf8), directory: directory, wanted: wanted).keys)
        }
        XCTAssertEqual(read(openListing + "</multistatus>"), ["a.enc", "b.enc"])
        XCTAssertTrue(read(openListing).isEmpty)
    }

    func testInterruptedDirectoryWriteKeepsPublishedManifestAndCanRetry() async throws {
        let fixture = try syncFixture()
        defer { fixture.session.invalidateAndCancel() }
        let archive = try BackupService.makeArchive(context: fixture.database.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        var payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        _ = try await push(payload, to: fixture)
        let manifestName = FugueV2Constants.manifestEncryptedFileName
        let previous = try XCTUnwrap(fixture.server.snapshot()[manifestName])
        payload.archive.appVersion += "-changed"
        fixture.server.rejectNextManifestPut(status: 409)
        do {
            _ = try await push(payload, to: fixture)
            XCTFail("Expected the interrupted publish to fail")
        } catch let error as WebDAVSyncError {
            XCTAssertEqual(error, .httpError(409))
        }
        XCTAssertEqual(fixture.server.snapshot()[manifestName], previous)
        _ = try await push(payload, to: fixture)
        let restored = try await pull(from: fixture)
        XCTAssertEqual(restored.payload.archive.appVersion, payload.archive.appVersion)
    }

    private typealias SyncFixture = (defaults: UserDefaults, preferences: AppPreferences, database: ModelContainer,
                                     session: URLSession, server: WebDAVMergeFixtureServer, passphrase: String)

    private typealias PushResult = (metadata: WebDAVRemoteMetadata, manifest: FugueV2Manifest, stats: FugueV2SyncPushStats, checkpoint: UUID)

    private struct RevisionHistory {
        let firstPayload: EncryptedBackupService.FullPayload
        let latestPayload: EncryptedBackupService.FullPayload
        let firstMetadata: WebDAVRemoteMetadata
        let firstManifestBytes: Data
        let firstFiles: [String]
        let recentFiles: [String]
        let protectedFiles: [String: Data]
        let observedAt: Date

        var eligibleAt: Date { observedAt.addingTimeInterval(WebDAVRevisionRetention.minimumRetirementAge) }
    }

    private func seedRevisionHistory(_ fixture: SyncFixture) async throws -> RevisionHistory {
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        fixture.server.setServerDate(start)
        let database = try database()
        let hot = Conversation(title: "Hot 0")
        let cold = Conversation(title: "Cold 0")
        cold.updatedAt = Date().addingTimeInterval(-90 * 86_400)
        database.mainContext.insert(hot)
        database.mainContext.insert(cold)
        try database.mainContext.save()
        let archive = try BackupService.makeArchive(context: database.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
        var payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        payload.archive.exportedAt = start.addingTimeInterval(-100 * 86_400)

        // Start with untracked v3 history plus files that are never eligible for revision recovery.
        var files = try FugueV2TestServerHelpers.makeV2Files(payload: payload, passphrase: fixture.passphrase)
        let key = try remoteKey(in: files, passphrase: fixture.passphrase)
        _ = try writeLegacyRevision(payload, files: &files, key: key)
        files["fugue-sync.enc.json"] = Data("original single-file backup".utf8)
        files["personal.fuguebackup"] = Data("manual backup".utf8)
        files["hot-\(String(repeating: "a", count: 64)).enc"] = Data("untracked revision".utf8)
        files["blobs/\(String(repeating: "b", count: 64)).enc"] = Data("untracked attachment".utf8)
        let protected = files.filter { $0.key != FugueV2Constants.manifestEncryptedFileName }
        fixture.server.setFiles(files)

        // The first changed publish switches from an untracked v3 snapshot to tracked bodies.
        payload.archive.appVersion += "-fixture"
        let coldIndex = try XCTUnwrap(payload.archive.conversations.firstIndex { $0.id == cold.id })
        payload.archive.conversations[coldIndex].systemPrompt = "First tracked cold archive"
        let firstPayload = payload
        let first = try await push(payload, to: fixture)
        let originalManifest = try XCTUnwrap(fixture.server.snapshot()[FugueV2Constants.manifestEncryptedFileName])
        var recent: [String] = []
        for generation in 1...3 {
            fixture.server.setServerDate(start.addingTimeInterval(TimeInterval(generation * 86_400)))
            for index in payload.archive.conversations.indices {
                let title = payload.archive.conversations[index].id == hot.id ? "Hot" : "Cold"
                payload.archive.conversations[index].title = "\(title) \(generation)"
            }
            let latest = try await push(payload, to: fixture)
            recent += revisionFiles(latest.manifest)
        }
        XCTAssertTrue(fixture.server.recordedDeletes().isEmpty)
        return .init(firstPayload: firstPayload, latestPayload: payload, firstMetadata: first.metadata,
                     firstManifestBytes: originalManifest, firstFiles: revisionFiles(first.manifest), recentFiles: recent,
                     protectedFiles: protected, observedAt: start.addingTimeInterval(2 * 86_400))
    }

    private func revisionFiles(_ manifest: FugueV2Manifest) -> [String] {
        WebDAVRevisionKind.allCases.compactMap { kind in kind.digest(in: manifest).map { kind.fileName(digest: $0) } }
    }

    private func remoteKey(in files: [String: Data], passphrase: String) throws -> SymmetricKey {
        let bytes = try XCTUnwrap(files[FugueV2Constants.kdfFileName])
        let kdf = try JSONDecoder().decode(FugueV2KDFDocument.self, from: bytes)
        let salt = try XCTUnwrap(Data(base64Encoded: kdf.saltBase64))
        return try FugueV2Crypto.deriveKey(password: passphrase, salt: salt, iterations: kdf.iterations)
    }

    private func writeLegacyRevision(_ payload: EncryptedBackupService.FullPayload, files: inout [String: Data],
                                     key: SymmetricKey) throws -> FugueV2Manifest {
        let partitioned = try FugueV2Packager.partitionPayload(payload, isEncrypted: true)
        var manifest = partitioned.manifest
        manifest.usesRevisionPaths = true
        manifest.formatVersion = FugueV2Constants.revisionedFormatVersion
        manifest.usesKeyedBlobNames = true
        files[WebDAVRevisionKind.hot.fileName(digest: manifest.hotRevisionDigest)] = try FugueV2Crypto.compressAndSeal(
            partitioned.hotData, using: key, aadContext: "hot-state"
        )
        if let digest = manifest.coldRevisionDigest, let coldData = partitioned.coldData {
            files[WebDAVRevisionKind.cold.fileName(digest: digest)] = try FugueV2Crypto.compressAndSeal(
                coldData, using: key, aadContext: "cold-archive"
            )
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        files[FugueV2Constants.manifestEncryptedFileName] = try FugueV2Crypto.compressAndSeal(
            encoder.encode(manifest), using: key, aadContext: "revisioned-manifest"
        )
        return manifest
    }

    private func push(_ payload: EncryptedBackupService.FullPayload, to fixture: SyncFixture,
                      expected: WebDAVRemoteMetadata? = nil, casStore: CASBlobStore = .shared,
                      checkpoint: UUID? = nil, verification: CloudSyncPushVerification = .strict) async throws -> PushResult {
        let preferences = fixture.preferences
        let root = FugueV2WebDAVSyncEngine.v2DirectoryPath(from: preferences.webDAVRemotePath)
        let metadata: WebDAVRemoteMetadata
        if let expected { metadata = expected } else {
            metadata = try await WebDAVSyncService.fetchRemoteMetadata(
                serverURL: preferences.webDAVServerURL, remotePath: "\(root)/manifest.enc", username: preferences.webDAVUsername,
                password: "stub", session: fixture.session
            )
        }
        return try await FugueV2WebDAVSyncEngine.push(
            fullPayload: payload, serverURL: preferences.webDAVServerURL, remotePath: preferences.webDAVRemotePath,
            username: preferences.webDAVUsername, password: "stub", passphrase: fixture.passphrase,
            expectedManifestMeta: metadata, casStore: casStore, localCheckpoint: checkpoint, session: fixture.session,
            pushVerification: verification
        )
    }

    private func pull(from fixture: SyncFixture, casStore: CASBlobStore = .shared) async throws -> FugueV2SyncPullResult {
        let preferences = fixture.preferences
        return try await FugueV2WebDAVSyncEngine.pull(
            serverURL: preferences.webDAVServerURL, remotePath: preferences.webDAVRemotePath, username: preferences.webDAVUsername,
            password: "stub", passphrase: fixture.passphrase, casStore: casStore, session: fixture.session
        )
    }

    private func syncFixture() throws -> SyncFixture {
        let id = UUID().uuidString.lowercased()
        let host = "\(id).dav.example.test"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        addTeardownBlock {
            WebDAVMergeFixtureProtocol.register(nil, host: host)
            UserDefaults(suiteName: id)?.removePersistentDomain(forName: id)
        }
        let preferences = AppPreferences(defaults: defaults)
        preferences.webDAVServerURL = "https://\(host)/dav/"
        preferences.webDAVUsername = "fixture"
        preferences.webDAVRemotePath = "Fugue/fugue-sync.enc.json"
        let proof = SyncInitializationProof(kind: "webdav", scope: try FugueV2WebDAVSyncEngine.snapshotScope(
            serverURL: preferences.webDAVServerURL, remotePath: preferences.webDAVRemotePath, username: preferences.webDAVUsername))
        addTeardownBlock { await MainActor.run { proof.clear() } }
        let server = WebDAVMergeFixtureServer()
        WebDAVMergeFixtureProtocol.register(server, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WebDAVMergeFixtureProtocol.self]
        return (defaults, preferences, try database(at: TestStoreDirectory.make().appendingPathComponent("sync.store")),
                URLSession(configuration: config), server, "fixture-passphrase")
    }

    func testDisjointOfflineEditsMergeWithLegacyArchiveAndAfterRestart() throws {
        let a = try database()
        let b = try database()
        let bindingsA = PresetKnowledgeStore(fileURL: nil)
        let bindingsB = PresetKnowledgeStore(fileURL: nil)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ledgerURL = folder.appendingPathComponent("deletions.json")
        let aLedger = SyncTombstoneStore(fileURL: ledgerURL)
        let bLedger = SyncTombstoneStore(fileURL: nil)
        let preset = AssistantPreset(name: "Assistant", systemPrompt: "baseline")
        let provider = ProviderConfig(name: "Local", protocolType: .openAICompatible, baseURL: "http://localhost",
                                      models: [ModelSpec(id: "fixture")])
        let person = GroupMember(name: "Person", rolePrompt: "baseline", target: provider.makeTarget(for: provider.models[0]))
        let profile = try PersonaLibrary.save(person, in: a.mainContext)
        a.mainContext.insert(preset)
        try a.mainContext.save()
        let seed = try BackupService.makeArchive(context: a.mainContext, knowledgeStore: bindingsA)
        try aLedger.profileBaselines.record(SyncProfileBaseline(archive: seed), scope: "default")
        _ = try BackupService.apply(.full(seed), to: b.mainContext, knowledgeStore: bindingsB, tombstonePolicy: .enforce(bLedger))

        preset.systemPrompt = "A private offline edit"
        let volumeID = UUID()
        try bindingsA.setBindings(volumes: [volumeID], memories: nil, for: preset.id) { try a.mainContext.save() }
        var revisedPerson = try profile.member()
        revisedPerson.rolePrompt = "Role from A"
        _ = try PersonaLibrary.save(revisedPerson, in: a.mainContext)

        let presetB = try XCTUnwrap(b.mainContext.fetch(FetchDescriptor<AssistantPreset>()).first)
        let profileB = try XCTUnwrap(b.mainContext.fetch(FetchDescriptor<PersonaProfile>()).first)
        presetB.name = "Name from B"
        try bindingsB.setBindings(volumes: [], memories: [], for: presetB.id) { try b.mainContext.save() }
        var personB = try profileB.member()
        personB.name = "Person renamed on B"
        _ = try PersonaLibrary.save(personB, in: b.mainContext)
        let remote = try BackupService.makeArchive(context: b.mainContext, knowledgeStore: bindingsB)
        let data = try BackupService.encode(remote)
        let restoredLedger = SyncTombstoneStore(fileURL: ledgerURL)
        let summary = try BackupService.apply(try BackupService.decode(data), to: a.mainContext, knowledgeStore: bindingsA,
                                              tombstonePolicy: .enforce(restoredLedger))
        XCTAssertEqual(preset.name, "Name from B")
        XCTAssertEqual(preset.systemPrompt, "A private offline edit")
        XCTAssertEqual(bindingsA.volumeIDs(for: preset.id), [volumeID])
        XCTAssertEqual(try bindingsA.readableBindings()[PresetKnowledgeStore.memoryKey(preset.id)], [])
        XCTAssertEqual(try profile.member().name, "Person renamed on B")
        XCTAssertEqual(try profile.member().rolePrompt, "Role from A")
        XCTAssertTrue(summary.keptLocalProfileChanges)
        XCTAssertEqual(summary.profileConflictCopies, 0)

        let merged = try BackupService.makeArchive(context: a.mainContext, knowledgeStore: bindingsA)
        _ = try BackupService.apply(.full(merged), to: b.mainContext, knowledgeStore: bindingsB, tombstonePolicy: .enforce(bLedger))
        XCTAssertEqual(presetB.systemPrompt, preset.systemPrompt)
        XCTAssertEqual(bindingsB.volumeIDs(for: presetB.id), [volumeID])
        XCTAssertEqual(try profileB.member(), try profile.member())
    }

    func testConcurrentPresetAndPersonaConflictsRetainRemoteCopiesAndRetryIsIdempotent() throws {
        let db = try database()
        let context = db.mainContext
        let bindings = PresetKnowledgeStore(fileURL: nil)
        let ledger = SyncTombstoneStore(fileURL: nil)
        let preset = AssistantPreset(name: "Preset", systemPrompt: "initial")
        context.insert(preset)
        let provider = ProviderConfig(name: "Local", protocolType: .openAICompatible, baseURL: "http://localhost",
                                      models: [ModelSpec(id: "fixture")])
        let profile = try PersonaLibrary.save(GroupMember(name: "Person", rolePrompt: "initial",
                                                         target: provider.makeTarget(for: provider.models[0])), in: context)
        let seed = try BackupService.makeArchive(context: context, knowledgeStore: bindings)
        try ledger.profileBaselines.record(SyncProfileBaseline(archive: seed), scope: "default")
        preset.systemPrompt = "local"
        var member = try profile.member()
        member.rolePrompt = "local"
        _ = try PersonaLibrary.save(member, in: context)
        var remote = seed
        remote.presets[0].systemPrompt = "remote"
        remote.presets[0].knowledgeVolumeIDs = [UUID()]
        remote.personaProfiles?[0].rolePrompt = "remote"
        let manual = try BackupService.apply(.full(remote), to: context, knowledgeStore: bindings)
        XCTAssertEqual(manual.profileConflictCopies, 0)
        XCTAssertEqual(preset.systemPrompt, "local")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PersonaProfile>()), 1)
        let first = try BackupService.apply(.full(remote), to: context, knowledgeStore: bindings, tombstonePolicy: .enforce(ledger))
        XCTAssertEqual(first.profileConflictCopies, 2)
        let retry = try BackupService.apply(.full(remote), to: context, knowledgeStore: bindings, tombstonePolicy: .enforce(ledger))
        XCTAssertEqual(retry.profileConflictCopies, 0)
        let all = try context.fetch(FetchDescriptor<AssistantPreset>())
        XCTAssertEqual(all.count, 2)
        let copy = try XCTUnwrap(all.first { $0.id != preset.id })
        XCTAssertEqual(copy.systemPrompt, "remote")
        XCTAssertEqual(bindings.volumeIDs(for: copy.id), remote.presets[0].knowledgeVolumeIDs)
        XCTAssertTrue(bindings.volumeIDs(for: preset.id).isEmpty)
        let people = try context.fetch(FetchDescriptor<PersonaProfile>())
        XCTAssertEqual(Set(try people.map { try $0.member().rolePrompt }), ["local", "remote"])
    }

    func testMessageDeletionAndBranchReplacementSurviveRoundTripWithOfflineSibling() async throws {
        let db = try database()
        let peer = try database()
        let context = db.mainContext
        let chat = Conversation(title: "Branches")
        let provider = ProviderConfig(name: "Local", protocolType: .openAICompatible, baseURL: "http://localhost",
                                      models: [ModelSpec(id: "fixture")])
        chat.primaryTarget = provider.makeTarget(for: provider.models[0])
        context.insert(chat)
        context.insert(provider)
        func append(_ role: MessageRole, _ text: String, after parent: UUID, index: Int) -> ChatMessage {
            let message = ChatMessage(role: role, content: text, sortIndex: index)
            message.parentMessageID = parent
            message.conversation = chat
            context.insert(message)
            return message
        }
        let root = append(.user, "root", after: ConversationTree.virtualRootID, index: 1)
        let middle = append(.assistant, "delete", after: root.id, index: 2)
        let old = append(.user, "replace", after: middle.id, index: 3)
        let answer = append(.assistant, "old answer", after: old.id, index: 4)
        let oldID = old.id, middleID = middle.id, answerID = answer.id
        chat.activeLeafMessageID = answerID
        try context.save()
        let before = try BackupService.makeArchive(context: context)
        let peerLedger = SyncTombstoneStore(fileURL: nil)
        _ = try BackupService.apply(.full(before), to: peer.mainContext, tombstonePolicy: .enforce(peerLedger))
        let peerChat = try XCTUnwrap(peer.mainContext.fetch(FetchDescriptor<Conversation>()).first)
        let extra = ChatMessage(role: .user, content: "offline sibling", sortIndex: 6)
        extra.parentMessageID = middleID
        peer.mainContext.insert(extra)
        extra.conversation = peerChat
        try peer.mainContext.save()
        let engine = ChatRuntime(stream: { _ in AsyncThrowingStream { $0.yield(.contentDelta("replacement")); $0.finish() } })
        await engine.mutations.deleteSingleMessage(middle, in: chat, context: context)
        let sent = await engine.turns.editUserMessageAndResend(userMessage: old, newText: "revised", in: chat,
                                                               providers: [provider], context: context)
        XCTAssertEqual(sent, .sent)
        await engine.stopAndWait(for: chat.id)
        let after = try BackupService.makeArchive(context: context)
        XCTAssertEqual(Set(after.conversations[0].messageChanges?.filter { $0.value.deleted }.map(\.key) ?? []),
                       Set([middleID, oldID, answerID]))
        _ = try BackupService.apply(.full(after), to: peer.mainContext, tombstonePolicy: .enforce(peerLedger))
        XCTAssertEqual(extra.parentMessageID, root.id)
        XCTAssertTrue(peerChat.messages.contains { $0.content == "revised" })
        XCTAssertFalse(peerChat.messages.contains { [middleID, oldID, answerID].contains($0.id) })
        _ = try BackupService.apply(.full(before), to: context, tombstonePolicy: .enforce(SyncTombstoneStore(fileURL: nil)))
        XCTAssertFalse(chat.messages.contains { [middleID, oldID, answerID].contains($0.id) })
    }
}

@MainActor
private final class WebDAVValidationCounter {
    private var calls = 0
    func check() throws {
        calls += 1
        if calls > 2 { throw CancellationError() }
    }
}

private final class WebDAVMergeFixtureServer: @unchecked Sendable {
    enum DeleteInterruption {
        case replaceManifest(Data)
        case replaceRevision(Data)
        case response(Int)
        case loseSuccessfulReply
    }

    struct DeleteAttempt: Equatable {
        let fileName: String
        let status: Int
    }

    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var putConditions: [String] = []
    private var requests: [String] = []
    private var weakListingTags = false
    private var headPathsWithoutETag = Set<String>()
    private var listingStatus = 207
    private var omittedFiles: Set<String> = []
    private var forgedListingTags: [String: String] = [:]
    private var legacyReads = 0
    private var deleteAttempts: [DeleteAttempt] = []
    private var serverDate: Date?
    private var ignoresTaggedCondition = false
    private var nextManifestPutStatus: Int?
    private var loseManifestPutReply = false
    private var shouldDelayHead = false
    private var startedDelayedHead = false
    private var skipKDFWrite = false
    private var measuresBlobReadOverlap = false
    private var activeBlobReads = 0
    private var maximumBlobReads = 0
    private var manifestForNextRead: Data?
    private var nextDeleteInterruption: DeleteInterruption?

    var peakBlobReads: Int { lock.withLock { maximumBlobReads } }

    func measureBlobReadOverlap(_ enabled: Bool) {
        lock.withLock {
            measuresBlobReadOverlap = enabled
            if enabled { maximumBlobReads = activeBlobReads }
        }
    }

    func beginMeasuredBlobRead(_ request: URLRequest, url: URL) -> Bool {
        lock.withLock {
            guard measuresBlobReadOverlap, request.httpMethod == "GET",
                  FugueV2TestServerHelpers.relativeV2Key(from: url).hasPrefix("blobs/") else { return false }
            activeBlobReads += 1
            maximumBlobReads = max(maximumBlobReads, activeBlobReads)
            return true
        }
    }

    func finishMeasuredBlobRead() { lock.withLock { activeBlobReads -= 1 } }

    func setFiles(_ files: [String: Data]) { lock.withLock { self.files = files } }
    func forgeListingTag(for key: String, original: Data) { lock.withLock { forgedListingTags[key] = etag(original) } }
    func omitHeadETag(for key: String) { _ = lock.withLock { headPathsWithoutETag.insert(key) } }
    func configureListing(status: Int = 207, omitting files: Set<String> = [], weakTags: Bool = false) {
        lock.withLock {
            weakListingTags = weakTags
            listingStatus = status
            omittedFiles = files
        }
    }
    func takeRequests() -> [String] {
        lock.withLock {
            defer { requests.removeAll() }
            return requests
        }
    }
    func snapshot() -> [String: Data] { lock.withLock { files } }
    func manifestPutConditions() -> [String] { lock.withLock { putConditions } }
    func legacyReadCount() -> Int { lock.withLock { legacyReads } }
    func recordedDeletes() -> [DeleteAttempt] { lock.withLock { deleteAttempts } }
    func setServerDate(_ date: Date?) { lock.withLock { serverDate = date } }
    func setIgnoresTaggedCondition(_ ignores: Bool) { lock.withLock { ignoresTaggedCondition = ignores } }
    func rejectNextManifestPut(status: Int = 412) { lock.withLock { nextManifestPutStatus = status } }
    func loseNextManifestPutReply() { lock.withLock { loseManifestPutReply = true } }
    func delayNextHead() { lock.withLock { shouldDelayHead = true; startedDelayedHead = false } }
    var delayedHeadStarted: Bool { lock.withLock { startedDelayedHead } }
    func beginDelayedHead(_ request: URLRequest) -> Bool {
        lock.withLock {
            guard shouldDelayHead, request.httpMethod == "HEAD" else { return false }
            shouldDelayHead = false
            startedDelayedHead = true
            return true
        }
    }
    func deferNextManifestPut() { lock.withLock { nextManifestPutStatus = 202 } }
    func skipNextKDFWrite() { lock.withLock { skipKDFWrite = true } }
    func serveManifestOnce(_ manifest: Data) { lock.withLock { manifestForNextRead = manifest } }
    func interruptNextDelete(_ interruption: DeleteInterruption) { lock.withLock { nextDeleteInterruption = interruption } }

    private func etag(_ data: Data) -> String { "\"\(FugueV2Crypto.sha256Hex(of: data))\"" }

    func response(to request: URLRequest, at url: URL) throws -> (HTTPURLResponse, Data) {
        let key = FugueV2TestServerHelpers.relativeV2Key(from: url)
        let manifest = key == FugueV2Constants.manifestEncryptedFileName
        let legacy = key == "fugue-sync.enc.json"
        let manifestURL = url.deletingLastPathComponent().appendingPathComponent(FugueV2Constants.manifestEncryptedFileName)
        return try lock.withLock {
            func result(_ status: Int, data: Data = Data(), entity: Data? = nil) -> (HTTPURLResponse, Data) {
                var headers: [String: String] = [:]
                if let entity { headers["ETag"] = etag(entity) }
                if let serverDate { headers["Date"] = WebDAVSyncService.formatHTTPDate(serverDate) }
                return (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, data)
            }

            requests.append("\(request.httpMethod ?? "") \(key)")
            switch request.httpMethod {
            case "HEAD":
                if !ignoresTaggedCondition, let data = files[FugueV2Constants.manifestEncryptedFileName],
                   request.value(forHTTPHeaderField: "If") == "<\(manifestURL.absoluteString)> (Not [\(etag(data))])" {
                    return result(412)
                }
                return result(files[key] == nil ? 404 : 200, entity: headPathsWithoutETag.contains(key) ? nil : files[key])
            case "GET":
                if legacy { legacyReads += 1 }
                if manifest, let data = manifestForNextRead {
                    manifestForNextRead = nil
                    return result(200, data: data, entity: data)
                }
                guard let data = files[key] else { return result(404) }
                return result(200, data: data, entity: data)
            case "PROPFIND":
                guard listingStatus == 207 else { return result(listingStatus) }
                guard url.lastPathComponent == "blobs", request.value(forHTTPHeaderField: "Depth") == "1" else { return result(400) }
                let entries = files.keys.filter { $0.hasPrefix("blobs/") && !omittedFiles.contains($0) }.map { key in
                    let href = url.deletingLastPathComponent().appendingPathComponent(key).path(percentEncoded: true)
                    let tag = (weakListingTags ? "W/" : "") + (forgedListingTags[key] ?? etag(files[key]!))
                    return "<D:response><D:href>\(href)</D:href><D:propstat><D:prop><D:resourcetype/><D:getetag>\(tag)</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                }
                return result(207, data: Data(("<D:multistatus xmlns:D=\"DAV:\">" + entries.joined() + "</D:multistatus>").utf8))
            case "MKCOL": return result(201)
            case "PUT":
                let createOnly = request.value(forHTTPHeaderField: "If-None-Match")
                if key == FugueV2Constants.kdfFileName, skipKDFWrite {
                    skipKDFWrite = false
                    return result(201)
                }
                if manifest {
                    putConditions.append(createOnly ?? "")
                    if let fault = nextManifestPutStatus {
                        nextManifestPutStatus = nil
                        return result(fault, entity: fault == 202 ? files[key] : nil)
                    }
                }
                if createOnly == "*", files[key] != nil { return result(412) }
                if let match = request.value(forHTTPHeaderField: "If-Match"), files[key].map(etag) != match { return result(412) }
                let data = AuditWebDAVMockURLProtocol.readUploadedBody(from: request)
                files[key] = data
                if manifest && loseManifestPutReply {
                    loseManifestPutReply = false
                    throw URLError(.networkConnectionLost)
                }
                return result(201, entity: data)
            case "DELETE":
                func deleted(_ status: Int) -> (HTTPURLResponse, Data) {
                    deleteAttempts.append(.init(fileName: key, status: status))
                    return result(status)
                }
                var loseReply = false
                if let interruption = nextDeleteInterruption {
                    nextDeleteInterruption = nil
                    switch interruption {
                    case .replaceManifest(let bytes): files[FugueV2Constants.manifestEncryptedFileName] = bytes
                    case .replaceRevision(let bytes): files[key] = bytes
                    case .response(let status): return deleted(status)
                    case .loseSuccessfulReply: loseReply = true
                    }
                }
                guard let entity = files[key] else { return deleted(404) }
                guard let currentManifest = files[FugueV2Constants.manifestEncryptedFileName],
                      request.value(forHTTPHeaderField: "If-Match") == etag(entity) else { return deleted(412) }
                guard request.value(forHTTPHeaderField: "If") == "<\(manifestURL.absoluteString)> ([\(etag(currentManifest))])" else {
                    return deleted(412)
                }
                files.removeValue(forKey: key)
                let response = deleted(204)
                if loseReply { throw URLError(.networkConnectionLost) }
                return response
            default: return result(405)
            }
        }
    }
}

private final class WebDAVMergeFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: WebDAVMergeFixtureServer] = [:]
    private let state = NSLock()
    private var stopped = false
    private var delayedServer: WebDAVMergeFixtureServer?
    private var measuredRead = false

    static func register(_ server: WebDAVMergeFixtureServer?, host: String) {
        lock.withLock { servers[host] = server }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let server = Self.lock.withLock({ Self.servers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let delay: TimeInterval
        if server.beginDelayedHead(request) {
            delay = 0.3
        } else if server.beginMeasuredBlobRead(request, url: url) {
            delay = 0.02
            measuredRead = true
        } else {
            respond(from: server, at: url)
            return
        }
        // Deliver the delayed URLProtocol client calls on the original CFNetwork run loop.
        delayedServer = server
        let runLoop = RunLoop.current
        let timer = Timer(timeInterval: delay, target: self, selector: #selector(finishDelayedResponse(_:)), userInfo: nil, repeats: false)
        runLoop.add(timer, forMode: runLoop.currentMode ?? .default)
    }

    @objc private func finishDelayedResponse(_ timer: Timer) {
        guard let server = delayedServer, let url = request.url else { return }
        delayedServer = nil
        if measuredRead { server.finishMeasuredBlobRead() }
        if !state.withLock({ stopped }) { respond(from: server, at: url) }
    }

    private func respond(from server: WebDAVMergeFixtureServer, at url: URL) {
        do {
            let (response, data) = try server.response(to: request, at: url)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() { state.withLock { stopped = true } }
}
