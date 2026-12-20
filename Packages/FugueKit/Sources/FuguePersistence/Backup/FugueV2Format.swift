import CommonCrypto
import Compression
import CryptoKit
import Foundation
import FugueCore
import Security

public enum FugueV2Constants {
    public static let formatVersion = 2
    public static let revisionedFormatVersion = 3
    public static let kdfAlgorithm = "PBKDF2-HMAC-SHA256"
    public static let pbkdf2Iterations: UInt32 = 600_000
    public static let minimumIterations: UInt32 = 10_000
    public static let maximumIterations: UInt32 = 2_000_000
    public static let minimumPasswordCharacters = 8
    public static let maximumArchiveBytes = 256 * 1024 * 1024
    public static let hotWindowDays = 30
    public static let hotCutoffSeconds: TimeInterval = TimeInterval(hotWindowDays) * 86_400

    public static let kdfFileName = "kdf.json"
    public static let manifestEncryptedFileName = "manifest.enc"
    public static let manifestPlainFileName = "manifest.json"
    public static let hotStateEncryptedFileName = "hot-state.enc"
    public static let hotStatePlainFileName = "hot-state.json"
    public static let coldArchiveEncryptedFileName = "cold-archive.enc"
    public static let coldArchivePlainFileName = "cold-archive.json"
    public static let blobsDirectoryName = "blobs"
    public static let backupFileExtension = "fuguebackup"
}

public enum FugueV2CryptoError: LocalizedError, Sendable {
    case emptyPassword
    case invalidKDF
    case keyDerivationFailed
    case wrongPasswordOrCorrupted
    case compressionFailed
    case decompressionFailed
    case invalidManifest
    case unsupportedVersion(Int)

    public var errorDescription: String? {
        switch self {
        case .emptyPassword:
            return String(localized: "请设置至少 8 位字符的备份密码。")
        case .invalidKDF:
            return String(localized: "无法识别备份密钥派生参数。")
        case .keyDerivationFailed:
            return String(localized: "密钥派生失败，请重试。")
        case .wrongPasswordOrCorrupted:
            return String(localized: "备份密码不正确，或加密备份文件已损坏。")
        case .compressionFailed, .decompressionFailed:
            return String(localized: "备份状态数据压缩或解压失败。")
        case .invalidManifest:
            return String(localized: "无法识别该夜奔 v2 备份清单。")
        case .unsupportedVersion(let version):
            return String(localized: "当前备份格式版本过新（v\(version)），请更新应用后恢复。")
        }
    }
}

public struct FugueV2KDFDocument: Codable, Equatable, Sendable {
    public var formatVersion: Int
    public var algorithm: String
    public var iterations: UInt32
    public var saltBase64: String
    public var isEncrypted: Bool

    public init(
        formatVersion: Int = FugueV2Constants.formatVersion,
        algorithm: String = FugueV2Constants.kdfAlgorithm,
        iterations: UInt32 = FugueV2Constants.pbkdf2Iterations,
        saltBase64: String,
        isEncrypted: Bool
    ) {
        self.formatVersion = formatVersion
        self.algorithm = algorithm
        self.iterations = iterations
        self.saltBase64 = saltBase64
        self.isEncrypted = isEncrypted
    }
}

public struct FugueV2Manifest: Codable, Equatable, Sendable {
    public var formatVersion: Int
    public var exportedAt: Date
    public var appVersion: String
    public var deviceID: String
    public var hotRevisionDigest: String
    public var coldRevisionDigest: String?
    /// Absent in the original fixed-path format.
    public var usesRevisionPaths: Bool? = nil
    public var usesKeyedBlobNames: Bool? = nil
    public var knownBlobDigests: [String]
    /// Optional authenticated sizes aligned with knownBlobDigests (older snapshots omit it).
    public var blobPlainSizes: [Int]? = nil
    public var hotConversationIDs: [UUID]
    public var coldConversationIDs: [UUID]
    public var isEncrypted: Bool

    public init(
        formatVersion: Int = FugueV2Constants.formatVersion,
        exportedAt: Date = Date(),
        appVersion: String,
        deviceID: String,
        hotRevisionDigest: String,
        coldRevisionDigest: String?,
        knownBlobDigests: [String],
        hotConversationIDs: [UUID],
        coldConversationIDs: [UUID],
        isEncrypted: Bool
    ) {
        self.formatVersion = formatVersion
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.deviceID = deviceID
        self.hotRevisionDigest = hotRevisionDigest
        self.coldRevisionDigest = coldRevisionDigest
        self.knownBlobDigests = knownBlobDigests
        self.hotConversationIDs = hotConversationIDs
        self.coldConversationIDs = coldConversationIDs
        self.isEncrypted = isEncrypted
    }
}

public enum FugueV2Crypto {
    public static func isValidExportPassword(_ password: String) -> Bool {
        password.count >= FugueV2Constants.minimumPasswordCharacters
            && !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func randomSalt(byteCount: Int = 16) throws -> Data {
        guard byteCount > 0 else { throw FugueV2CryptoError.keyDerivationFailed }
        var salt = Data(count: byteCount)
        let status = salt.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, byteCount, buf.baseAddress!)
        }
        guard status == errSecSuccess else { throw FugueV2CryptoError.keyDerivationFailed }
        return salt
    }

    public static func deriveKey(password: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        guard iterations >= FugueV2Constants.minimumIterations,
              iterations <= FugueV2Constants.maximumIterations,
              salt.count >= 16 else {
            throw FugueV2CryptoError.invalidKDF
        }
        var passwordData = Data(password.utf8)
        var derived = Data(count: 32)
        defer {
            let passwordCount = passwordData.count
            passwordData.withUnsafeMutableBytes { buf in
                if let base = buf.baseAddress, passwordCount > 0 {
                    _ = memset_s(base, passwordCount, 0, passwordCount)
                }
            }
            let derivedCount = derived.count
            derived.withUnsafeMutableBytes { buf in
                if let base = buf.baseAddress, derivedCount > 0 {
                    _ = memset_s(base, derivedCount, 0, derivedCount)
                }
            }
        }
        let status = derived.withUnsafeMutableBytes { derivedBytes in
            salt.withUnsafeBytes { saltBytes in
                passwordData.withUnsafeBytes { passBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBytes.baseAddress?.assumingMemoryBound(to: Int8.self),
                        passwordData.count,
                        saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else { throw FugueV2CryptoError.keyDerivationFailed }
        return SymmetricKey(data: derived)
    }

    public static func compressLZFSE(_ data: Data) throws -> Data {
        do {
            return try (data as NSData).compressed(using: .lzfse) as Data
        } catch {
            throw FugueV2CryptoError.compressionFailed
        }
    }

    public static func decompressLZFSE(_ data: Data, maxBytes: Int = FugueV2Constants.maximumArchiveBytes) throws -> Data {
        do {
            guard maxBytes >= 0 else { throw FugueV2CryptoError.decompressionFailed }
            let buffer = BackupByteBuffer(limit: maxBytes)
            let filter = try OutputFilter(.decompress, using: .lzfse) { chunk in
                if let chunk { try buffer.append(chunk) }
            }
            try filter.write(data)
            try filter.finalize()
            return try buffer.finish()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FugueV2CryptoError.decompressionFailed
        }
    }

    public static func compressAndSeal(_ plaintext: Data, using key: SymmetricKey, aadContext: String) throws -> Data {
        guard plaintext.count <= FugueV2Constants.maximumArchiveBytes else { throw FugueV2CryptoError.compressionFailed }
        let compressed = try compressLZFSE(plaintext)
        let aad = Data("fugue.v2.\(aadContext)".utf8)
        let sealed = try AES.GCM.seal(compressed, using: key, authenticating: aad)
        guard let combined = sealed.combined else { throw FugueV2CryptoError.keyDerivationFailed }
        return combined
    }

    public static func openAndDecompress(_ combinedCiphertext: Data, using key: SymmetricKey, aadContext: String, maxBytes: Int = FugueV2Constants.maximumArchiveBytes) throws -> Data {
        let aad = Data("fugue.v2.\(aadContext)".utf8)
        do {
            let box = try AES.GCM.SealedBox(combined: combinedCiphertext)
            let compressed = try AES.GCM.open(box, using: key, authenticating: aad)
            return try decompressLZFSE(compressed, maxBytes: maxBytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as FugueV2CryptoError {
            throw err
        } catch {
            throw FugueV2CryptoError.wrongPasswordOrCorrupted
        }
    }

    public static func openRemoteManifest(_ ciphertext: Data, using key: SymmetricKey) throws -> Data {
        do {
            return try openAndDecompress(ciphertext, using: key, aadContext: "revisioned-manifest")
        } catch FugueV2CryptoError.wrongPasswordOrCorrupted {
            return try openAndDecompress(ciphertext, using: key, aadContext: "manifest")
        }
    }

    public static func blobFileName(_ digest: String, key: SymmetricKey, keyed: Bool) -> String {
        let normalized = digest.lowercased()
        guard keyed else { return normalized + ".enc" }
        let tag = HMAC<SHA256>.authenticationCode(for: Data(("fugue.blob.name." + normalized).utf8), using: key)
        return tag.lowercaseHexString() + ".enc"
    }

    public static func blobAuthenticationData(for digest: String) -> Data {
        Data("fugue.v2.blob:\(digest.lowercased())".utf8)
    }

    public static func sealBlob(_ rawData: Data, digest: String, using key: SymmetricKey) throws -> Data {
        let sealed = try AES.GCM.seal(rawData, using: key, authenticating: blobAuthenticationData(for: digest))
        guard let combined = sealed.combined else { throw FugueV2CryptoError.keyDerivationFailed }
        return combined
    }

    public static func openBlob(_ combinedCiphertext: Data, digest: String, using key: SymmetricKey) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(combined: combinedCiphertext)
            return try AES.GCM.open(box, using: key, authenticating: blobAuthenticationData(for: digest))
        } catch {
            throw FugueV2CryptoError.wrongPasswordOrCorrupted
        }
    }

    public static func sha256Hex(of data: Data) -> String {
        CASBlobStore.sha256Hex(of: data)
    }

    public static func isConversationHot(_ updatedAt: Date, relativeTo now: Date = Date()) -> Bool {
        now.timeIntervalSince(updatedAt) <= FugueV2Constants.hotCutoffSeconds
    }
}

/// Streaming container abstraction implemented in the app shell by `ZIPFoundation.Archive`,
/// keeping `FuguePersistence` free of third-party package dependencies.
public protocol FugueV2ArchiveContainerWriter {
    func writeEntry(path: String, data: Data, compressed: Bool) throws
}

public protocol FugueV2ArchiveContainerReader {
    func entryPaths() -> [String]
    func readEntry(path: String) throws -> Data?
}
