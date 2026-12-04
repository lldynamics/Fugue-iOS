import Foundation
import FugueCore
import FuguePersistence

enum EncryptedBackupError: LocalizedError {
    case emptyPassword
    case wrongPasswordOrCorrupted
    case invalidEnvelope
    case keyDerivationFailed

    var errorDescription: String? {
        switch self {
        case .emptyPassword:
            return String(localized: "请设置至少 8 位字符的备份密码。")
        case .wrongPasswordOrCorrupted:
            return String(localized: "备份密码不正确，或加密备份文件已损坏。")
        case .invalidEnvelope:
            return String(localized: "无法识别该加密备份文件。")
        case .keyDerivationFailed:
            return String(localized: "密钥派生失败，请重试。")
        }
    }
}

enum BackupDecodedArchive {
    case full(BackupArchive)
    case legacy([LegacyExportConversation])
}

struct EncryptedBackupEnvelope: Codable {
    var magic: String
    var iterations: UInt32
    var saltBase64: String
    var combinedCiphertextBase64: String
}

struct BackupProviderSecretBundle: Codable {
    var providerID: UUID
    var rawBaseURL: String
    var isEnabled: Bool
    var apiKey: String
    var extraAPIKeys: [String]? = nil
    var idleTimeoutSeconds: Int? = nil
    var secretHeaders: [String: String]
}

struct BackupCredentialMatch {
    var totalCount: Int
    var skippedCount: Int
    var destinationMatches: Bool
    var headerIDs: [String: UUID] = [:]
}

enum BackupDraftRecoveryTarget {
    case original, unchanged, previouslyRecovered
    case separate(UUID, needsConversation: Bool)
}

struct EncryptedBackupFullPayload: Codable {
    var archive: BackupArchive
    var providerSecrets: [BackupProviderSecretBundle]
    var tavilyAPIKey: String
    var extraSearchSecrets: [String: String]? = nil
    var searxngBaseURL: String? = nil
    var mcpBearerTokens: [String: String]? = nil
    var s3SyncConfig: S3SyncConfig? = nil
    var s3SyncSecrets: [String: String]? = nil
    var drafts: [UUID: ChatDraft]? = nil

    enum CodingKeys: String, CodingKey {
        case archive, versionedArchive, providerSecrets, tavilyAPIKey
        case extraSearchSecrets, searxngBaseURL
        case mcpBearerTokens, s3SyncConfig, s3SyncSecrets
        case drafts
    }

    init(
        archive: BackupArchive,
        providerSecrets: [BackupProviderSecretBundle],
        tavilyAPIKey: String,
        extraSearchSecrets: [String: String]? = nil,
        searxngBaseURL: String? = nil,
        mcpBearerTokens: [String: String]? = nil,
        s3SyncConfig: S3SyncConfig? = nil,
        s3SyncSecrets: [String: String]? = nil,
        drafts: [UUID: ChatDraft]? = nil
    ) {
        self.archive = archive
        self.providerSecrets = providerSecrets
        self.tavilyAPIKey = tavilyAPIKey
        self.extraSearchSecrets = extraSearchSecrets
        self.searxngBaseURL = searxngBaseURL
        self.mcpBearerTokens = mcpBearerTokens
        self.s3SyncConfig = s3SyncConfig
        self.s3SyncSecrets = s3SyncSecrets
        self.drafts = drafts
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let key: CodingKeys = values.contains(.versionedArchive) ? .versionedArchive : .archive
        let header = try values.nestedContainer(keyedBy: ArchiveHeader.self, forKey: key)
        let version = try header.decode(Int.self, forKey: .formatVersion)
        guard version <= BackupArchive.currentFormatVersion else { throw BackupError.newerFormat(version) }
        archive = try values.decode(BackupArchive.self, forKey: key)
        providerSecrets = try values.decode([BackupProviderSecretBundle].self, forKey: .providerSecrets)
        tavilyAPIKey = try values.decode(String.self, forKey: .tavilyAPIKey)
        extraSearchSecrets = try values.decodeIfPresent([String: String].self, forKey: .extraSearchSecrets)
        searxngBaseURL = try values.decodeIfPresent(String.self, forKey: .searxngBaseURL)
        mcpBearerTokens = try values.decodeIfPresent([String: String].self, forKey: .mcpBearerTokens)
        s3SyncConfig = try values.decodeIfPresent(S3SyncConfig.self, forKey: .s3SyncConfig)
        s3SyncSecrets = try values.decodeIfPresent([String: String].self, forKey: .s3SyncSecrets)
        drafts = try values.decodeIfPresent([UUID: ChatDraft].self, forKey: .drafts)
    }

    private enum ArchiveHeader: String, CodingKey { case formatVersion }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        // The v7 encrypted reader ignored archive.formatVersion. Omitting its required
        // archive key makes older clients stop before merging or updating the remote file.
        try values.encode(archive, forKey: archive.formatVersion >= 8 ? .versionedArchive : .archive)
        try values.encode(providerSecrets, forKey: .providerSecrets)
        try values.encode(tavilyAPIKey, forKey: .tavilyAPIKey)
        try values.encodeIfPresent(extraSearchSecrets, forKey: .extraSearchSecrets)
        try values.encodeIfPresent(searxngBaseURL, forKey: .searxngBaseURL)
        try values.encodeIfPresent(mcpBearerTokens, forKey: .mcpBearerTokens)
        try values.encodeIfPresent(s3SyncConfig, forKey: .s3SyncConfig)
        try values.encodeIfPresent(s3SyncSecrets, forKey: .s3SyncSecrets)
        try values.encodeIfPresent(drafts, forKey: .drafts)
    }
}
