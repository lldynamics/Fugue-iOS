import CommonCrypto
import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import Security

/// Cryptographic envelope engine for password-protected JSON backups (PBKDF2-HMAC-SHA256 + AES-256-GCM)
/// and format inspection for `.fuguebackup` V2 streaming ZIP archives.
enum EncryptedBackupEnvelopeCrypto {
    static let envelopeMagic = "IOSBOX_ENCRYPTED_BACKUP_V1"
    static let minimumPasswordCharacters = 8
    private static let pbkdf2Iterations: UInt32 = 600_000

    private struct MagicProbe: Decodable {
        var magic: String
    }

    static func isValidExportPassword(_ password: String) -> Bool {
        password.count >= minimumPasswordCharacters
            && !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func isEncryptedBackup(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= BackupArchiveValidator.maximumFileBytes else { return false }
        let magicBytes = Data(envelopeMagic.utf8)
        let head = data.prefix(4096)
        let tail = data.suffix(4096)
        let hasMagicInHead = head.range(of: magicBytes) != nil
        let hasMagicInTail = data.count > 4096 && tail.range(of: magicBytes) != nil
        guard hasMagicInHead || hasMagicInTail else { return false }
        if data.count <= 65_536 {
            guard let probe = try? JSONDecoder().decode(MagicProbe.self, from: data) else {
                return false
            }
            return probe.magic == envelopeMagic
        }
        // Avoid allocating and parsing up to 256 MiB of Base64 ciphertext just to verify the envelope header.
        let headText = String(decoding: head, as: UTF8.self)
        let tailText = String(decoding: tail, as: UTF8.self)
        guard headText.trimmingCharacters(in: .whitespacesAndNewlines).first == "{",
              tailText.trimmingCharacters(in: .whitespacesAndNewlines).last == "}" else {
            return false
        }
        let pattern = #/"magic"\s*:\s*"IOSBOX_ENCRYPTED_BACKUP_V1"/#
        return headText.contains(pattern) || tailText.contains(pattern)
    }

    nonisolated static func isEncryptedBackupFile(at url: URL) -> Bool {
        if ZIPFoundationContainerReader.isZipFile(at: url) {
            return (try? FugueV2Packager.inspectArchiveFile(at: url)) ?? false
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4096) else { return false }
        if String(decoding: head, as: UTF8.self).contains(envelopeMagic) {
            return true
        }
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize), size > 4096 else {
            return false
        }
        let tailOffset = UInt64(max(0, size - 4096))
        do {
            try handle.seek(toOffset: tailOffset)
            guard let tail = try handle.read(upToCount: 4096) else { return false }
            return String(decoding: tail, as: UTF8.self).contains(envelopeMagic)
        } catch {
            return false
        }
    }

    nonisolated static func encryptPayload(
        _ payload: EncryptedBackupFullPayload,
        password: String,
        casStore: CASBlobStore = .shared
    ) throws -> Data {
        guard isValidExportPassword(password) else { throw EncryptedBackupError.emptyPassword }
        // Base64 needs at least four bytes per three bytes of ciphertext.
        let maximumPlaintext = BackupArchiveValidator.maximumFileBytes / 4 * 3
        var payload = payload
        var content = BackupInlineContentResolver(exportStore: casStore, remaining: maximumPlaintext)
        try content.prepare(&payload)
        try BackupArchiveValidator.checkContentSize(payload.archive, limit: maximumPlaintext)

        var salt = Data(count: 16)
        let saltStatus = salt.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, 16, buf.baseAddress!)
        }
        guard saltStatus == errSecSuccess else { throw EncryptedBackupError.keyDerivationFailed }

        let key = try deriveKey(password: password, salt: salt, iterations: pbkdf2Iterations)
        let aad = Data(envelopeMagic.utf8)

        let combined: Data = try autoreleasepool {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var plaintext = try encoder.encode(payload)
            defer { plaintext.removeAll(keepingCapacity: false) }
            guard plaintext.count <= maximumPlaintext else { throw BackupError.fileTooLarge }
            let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
            guard let combinedBytes = sealed.combined else { throw EncryptedBackupError.keyDerivationFailed }
            return combinedBytes
        }

        let data: Data = try autoreleasepool {
            let encodedSize = ((combined.count + 2) / 3) * 4
            let saltBase64 = salt.base64EncodedString()
            let prefix = Data(#"{"combinedCiphertextBase64":""#.utf8)
            let suffix = Data(#"","iterations":\#(pbkdf2Iterations),"magic":"\#(envelopeMagic)","saltBase64":"\#(saltBase64)"}"#.utf8)
            let count = prefix.count + encodedSize + suffix.count
            try BackupArchiveValidator.validateFileSize(count)
            return try BackupByteBuffer.collect(count: count) { append in
                try append(prefix)
                // A multiple of three keeps padding confined to the last chunk.
                let chunk = 3 * 64 * 1024
                for start in stride(from: combined.startIndex, to: combined.endIndex, by: chunk) {
                    try autoreleasepool {
                        try append(combined[start..<min(start + chunk, combined.endIndex)].base64EncodedData())
                    }
                }
                try append(suffix)
            }
        }
        try BackupArchiveValidator.validateFileSize(data.count)
        return data
    }

    nonisolated static func decryptFile(
        at url: URL,
        password: String,
        staging: BackupBlobStaging? = nil
    ) throws -> EncryptedBackupFullPayload {
        if ZIPFoundationContainerReader.isZipFile(at: url) {
            return try FugueV2Packager.readStreamingArchiveFile(
                at: url,
                password: password,
                casStore: staging?.store ?? .shared,
                retainChapters: staging == nil
            )
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let fileSize = values.fileSize else {
            throw EncryptedBackupError.invalidEnvelope
        }
        try BackupArchiveValidator.validateFileSize(fileSize)
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        return try decryptPayload(data: data, password: password)
    }

    nonisolated static func decryptPayload(data: Data, password: String) throws -> EncryptedBackupFullPayload {
        try BackupArchiveValidator.validateFileSize(data.count)
        guard !password.isEmpty else { throw EncryptedBackupError.wrongPasswordOrCorrupted }

        let (iterations, salt, box): (UInt32, Data, AES.GCM.SealedBox) = try autoreleasepool {
            let (envelope, combined) = try decodeEnvelope(data)
            guard envelope.magic == envelopeMagic,
                  envelope.iterations >= 10_000,
                  envelope.iterations <= 2_000_000,
                  let decodedSalt = Data(base64Encoded: envelope.saltBase64),
                  decodedSalt.count >= 16 else {
                throw EncryptedBackupError.invalidEnvelope
            }
            do {
                let sealedBox = try AES.GCM.SealedBox(combined: combined)
                return (envelope.iterations, decodedSalt, sealedBox)
            } catch {
                throw EncryptedBackupError.invalidEnvelope
            }
        }

        let aad = Data(envelopeMagic.utf8)
        let plaintext: Data = try autoreleasepool {
            let primaryKey = try deriveKey(password: password, salt: salt, iterations: iterations)
            if let opened = try? AES.GCM.open(box, using: primaryKey, authenticating: aad) {
                return opened
            }
            // Backward compatibility for earlier backups that trimmed leading/trailing whitespace on export.
            let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != password, !trimmed.isEmpty,
                  let fallbackKey = try? deriveKey(password: trimmed, salt: salt, iterations: iterations),
                  let opened = try? AES.GCM.open(box, using: fallbackKey, authenticating: aad) else {
                throw EncryptedBackupError.wrongPasswordOrCorrupted
            }
            return opened
        }

        var payload: EncryptedBackupFullPayload = try autoreleasepool {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            decoder.userInfo[BackupJSONImportShape.shapeKey] = BackupJSONImportShape.Shape.encrypted
            _ = try decoder.decode(BackupJSONImportShape.self, from: plaintext)
            return try decoder.decode(EncryptedBackupFullPayload.self, from: plaintext)
        }
        var content = BackupInlineContentResolver(exportStore: nil, remaining: BackupArchiveValidator.maximumFileBytes)
        try content.prepare(&payload)
        for index in payload.archive.conversations.indices {
            payload.archive.conversations[index].assistanceSettings = payload.archive.conversations[index].assistanceSettings?.forPersonaBackup
        }
        return payload
    }

    static func writeEncryptedTemporaryFile(_ data: Data) throws -> URL {
        try BackupArchiveValidator.validateFileSize(data.count)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "Fugue-EncryptedBackup-\(formatter.string(from: Date())).json"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
    }

    static func deriveKey(password: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        do {
            return try FugueV2Crypto.deriveKey(password: password, salt: salt, iterations: iterations)
        } catch FugueV2CryptoError.invalidKDF {
            throw EncryptedBackupError.invalidEnvelope
        } catch {
            throw EncryptedBackupError.keyDerivationFailed
        }
    }
}
