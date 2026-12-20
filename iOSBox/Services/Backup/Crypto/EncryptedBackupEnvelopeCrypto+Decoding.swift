import Foundation
import FuguePersistence

extension EncryptedBackupEnvelopeCrypto {
    /// Locally exported V1 files put unescaped ciphertext first. Decode that field in
    /// bounded groups and leave JSON escaping and other field orders to JSONDecoder.
    static func decodeEnvelope(_ data: Data) throws -> (EncryptedBackupEnvelope, Data) {
        let prefix = Data(#"{"combinedCiphertextBase64":""#.utf8)
        let delimiter = Data(#"","iterations":"#.utf8)
        if data.count > BackupByteBuffer.memoryLimit, data.starts(with: prefix),
           let end = data.suffix(4096).range(of: delimiter, options: .backwards)?.lowerBound {
            let start = data.startIndex + prefix.count
            let body = data[start..<end]
            if !body.contains(0x5c) {
                let metadata = prefix + data[end...]
                guard let envelope = try? JSONDecoder().decode(EncryptedBackupEnvelope.self, from: metadata),
                      !body.isEmpty, body.count.isMultiple(of: 4) else {
                    throw EncryptedBackupError.invalidEnvelope
                }
                let padding = body.suffix(2).filter { $0 == 0x3d }.count
                let size = body.count / 4 * 3 - padding
                let combined = try BackupByteBuffer.collect(count: size) { append in
                    let chunk = 256 * 1024
                    for offset in stride(from: start, to: end, by: chunk) {
                        let upper = min(offset + chunk, end)
                        try autoreleasepool {
                            let part = data[offset..<upper]
                            guard upper == end || !part.contains(0x3d),
                                  let bytes = Data(base64Encoded: part),
                                  bytes.count == part.count / 4 * 3 - (upper == end ? padding : 0)
                            else { throw EncryptedBackupError.invalidEnvelope }
                            try append(bytes)
                        }
                    }
                }
                return (envelope, combined)
            }
        }
        guard let envelope = try? JSONDecoder().decode(EncryptedBackupEnvelope.self, from: data),
              let combined = Data(base64Encoded: envelope.combinedCiphertextBase64) else {
            throw EncryptedBackupError.invalidEnvelope
        }
        return (envelope, combined)
    }
}
