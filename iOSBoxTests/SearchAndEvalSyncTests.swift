import Foundation
import FugueCore
import os
import SwiftData
import Testing
@testable import iOSBox

@Suite("Multi-Search Backends & Eval Backup Sync", .serialized)
@MainActor
struct SearchAndEvalSyncTests {
    @Test("Search approval binds the destination through asynchronous execution")
    func reviewedSearchDestinationMustRemainCurrent() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let db = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let approved = WebSearchDestination(engine: .tavily, endpoint: URL(string: "https://api.tavily.com/search")!)
        let changed = WebSearchDestination(engine: .exa, endpoint: URL(string: "https://api.exa.ai/search")!)
        let seen = OSAllocatedUnfairLock(initialState: [WebSearchDestination?]())
        let handler: @Sendable (String) async throws -> SearchEvidence = { query in
            seen.withLock { $0.append(WebSearchClient.approvedDestination) }
            return SearchEvidence(query: query, searchedAt: .now, sources: [])
        }
        let refused = await TurnEvidenceLoader.loadPreFlightWebSearch(query: "private", conversationID: UUID(), messageID: UUID(),
            context: db.mainContext, search: handler, destination: approved, currentDestination: { changed })
        if case .succeeded = refused { Issue.record("A changed recipient must require a new review") }
        #expect(seen.withLock { $0.isEmpty })
        let accepted = await TurnEvidenceLoader.loadPreFlightWebSearch(query: "ordinary", conversationID: UUID(), messageID: UUID(),
            context: db.mainContext, search: handler, destination: approved, currentDestination: { approved })
        if case .failed = accepted { Issue.record("An unchanged reviewed recipient should be allowed") }
        #expect(seen.withLock { $0 == [approved] })
    }
    @Test("Exa, Brave, and SearXNG decoders sanitize URLs and extract up to 5 HTTPS sources")
    func decodeSearchEngines() throws {
        let exaJSON = """
        {"results":[
          {"title":"Swift Concurrency","url":"https://swift.org/concurrency","text":"Strict concurrency in Swift 6."},
          {"title":"Blocked HTTP","url":"http://example.com/bad","text":"Should be filtered"},
          {"title":"Highlight Fallback","url":"https://developer.apple.com/swift","highlights":["Actors isolate mutable state."]}
        ]}
        """
        let exa = try WebSearchClient.decodeExa(Data(exaJSON.utf8), query: "swift 6")
        #expect(exa.sources.count == 2)
        #expect(exa.sources[0].title == "Swift Concurrency")
        #expect(exa.sources[1].snippet.contains("Actors isolate"))

        let braveJSON = """
        {"web":{"results":[
          {"title":"Brave Result","url":"https://example.org/doc","description":"Primary snippet.","extra_snippets":["More detail."]},
          {"title":"Local IP","url":"https://127.0.0.1/secret","description":"Blocked"}
        ]}}
        """
        let brave = try WebSearchClient.decodeBrave(Data(braveJSON.utf8), query: "brave")
        #expect(brave.sources.count == 1)
        #expect(brave.sources[0].snippet.contains("More detail."))

        let searxJSON = """
        {"results":[
          {"title":"SearX Result","url":"https://docs.searxng.org/","content":"Privacy-respecting metasearch engine."},
          {"title":"Duplicate","url":"https://docs.searxng.org/","content":"Duplicate URL ignored"}
        ]}
        """
        let searx = try WebSearchClient.decodeSearXNG(Data(searxJSON.utf8), query: "searxng")
        #expect(searx.sources.count == 1)
        #expect(searx.sources[0].url.absoluteString == "https://docs.searxng.org/")
    }

    @Test("SearXNG endpoint validator permits HTTPS and loopback only")
    func searxngEndpointValidation() throws {
        let httpsURL = try WebSearchClient.validatedSearXNGEndpoint("https://search.example.com")
        #expect(httpsURL.absoluteString == "https://search.example.com/search")

        let loopback = try WebSearchClient.validatedSearXNGEndpoint("http://127.0.0.1:8080/searx")
        #expect(loopback.absoluteString == "http://127.0.0.1:8080/searx/search")
        #expect(throws: Error.self) {
            _ = try WebSearchClient.validatedSearXNGEndpoint("http://192.168.1.50:8080/searx")
        }

        #expect(throws: Error.self) {
            _ = try WebSearchClient.validatedSearXNGEndpoint("http://public-search.example.com")
        }
        #expect(throws: Error.self) {
            _ = try WebSearchClient.validatedSearXNGEndpoint("https://user:pass@search.example.com")
        }
    }

    @Test("Search destination reflects the selected provider and SearXNG endpoint")
    func searchDestinationTracksConfiguration() throws {
        let suite = "search-destination-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for (engine, host) in [(WebSearchEngine.tavily, "api.tavily.com"), (.exa, "api.exa.ai"), (.brave, "api.search.brave.com")] {
            defaults.set(engine.rawValue, forKey: WebSearchClient.activeEngineDefaultsKey)
            let destination = try #require(WebSearchClient.destination(defaults: defaults))
            #expect(destination.engine == engine)
            #expect(destination.endpoint.host == host)
        }
        defaults.set(WebSearchEngine.searxng.rawValue, forKey: WebSearchClient.activeEngineDefaultsKey)
        defaults.set("https://search.example.com", forKey: WebSearchClient.searxngBaseURLDefaultsKey)
        let first = try #require(WebSearchClient.destination(defaults: defaults))
        #expect(first.endpoint.absoluteString == "https://search.example.com/search")
        defaults.set("https://other.example.com", forKey: WebSearchClient.searxngBaseURLDefaultsKey)
        #expect(WebSearchClient.destination(defaults: defaults) != first)
    }

    @Test("Restoring search keys preserves an existing or explicitly cleared credential")
    func searchSecretRestorePreservesLocalChoice() {
        let keychain = KeychainService.shared
        let account = WebSearchEngine.exa.keychainAccount
        defer { keychain.deleteSecret(account: account) }
        #expect(keychain.saveRevocableSecret("local-key", account: account))
        WebSearchClient.restoreExtraSearchSecrets(["exa": "backup-key"], keychain: keychain)
        #expect(keychain.loadSecret(account: account) == "local-key")
        #expect(keychain.saveRevocableSecret("", account: account))
        WebSearchClient.restoreExtraSearchSecrets(["exa": "backup-key"], keychain: keychain)
        #expect(keychain.loadSecret(account: account).isEmpty)
    }

    @Test("SearXNG tokens are restored only to their original reviewed destination")
    func restoredSearXNGTokenStaysBoundToDestination() {
        let secrets = ["searxng": "fixture-token", "exa": "fixture-exa"]
        #expect(WebSearchClient.restorableExtraSearchSecrets(secrets, sourceSearXNG: "https://search.example.org", localSearXNG: "https://search.example.org/search")["searxng"] == "fixture-token")
        for source in ["https://other.example.org", ""] {
            let allowed = WebSearchClient.restorableExtraSearchSecrets(secrets, sourceSearXNG: source, localSearXNG: "https://search.example.org")
            #expect(allowed["searxng"] == nil)
            #expect(allowed["exa"] == "fixture-exa")
        }
        #expect(WebSearchClient.restorableExtraSearchSecrets(secrets, sourceSearXNG: nil, localSearXNG: "https://search.example.org")["searxng"] == nil)
        #expect(SearchSettingsKeyManager.needsSearXNGTokenReview(draftURL: "https://other.example.org", savedURL: "https://search.example.org", token: "fixture-token"))
        #expect(!SearchSettingsKeyManager.needsSearXNGTokenReview(draftURL: "https://search.example.org/search", savedURL: "https://search.example.org", token: "fixture-token"))
        #expect(!SearchSettingsKeyManager.needsSearXNGTokenReview(draftURL: "https://other.example.org", savedURL: "https://search.example.org", token: ""))
        var address = "https://search.example.org"
        #expect(!SearchSettingsKeyManager.commitSearXNGConfiguration(token: "new-token", address: "https://other.example.org",
            saveToken: { _ in false }, saveAddress: { address = $0 }))
        #expect(address == "https://search.example.org")
        #expect(SearchSettingsKeyManager.commitSearXNGConfiguration(token: "new-token", address: "https://other.example.org",
            saveToken: { $0 == "new-token" }, saveAddress: { address = $0 }))
        #expect(address == "https://other.example.org")
    }

    @Test("LegacyModelEvaluations merge preserves votes and merges distinct rounds without duplicates")
    func blindLibraryMerge() {
        let caseID = UUID()
        let round1ID = UUID()
        let round2ID = UUID()
        let answer = BlindCase.Answer(model: "GPT", text: "Answer A", cost: "$0.01", seconds: 1.2)
        let local = [
            BlindCase(id: caseID, prompt: "Compare models", rubric: "Accuracy", attachments: [], rounds: [
                BlindCase.Round(id: round1ID, date: Date(timeIntervalSince1970: 100), answers: [answer], vote: nil)
            ])
        ]
        let incoming = [
            BlindCase(id: caseID, prompt: "Compare models", rubric: "Accuracy", attachments: [], rounds: [
                BlindCase.Round(id: round1ID, date: Date(timeIntervalSince1970: 100), answers: [answer], vote: "回答 1"),
                BlindCase.Round(id: round2ID, date: Date(timeIntervalSince1970: 200), answers: [answer], vote: "平局")
            ])
        ]
        let merged = LegacyModelEvaluations.merge(local, with: incoming)
        #expect(merged.count == 1)
        #expect(merged[0].rounds.count == 2)
        #expect(merged[0].rounds[0].vote == "回答 1")
        #expect(merged[0].rounds[1].vote == "平局")
    }

    @Test("Backup validation rejects duplicate blind-test round identifiers")
    func backupRejectsDuplicateBlindRounds() throws {
        let roundID = UUID()
        let round = BlindCase.Round(id: roundID, date: .now, answers: [], vote: nil)
        let item = BlindCase(prompt: "Question", rubric: "", attachments: [], rounds: [round, round])
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
            appVersion: "test", providers: [], presets: [], conversations: [], blindCases: [item])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let blobStore = CASBlobStore(rootDirectory: dir)
        #expect(throws: Error.self) {
            try BackupImportCoordinator.validateArchiveBeforeMutation(archive, existingConversations: [:],
                existingMessages: [:], importBlobStore: blobStore)
        }
        // Existing affected local data must remain readable rather than trapping during merge.
        let merged = LegacyModelEvaluations.merge([item], with: [BlindCase(id: item.id, prompt: "Question", rubric: "", attachments: [], rounds: [round])])
        #expect(merged.count == 1)
        #expect(merged[0].rounds.count == 2)
    }

    @Test("Recovery previews model evaluations as a separate selection")
    func recoveryPreviewIncludesModelEvaluations() throws {
        let item = BlindCase(prompt: "Question", rubric: "", attachments: [])
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
            appVersion: "test", providers: [], presets: [], conversations: [], blindCases: [item])
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let db = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let plan = try BackupRecoveryPlan(.plain(.full(archive)), in: db.mainContext)
        #expect(plan.groups.contains(where: { $0.rawValue == "modelEvaluations" }))
        #expect(BackupRecoveryPlan.filteredArchive(archive, selected: [.books]).blindCases == nil)
        #expect(BackupRecoveryPlan.filteredArchive(archive, selected: [.modelEvaluations]).blindCases == [item])
    }

    @Test("CapabilityProbe exportAll and mergeImported keep newer confirmed probes and ignore invalid keys")
    func capabilityProbeExportAndMerge() throws {
        let suiteName = "com.iosbox.tests.probes.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let oldDate = Date(timeIntervalSince1970: 1000)
        let newDate = Date(timeIntervalSince1970: 2000)
        let key = "model.probe.abcdef123456tool"
        let older = CapabilityProbe.Result(passed: false, date: oldDate, detail: "返回值未通过校验", confirmedAt: oldDate)
        defaults.set(try JSONEncoder().encode(older), forKey: key)

        let newer = CapabilityProbe.Result(passed: true, date: newDate, detail: "通过", confirmedAt: newDate)
        CapabilityProbe.mergeImported([
            CapabilityProbe.Snapshot(key: key, result: newer),
            CapabilityProbe.Snapshot(key: "invalid.key.outside.prefix", result: newer)
        ], defaults: defaults)

        let exported = CapabilityProbe.exportAll(defaults: defaults)
        #expect(exported.count == 1)
        #expect(exported[0].key == key)
        #expect(exported[0].result.passed == true)
        #expect(defaults.object(forKey: "invalid.key.outside.prefix") == nil)
    }

    @Test("FugueV2 encrypted archive round-trips BlindCases attachments, CapabilityProbes, and extra search secrets")
    func v2ArchivePreservesEvalsAndExtraSearchSecrets() throws {
        let casDir = FileManager.default.temporaryDirectory.appendingPathComponent("cas-eval-\(UUID().uuidString)", isDirectory: true)
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("out-eval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: casDir)
            try? FileManager.default.removeItem(at: outDir)
        }

        let cas = CASBlobStore(rootDirectory: casDir)
        let sampleAttachment = MessageAttachment(
            kind: .document,
            fileName: "prompt.txt",
            mimeType: "text/plain",
            dataBase64: nil,
            extractedText: String(repeating: "evaluation prompt ", count: 200),
            byteSize: 3600
        )
        let blindCase = BlindCase(
            prompt: "Summarize this text",
            rubric: "Conciseness",
            attachments: [sampleAttachment],
            rounds: []
        )
        let probe = CapabilityProbe.Snapshot(
            key: "model.probe.testfingerprintjson",
            result: CapabilityProbe.Result(passed: true, date: Date(timeIntervalSince1970: 5000), detail: "通过", confirmedAt: Date(timeIntervalSince1970: 5000))
        )
        let archive = BackupArchive(
            formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: Date(),
            appVersion: "1.0",
            providers: [],
            presets: [],
            conversations: [],
            blindCases: [blindCase],
            capabilityProbes: [probe]
        )
        let payload = EncryptedBackupService.FullPayload(
            archive: archive,
            providerSecrets: [],
            tavilyAPIKey: "tvly-secret",
            extraSearchSecrets: ["exa": "exa-secret", "brave": "brave-secret"],
            searxngBaseURL: "https://search.example.com"
        )

        let encryptedFile = outDir.appendingPathComponent("eval-sync.fuguebackup")
        try FugueV2Packager.writeStreamingArchiveFile(
            fullPayload: payload,
            password: "strong-password-123",
            to: encryptedFile,
            casStore: cas
        )

        let restoreCASDir = FileManager.default.temporaryDirectory.appendingPathComponent("cas-restore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: restoreCASDir) }
        let restoreCAS = CASBlobStore(rootDirectory: restoreCASDir)

        let restored = try FugueV2Packager.readStreamingArchiveFile(
            at: encryptedFile,
            password: "strong-password-123",
            casStore: restoreCAS
        )

        #expect(restored.archive.blindCases?.count == 1)
        #expect(restored.archive.blindCases?.first?.id == blindCase.id)
        #expect(restored.archive.capabilityProbes == [probe])
        #expect(restored.extraSearchSecrets?["exa"] == "exa-secret")
        #expect(restored.extraSearchSecrets?["brave"] == "brave-secret")
        #expect(restored.searxngBaseURL == "https://search.example.com")
    }
}
