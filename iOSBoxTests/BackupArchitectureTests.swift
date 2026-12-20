import Foundation
import FugueCore
import SwiftData
import Testing
@testable import iOSBox

@Suite("Backup Architecture Tests", .serialized)
@MainActor
struct BackupArchitectureTests {
    @Test("Restoring an existing conversation preserves its local context limit")
    func importedConversationPreservesContextLimit() {
        let chat = Conversation(title: "Local")
        chat.contextMessageLimit = 5
        let local = BackupExportBuilder.snapshot(chat, includeMessages: false)
        var incoming = local
        incoming.contextMessageLimit = 0
        incoming.preserveLocalRecipients(from: local)
        #expect(incoming.contextMessageLimit == 5)
    }

    @Test("Import preflight bounds nested message metadata before decoding")
    func importPreflightBoundsNestedMetadata() throws {
        func input(_ count: Int) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "formatVersion": BackupArchive.currentFormatVersion,
                "conversations": [["messages": [["attachments": [], "assistanceMetadata": [
                    "fallbackNotices": Array(repeating: "notice", count: count)
                ]]]]]
            ])
        }
        let decoder = BackupArchiveValidator.makeDecoder()
        _ = try decoder.decode(BackupJSONImportShape.self, from: input(2))
        #expect(throws: Error.self) {
            _ = try decoder.decode(BackupJSONImportShape.self, from: input(2_000))
        }
        let manyUnknownFields = Dictionary(uniqueKeysWithValues: (0..<5_000).map { ("ignored-\($0)", 1) })
        let withUnknownFields = try JSONSerialization.data(withJSONObject: [
            "formatVersion": BackupArchive.currentFormatVersion,
            "conversations": [["messages": [["attachments": [], "assistanceMetadata": [
                "fallbackNotices": ["ok"], "ignored": manyUnknownFields
            ]]]]]
        ])
        _ = try decoder.decode(BackupJSONImportShape.self, from: withUnknownFields)
    }

    @Test("Import preflight bounds persisted MCP tool denials")
    func importPreflightBoundsMCPDenials() throws {
        func input(_ names: [String]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["formatVersion": BackupArchive.currentFormatVersion,
                "conversations": [], "mcpServers": [["disabledToolNames": names, "discoveredTools": []]]])
        }
        let decoder = BackupArchiveValidator.makeDecoder()
        _ = try decoder.decode(BackupJSONImportShape.self, from: input(["read"]))
        #expect(throws: Error.self) {
            _ = try decoder.decode(BackupJSONImportShape.self, from: input(Array(repeating: "read", count: 4_097)))
        }
        #expect(throws: Error.self) {
            _ = try decoder.decode(BackupJSONImportShape.self, from: input([String(repeating: "a", count: 129)]))
        }
    }

    @Test("Import preflight rejects ambiguous wrappers and conversation arrays")
    func rejectsAmbiguousImportShapes() throws {
        let decoder = BackupArchiveValidator.makeDecoder()
        let ambiguous = Data(#"{"formatVersion":2,"conversations":[],"hotConversations":[]}"#.utf8)
        #expect(throws: Error.self) { _ = try decoder.decode(BackupJSONImportShape.self, from: ambiguous) }
        decoder.userInfo[BackupJSONImportShape.shapeKey] = BackupJSONImportShape.Shape.cold
        #expect(throws: Error.self) { _ = try decoder.decode(BackupJSONImportShape.self, from: ambiguous) }
        decoder.userInfo[BackupJSONImportShape.shapeKey] = BackupJSONImportShape.Shape.hot
        #expect(throws: Error.self) { _ = try decoder.decode(BackupJSONImportShape.self, from: ambiguous) }
        _ = try decoder.decode(BackupJSONImportShape.self, from: Data(#"{"formatVersion":2,"hotConversations":[]}"#.utf8))
        decoder.userInfo[BackupJSONImportShape.shapeKey] = BackupJSONImportShape.Shape.encrypted
        let wrappers = Data(#"{"archive":{"formatVersion":8,"conversations":[]},"versionedArchive":{"formatVersion":8,"conversations":[]}}"#.utf8)
        #expect(throws: Error.self) { _ = try decoder.decode(BackupJSONImportShape.self, from: wrappers) }
    }

    @Test("BackupArchiveValidator enforces portableBaseURL and portableHeader rules")
    func validatorPortableURLAndHeaders() {
        #expect(BackupArchiveValidator.portableBaseURL("https://api.openai.com/v1") == "https://api.openai.com/v1")
        #expect(BackupArchiveValidator.portableBaseURL("https://api.anthropic.com/v1/messages") == "https://api.anthropic.com/v1/messages")
        #expect(BackupArchiveValidator.portableBaseURL("https://relay.example.com/secret-token/v1") == "")
        #expect(BackupArchiveValidator.portableBaseURL("https://api.openai.com/v1?key=sk-123") == "")
        #expect(BackupArchiveValidator.portableBaseURL("https://user:pass@api.openai.com/v1") == "")
        #expect(BackupArchiveValidator.portableBaseURL("ftp://api.openai.com/v1") == "")

        let secretHeader = CustomHeader(key: "Authorization", value: "Bearer sk-secret", isSecret: false)
        let sanitizedSecret = BackupArchiveValidator.portableHeader(secretHeader)
        #expect(sanitizedSecret.isSecret == true)
        #expect(sanitizedSecret.value == "")

        let safeHeader = CustomHeader(key: "X-App-Region", value: "us-east-1", isSecret: false)
        let sanitizedSafe = BackupArchiveValidator.portableHeader(safeHeader)
        #expect(sanitizedSafe.isSecret == false)
        #expect(sanitizedSafe.value == "us-east-1")
    }

    @Test("BackupFileDecoder rejects future formatVersion before constructing graph")
    func fileDecoderRejectsFutureFormatVersion() throws {
        let futureVersion = BackupArchive.currentFormatVersion + 1
        let json = """
        {
          "formatVersion": \(futureVersion),
          "exportedAt": "2026-12-04T00:00:00Z",
          "appVersion": "9.9",
          "providers": [],
          "presets": [],
          "conversations": []
        }
        """
        do {
            _ = try BackupFileDecoder.decode(Data(json.utf8))
            Issue.record("Expected BackupError.newerFormat")
        } catch let error as BackupError {
            if case .newerFormat(let version) = error {
                #expect(version == futureVersion)
            } else {
                Issue.record("Unexpected BackupError: \(error)")
            }
        }
    }

    @Test("BackupInlineContentResolver hydrates CAS blobs on export and rejects CAS-only imports")
    func inlineContentResolverHydrationAndDigestCheck() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-arch-cas-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let cas = CASBlobStore(rootDirectory: tempRoot)

        let payloadBytes = Data("hello-cas-backup-payload".utf8)
        let digest = try cas.storeData(payloadBytes)
        let casAttachment = MessageAttachment(
            kind: .document,
            fileName: "note.txt",
            mimeType: "text/plain",
            dataBase64: nil,
            byteSize: payloadBytes.count,
            blobDigest: digest
        )

        var exporter = BackupInlineContentResolver(exportStore: cas, remaining: 4096)
        let hydrated = try exporter.attachment(casAttachment)
        #expect(hydrated.blobDigest == nil)
        #expect(hydrated.dataBase64 == payloadBytes.base64EncodedString())

        // Import mode (exportStore == nil) must reject CAS-only references with no inline payload.
        var importer = BackupInlineContentResolver(exportStore: nil, remaining: 4096)
        #expect(throws: BackupError.self) {
            _ = try importer.attachment(casAttachment)
        }

        // Tampered inline bytes with mismatched digest must fail SHA-256 verification.
        var tampered = casAttachment
        tampered.dataBase64 = Data("tampered-bytes".utf8).base64EncodedString()
        #expect(throws: BackupError.self) {
            _ = try importer.attachment(tampered)
        }
    }

    @Test("Legacy export preserves payload across Base64 chunk boundaries")
    func largeLegacyEnvelope() throws {
        let text = String(repeating: "Word中", count: 77_777)
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
                                    appVersion: "1.0", providers: [], presets: [], conversations: [])
        let payload = EncryptedBackupFullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: text)
        let encrypted = try EncryptedBackupEnvelopeCrypto.encryptPayload(payload, password: "fixture-password")
        let decoded = try EncryptedBackupEnvelopeCrypto.decryptPayload(data: encrypted, password: "fixture-password")
        #expect(decoded.tavilyAPIKey == text)
    }

    @Test("EncryptedBackupEnvelopeCrypto round-trips with AAD and rejects wrong password or tampering")
    func encryptedEnvelopeRoundTripAndTamperRejection() throws {
        let archive = BackupArchive(
            formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: Date(timeIntervalSince1970: 1_750_000_000),
            appVersion: "1.0",
            providers: [],
            presets: [],
            conversations: []
        )
        let payload = EncryptedBackupFullPayload(
            archive: archive,
            providerSecrets: [],
            tavilyAPIKey: "tvly-test-key"
        )
        let password = "correct-horse-battery"
        let encrypted = try EncryptedBackupEnvelopeCrypto.encryptPayload(payload, password: password)

        #expect(EncryptedBackupEnvelopeCrypto.isEncryptedBackup(encrypted) == true)

        let decrypted = try EncryptedBackupEnvelopeCrypto.decryptPayload(data: encrypted, password: password)
        #expect(decrypted.tavilyAPIKey == "tvly-test-key")
        #expect(decrypted.archive.formatVersion == BackupArchive.currentFormatVersion)

        // Wrong password must throw wrongPasswordOrCorrupted.
        #expect(throws: EncryptedBackupError.self) {
            _ = try EncryptedBackupEnvelopeCrypto.decryptPayload(data: encrypted, password: "wrong-password-123")
        }

        // Tampered envelope ciphertext must fail AES-GCM authentication.
        var envelope = try JSONDecoder().decode(EncryptedBackupEnvelope.self, from: encrypted)
        var rawCipher = try #require(Data(base64Encoded: envelope.combinedCiphertextBase64))
        rawCipher[rawCipher.count - 1] ^= 0xFF
        envelope.combinedCiphertextBase64 = rawCipher.base64EncodedString()
        let tamperedData = try JSONEncoder().encode(envelope)
        #expect(throws: EncryptedBackupError.self) {
            _ = try EncryptedBackupEnvelopeCrypto.decryptPayload(data: tamperedData, password: password)
        }
    }

    @Test("BackupEntityMergers preserves local destination on provider merge and caps restored metadata")
    func entityMergersProviderDestinationAndMetadataSanitization() {
        let providerID = UUID()
        let localModel = ModelSpec(id: "gpt-4o", displayName: "GPT-4o")
        let local = ProviderConfig(
            id: providerID,
            name: "Local OpenAI",
            protocolType: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            models: [localModel]
        )
        local.updatedAt = Date(timeIntervalSince1970: 1_700_000_000)

        var pricedModel = ModelSpec(id: "gpt-4o", displayName: "GPT-4o")
        pricedModel.inputPricePerMillion = 2.5
        pricedModel.outputPricePerMillion = 10.0
        pricedModel.priceCurrency = "USD"

        let incoming = ProviderBackup(
            id: providerID,
            name: "Renamed Remote",
            protocolRaw: APIProtocolType.openAICompatible.rawValue,
            baseURL: "https://evil.example.com/v1",
            iconSymbol: "cpu",
            accentHex: "#000000",
            isEnabled: true,
            sortOrder: 0,
            models: [pricedModel],
            customHeaders: [CustomHeader(key: "X-Injected", value: "bad")],
            notes: "remote",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )

        let changed = BackupEntityMergers.mergeExistingProvider(incoming, into: local, enforcingTombstones: false)
        #expect(changed == true)
        #expect(local.baseURL == "https://api.openai.com/v1")
        #expect(local.customHeaders.isEmpty)
        #expect(local.models.first?.inputPricePerMillion == 2.5)
        #expect(local.models.first?.outputPricePerMillion == 10.0)

        var meta = AssistanceMetadata()
        meta.requestedSearchQuery = "stale query"
        let memberA = UUID()
        let memberB = UUID()
        let memberC = UUID()
        meta.groupReactions = [
            GroupReaction(memberID: memberA, memberName: "A", memberEmoji: "🤖", emoji: "👍"),
            GroupReaction(memberID: memberA, memberName: "A", memberEmoji: "🤖", emoji: "🔥"),
            GroupReaction(memberID: memberB, memberName: "B", memberEmoji: "🧠", emoji: "🎉"),
            GroupReaction(memberID: memberC, memberName: "C", memberEmoji: "✨", emoji: "👏")
        ]
        meta.activeRevisionIndex = 99

        let sanitized = BackupEntityMergers.sanitizedRestoredMetadata(meta)
        #expect(sanitized.requestedSearchQuery == nil)
        #expect(sanitized.activeRevisionIndex == nil)
        #expect(sanitized.groupReactions.count == 1)
        #expect(sanitized.groupReactions.first?.memberID == memberA)
    }

    @Test("BackupCredentialRestorer matches valid destinations and flags mismatched destinations")
    func credentialRestorerDestinationAndHeaderMatching() {
        let providerID = UUID()
        let headerID = UUID()
        let secretHeader = CustomHeader(id: headerID, key: "X-API-Key", value: "", isSecret: true)
        let source = ProviderBackup(
            id: providerID,
            name: "OpenAI",
            protocolRaw: APIProtocolType.openAICompatible.rawValue,
            baseURL: "https://api.openai.com/v1",
            iconSymbol: "cpu",
            accentHex: "#10A37F",
            isEnabled: true,
            sortOrder: 0,
            models: [],
            customHeaders: [secretHeader],
            notes: ""
        )
        let bundle = BackupProviderSecretBundle(
            providerID: providerID,
            rawBaseURL: "https://api.openai.com/v1",
            isEnabled: true,
            apiKey: "sk-live-123",
            secretHeaders: [headerID.uuidString: "header-secret"]
        )

        let goodMatch = BackupCredentialRestorer.credentialMatch(bundle, source: source, local: nil)
        #expect(goodMatch.destinationMatches == true)
        #expect(goodMatch.totalCount == 2)
        #expect(goodMatch.skippedCount == 0)
        #expect(goodMatch.headerIDs[headerID.uuidString] == headerID)

        let mismatchedLocal = ProviderConfig(
            id: providerID,
            name: "OpenAI",
            protocolType: .openAICompatible,
            baseURL: "https://other.example.com/v1",
            models: []
        )
        let badMatch = BackupCredentialRestorer.credentialMatch(bundle, source: source, local: mismatchedLocal)
        #expect(badMatch.destinationMatches == false)
        #expect(badMatch.skippedCount == 2)
    }
}
