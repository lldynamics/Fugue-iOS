import XCTest
import SwiftData
import FugueCore
import FuguePersistence
@testable import iOSBox

@MainActor
final class RepairBatch1Tests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func testMigrationFailureKeepsSourceAndRetryOnlyRemovesMigratedRows() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("dest")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("old.json")
        let target = folder.appendingPathComponent("new.json")
        let id = UUID()
        let key = NamedMemoryCollection.legacyPrefix + id.uuidString + ".one"
        let invalid = NamedMemoryCollection.legacyPrefix + "unknown"
        let bindings = [key: [UUID()], invalid: [UUID()], "preset": [UUID()]]
        let bytes = try JSONEncoder().encode(bindings)
        try bytes.write(to: source)
        let store = MemoryCollectionStore(fileURL: target, legacyPresetBindingsURL: source)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        XCTAssertThrowsError(try store.collections())
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try store.collections().map(\.id), [id])
        try store.rename(id, to: "two")
        XCTAssertEqual(try JSONDecoder().decode([String: [UUID]].self, from: Data(contentsOf: source)),
                       bindings.filter { $0.key != key })
    }

    func testHeaderRemovalCommitsBeforeDeletingCredential() throws {
        let p = ProviderConfig(name: "Gateway", protocolType: .openAICompatible, baseURL: "https://example.com")
        defer { p.deleteAllSecrets() }
        XCTAssertTrue(p.addCustomHeader(key: "X-Token", value: "fixture", isSecret: true))
        let id = try XCTUnwrap(p.customHeaders.first?.id)
        let account = KeychainService.headerAccount(providerID: p.credentialID, headerID: id)
        XCTAssertThrowsError(try p.removeCustomHeader(id: id) { throw BackupError.storageUnavailable })
        XCTAssertEqual(p.resolvedCustomHeaders.first?.value, "fixture")
        p.removeCustomHeader(id: id) {
            XCTAssertTrue(p.customHeaders.isEmpty)
            XCTAssertEqual(KeychainService.shared.readSecretState(account: account), .value("fixture"))
        }
        XCTAssertEqual(KeychainService.shared.readSecretState(account: account), .missing)
    }

    func testProbeNormalizesWithoutSavingOrClearingPreviousPassphrase() async throws {
        let saved = WebDAVDraftConfig(serverURL: "https://old.example.com", username: "a",
                                     password: "secret", syncPassphrase: "abcdefgh")
        var draft = saved
        draft.serverURL = " https://new.example.com "
        draft.password = "test-only"
        try await draft.testConnection { url, name, password in
            XCTAssertEqual([url, name, password], ["https://new.example.com", "a", "test-only"])
        }
        XCTAssertFalse(draft.shouldAutoSaveOnDisappear(comparedTo: saved))
        draft.syncPassphrase = "new passphrase"
        XCTAssertTrue(draft.shouldAutoSaveOnDisappear(comparedTo: saved))
        XCTAssertFalse(draft.shouldAutoSaveOnDisappear(comparedTo: saved, didProbe: true))
        XCTAssertEqual(saved.syncPassphrase, "abcdefgh")
    }

    func testOnlyScheduledEnglishCardCanBeRemoved() {
        let other = CoachReviewCard(language: "fr", expression: "Same", quote: "", note: "", due: .now)
        let paused = CoachReviewCard(expression: "same", quote: "", note: "")
        let active = CoachReviewCard(expression: "  same", quote: "", note: "", due: .now)
        XCTAssertEqual([other, paused, active].filter { $0.isScheduledEnglishPhrase("SAME ") }.map(\.id), [active.id])
    }

    func testInMemoryImportPreservesExternalCredentialsAndOriginals() throws {
        let db = try database()
        let book = UUID(), account = UUID().uuidString
        let originals = BookPDFSourceStore.shared
        defer {
            originals.remove(volumeID: book)
            KeychainService.shared.deleteSecret(account: account)
        }
        XCTAssertTrue(KeychainService.shared.saveSecret("fixture", account: account))
        try originals.save(pdfData: Data("%PDF-1.4\n%%EOF".utf8), for: book)
        var updates = BackupPostCommitSidecarUpdates()
        updates.deletedBookIDs = [book]
        updates.deletedKeychainAccounts = [account]
        var summary = ImportSummary()
        try BackupPostCommitSidecarApplier.applyAfterCommit(
            sidecars: updates, backup: .legacy([]), summary: &summary, context: db.mainContext,
            isPersistent: false, knowledgeStore: PresetKnowledgeStore(fileURL: nil),
            tombstonePolicy: .ignore, friendMemoryStore: nil, profileScope: "fixture",
            incomingProfileBase: nil, staging: nil)
        XCTAssertTrue(originals.hasOriginalPDF(for: book))
        XCTAssertEqual(KeychainService.shared.readSecretState(account: account), .value("fixture"))
    }

    func testExportRejectsUnavailableOrMalformedCredentialsButAllowsMissing() throws {
        let db = try database()
        let p = ProviderConfig(name: "Gateway", protocolType: .openAICompatible, baseURL: "https://example.com")
        db.mainContext.insert(p)
        defer { p.deleteAllSecrets() }
        XCTAssertTrue(p.addCustomHeader(key: "X-Token", value: "fixture", isSecret: true))
        try db.mainContext.save()
        let id = try XCTUnwrap(p.customHeaders.first?.id)
        let extras = KeychainService.extraKeysAccount(providerID: p.credentialID)
        let archive = BackupArchive(formatVersion: 8, exportedAt: .now, appVersion: "test",
                                    providers: [], presets: [], conversations: [], requests: nil, memories: nil)
        for account in [p.credentialID.uuidString, extras, KeychainService.headerAccount(providerID: p.credentialID, headerID: id),
                        WebSearchEngine.tavily.keychainAccount, WebSearchEngine.brave.keychainAccount] {
            XCTAssertThrowsError(try BackupExportBuilder.payloadWithSecrets(archive: archive, context: db.mainContext) {
                $0 == account ? .unavailable(-1) : .missing
            })
        }
        XCTAssertThrowsError(try BackupExportBuilder.payloadWithSecrets(archive: archive, context: db.mainContext) {
            $0 == extras ? .value("broken") : .missing
        })
        let result = try BackupExportBuilder.payloadWithSecrets(archive: archive, context: db.mainContext) {
            $0 == extras ? .value(#"[" one ", "one"]"#) : .missing
        }
        XCTAssertEqual(result.providerSecrets.first?.extraAPIKeys, ["one"])
    }
}
