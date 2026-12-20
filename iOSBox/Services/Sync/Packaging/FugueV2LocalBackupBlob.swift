import CryptoKit
import Darwin
import Foundation
import FugueCore
import FuguePersistence

/// Local ZIP attachments use CryptoKit's combined nonce, ciphertext and tag on every supported OS.
enum FugueV2LocalBackupBlob {
    private static let inMemoryLimit = 4 * 1024 * 1024
    private static let nonceBytes = 12
    private static let tagBytes = 16
    private static var overhead: Int { nonceBytes + tagBytes }

    static func write(_ digest: String, from store: CASBlobStore, to writer: ZIPFoundationContainerWriter,
                      using key: SymmetricKey) throws {
        let url = try store.fileURL(forDigest: digest)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw BackupError.unrecognizedFormat
        }
        guard size <= FugueV2Constants.maximumArchiveBytes - overhead else { throw BackupError.fileTooLarge }
        let name = FugueV2Crypto.blobFileName(digest, key: key, keyed: true)
        let path = "\(FugueV2Constants.blobsDirectoryName)/\(name)"
        #if compiler(>=6.4)
        if #available(iOS 27, macOS 27, *),
           usesScratchFile(byteCount: size + overhead, availableBytes: availableScratchBytes) {
            try withScratchBytes(count: size + overhead) { file in
                try file.write(contentsOf: Data(count: nonceBytes))
                let input = try FileHandle(forReadingFrom: url)
                defer { try? input.close() }
                var remaining = size
                var hash = SHA256()
                while remaining > 0 {
                    try Task.checkCancellation()
                    let requested = min(remaining, 256 * 1024)
                    remaining -= try autoreleasepool {
                        guard let chunk = try input.read(upToCount: requested), !chunk.isEmpty else {
                            throw BackupError.unrecognizedFormat
                        }
                        hash.update(data: chunk)
                        try file.write(contentsOf: chunk)
                        return chunk.count
                    }
                }
                guard (try input.read(upToCount: 1))?.isEmpty != false,
                      hash.finalize().lowercaseHexString() == digest else { throw BackupError.unrecognizedFormat }
                try file.write(contentsOf: Data(count: tagBytes))
            } use: { bytes in
                let nonce = AES.GCM.Nonce()
                nonce.withUnsafeBytes { UnsafeMutableRawBufferPointer(rebasing: bytes.prefix(nonceBytes)).copyMemory(from: $0) }
                var message = MutableRawSpan(_unsafeBytes: bytes[nonceBytes..<(bytes.count - tagBytes)])
                var tag = OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(rebasing: bytes.suffix(tagBytes)), initializedCount: 0)
                try FugueV2Crypto.blobAuthenticationData(for: digest).withUnsafeBytes { aad in
                    try AES.GCM.seal(inPlace: &message, using: key, nonce: nonce,
                                     authenticating: RawSpan(_unsafeBytes: aad), tag: &tag)
                }
                try writer.writeEntry(path: path, data: Data(bytesNoCopy: bytes.baseAddress!, count: bytes.count, deallocator: .none),
                                      compressed: false)
            }
            return
        }
        #endif
        guard let raw = store.loadData(forDigest: digest), raw.count == size, FugueV2Crypto.sha256Hex(of: raw) == digest else {
            throw BackupError.unrecognizedFormat
        }
        try writer.writeEntry(path: path, data: FugueV2Crypto.sealBlob(raw, digest: digest, using: key), compressed: false)
    }

    static func restore(_ digest: String, keyedName: Bool, from reader: ZIPFoundationContainerReader,
                        to store: CASBlobStore, using key: SymmetricKey) throws {
        let name = FugueV2Crypto.blobFileName(digest, key: key, keyed: keyedName)
        let path = "\(FugueV2Constants.blobsDirectoryName)/\(name)"
        guard let entry = try reader.entry(at: path) else { throw BackupError.unrecognizedFormat }
        do {
            #if compiler(>=6.4)
            if #available(iOS 27, macOS 27, *),
               usesScratchFile(byteCount: Int(entry.uncompressedSize), availableBytes: availableScratchBytes) {
                try withScratchBytes(count: Int(entry.uncompressedSize)) { file in
                    try reader.extract(entry) { try file.write(contentsOf: $0) }
                } use: { bytes in
                    let payload = UnsafeMutableRawBufferPointer(rebasing: bytes[nonceBytes..<(bytes.count - tagBytes)])
                    do {
                        let nonce = try AES.GCM.Nonce(data: Data(bytes.prefix(nonceBytes)))
                        let tag = RawSpan(_unsafeBytes: bytes.suffix(tagBytes))
                        var message = MutableRawSpan(_unsafeBytes: payload)
                        try FugueV2Crypto.blobAuthenticationData(for: digest).withUnsafeBytes { aad in
                            try AES.GCM.open(inPlace: &message, using: key, nonce: nonce,
                                             authenticating: RawSpan(_unsafeBytes: aad), tag: tag)
                        }
                    } catch { throw FugueV2CryptoError.wrongPasswordOrCorrupted }
                    try Task.checkCancellation()
                    let raw = Data(bytesNoCopy: payload.baseAddress!, count: payload.count, deallocator: .none)
                    try store.restoreData(raw, digest: digest)
                }
                return
            }
            #endif
            // Older systems still require one-shot CryptoKit. Keep large input bytes
            // file-backed so the plaintext is the only full-sized heap buffer we own.
            if usesScratchFile(byteCount: Int(entry.uncompressedSize), availableBytes: availableScratchBytes) {
                try withScratchBytes(count: Int(entry.uncompressedSize)) { file in
                    try reader.extract(entry) { try file.write(contentsOf: $0) }
                } use: { bytes in
                    let enc = Data(bytesNoCopy: bytes.baseAddress!, count: bytes.count, deallocator: .none)
                    let raw = try FugueV2Crypto.openBlob(enc, digest: digest, using: key)
                    try Task.checkCancellation()
                    try store.restoreData(raw, digest: digest)
                }
                return
            }
            guard let enc = try reader.readEntry(path: path) else { throw BackupError.unrecognizedFormat }
            let raw = try FugueV2Crypto.openBlob(enc, digest: digest, using: key)
            try Task.checkCancellation()
            try store.restoreData(raw, digest: digest)
        } catch CASBlobStoreError.invalidDigest {
            throw EncryptedBackupError.wrongPasswordOrCorrupted
        }
    }

    private static var availableScratchBytes: Int? {
        try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
    }

    static func usesScratchFile(byteCount: Int, availableBytes: @autoclosure () -> Int?) -> Bool {
        guard byteCount > inMemoryLimit + overhead, let free = availableBytes() else { return false }
        // The growing ZIP or atomic CAS write and the scratch file can coexist on this volume.
        return byteCount <= free / 2
    }

    /// Unlink the protected file before writing any contents. The descriptor owns it even on cancellation or process death.
    private static func withScratchBytes(count: Int, populate: (FileHandle) throws -> Void,
                                         use: (UnsafeMutableRawBufferPointer) throws -> Void) throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        let file: FileHandle
        do {
            file = try FileHandle(forUpdating: url)
            try fm.removeItem(at: url)
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
        defer { try? file.close() }
        try populate(file)
        guard try file.offset() == UInt64(count) else { throw BackupError.unrecognizedFormat }
        guard let address = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_SHARED, file.fileDescriptor, 0),
              address != MAP_FAILED else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { munmap(address, count) }
        try use(UnsafeMutableRawBufferPointer(start: address, count: count))
    }
}
