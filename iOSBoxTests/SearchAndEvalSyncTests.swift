import Foundation
import FugueCore
import Testing
@testable import iOSBox

@Suite("Multi-Search Backends & Eval Backup Sync", .serialized)
@MainActor
struct SearchAndEvalSyncTests {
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

    @Test("SearXNG endpoint validator allows HTTPS and LAN HTTP but rejects public HTTP or userinfo")
    func searxngEndpointValidation() throws {
        let httpsURL = try WebSearchClient.validatedSearXNGEndpoint("https://search.example.com")
        #expect(httpsURL.absoluteString == "https://search.example.com/search")

        let lanURL = try WebSearchClient.validatedSearXNGEndpoint("http://192.168.1.50:8080/searx")
        #expect(lanURL.absoluteString == "http://192.168.1.50:8080/searx/search")

        #expect(throws: Error.self) {
            _ = try WebSearchClient.validatedSearXNGEndpoint("http://public-search.example.com")
        }
        #expect(throws: Error.self) {
            _ = try WebSearchClient.validatedSearXNGEndpoint("https://user:pass@search.example.com")
        }
    }

    @Test("BlindLibrary merge preserves votes and merges distinct rounds without duplicates")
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
        let merged = BlindLibrary.merge(local, with: incoming)
        #expect(merged.count == 1)
        #expect(merged[0].rounds.count == 2)
        #expect(merged[0].rounds[0].vote == "回答 1")
        #expect(merged[0].rounds[1].vote == "平局")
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
