import Foundation
import FuguePersistence
import ZIPFoundation

final class ZIPFoundationContainerWriter: FugueV2ArchiveContainerWriter {
    private let archive: Archive

    private var remainingBytes = FugueV2Constants.maximumArchiveBytes

    init(creatingAt url: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        self.archive = try Archive(url: url, accessMode: .create)
    }

    func writeEntry(path: String, data: Data, compressed: Bool) throws {
        guard data.count <= remainingBytes else { throw BackupError.fileTooLarge }
        remainingBytes -= data.count
        try autoreleasepool {
            let method: CompressionMethod = compressed ? .deflate : .none
            let byteCount = Int64(data.count)
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: byteCount,
                compressionMethod: method
            ) { position, size in
                let start = Int(position)
                let end = min(start + size, data.count)
                return data.subdata(in: start..<end)
            }
        }
    }
}

final class ZIPFoundationContainerReader: FugueV2ArchiveContainerReader {
    private let archive: Archive

    private var remainingBytes = FugueV2Constants.maximumArchiveBytes

    init(openingAt url: URL) throws {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size <= FugueV2Constants.maximumArchiveBytes else { throw BackupError.fileTooLarge }
        self.archive = try Archive(url: url, accessMode: .read)
    }

    static func isZipFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4), magic.count == 4 else { return false }
        return magic == Data([0x50, 0x4B, 0x03, 0x04]) || magic == Data([0x50, 0x4B, 0x05, 0x06])
    }

    func entryPaths() -> [String] {
        archive.map(\.path)
    }

    func readEntry(path: String) throws -> Data? {
        guard let entry = archive[path] else { return nil }
        let limit = min(remainingBytes, path == FugueV2Constants.kdfFileName ? 4096 : remainingBytes)
        guard entry.type == .file, entry.uncompressedSize <= UInt64(limit) else { throw BackupError.fileTooLarge }
        var collected = Data()
        collected.reserveCapacity(Int(min(entry.uncompressedSize, 4 * 1024 * 1024)))
        let checksum = try archive.extract(entry) { chunk in
            guard chunk.count <= limit - collected.count else { throw BackupError.fileTooLarge }
            collected.append(chunk)
        }
        guard checksum == entry.checksum, collected.count == entry.uncompressedSize else {
            throw BackupError.unrecognizedFormat
        }
        remainingBytes -= collected.count
        return collected
    }
}
