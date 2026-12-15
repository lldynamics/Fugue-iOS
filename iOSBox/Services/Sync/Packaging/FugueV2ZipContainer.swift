import Foundation
import FugueCore
import FuguePersistence
import ZIPFoundation
import FugueLLM

private let maximumBackupZipEntries = 50_000
private let maximumBackupZipPathBytes = 4 * 1024 * 1024

final class ZIPFoundationContainerWriter: FugueV2ArchiveContainerWriter {
    private let archive: Archive

    private var remainingBytes = FugueV2Constants.maximumArchiveBytes
    private var remainingEntries = maximumBackupZipEntries
    private var remainingPathBytes = maximumBackupZipPathBytes

    init(creatingAt url: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        self.archive = try Archive(url: url, accessMode: .create)
    }

    func writeEntry(path: String, data: Data, compressed: Bool) throws {
        guard data.count <= remainingBytes, remainingEntries > 0,
              path.utf8.count <= remainingPathBytes else { throw BackupError.fileTooLarge }
        remainingBytes -= data.count
        remainingEntries -= 1
        remainingPathBytes -= path.utf8.count
        try autoreleasepool {
            let method: CompressionMethod = compressed ? .deflate : .none
            let byteCount = Int64(data.count)
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: byteCount,
                compressionMethod: method
            ) { position, size in
                try Task.checkCancellation()
                let start = Int(position)
                let end = min(start + size, data.count)
                return data.subdata(in: start..<end)
            }
        }
    }
}

final class ZIPFoundationContainerReader: FugueV2ArchiveContainerReader {
    private let archive: Archive
    private let stagedURL: URL
    private let entries: [String: Entry]
    private let paths: [String]

    private var remainingBytes = FugueV2Constants.maximumArchiveBytes

    init(openingAt url: URL) throws {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size <= FugueV2Constants.maximumArchiveBytes else { throw BackupError.fileTooLarge }
        // Keep the validated bytes stable while ZIPFoundation uses the file.
        let stagedURL = try BackupFileDecoder.stageImportFile(from: url, maximumBytes: FugueV2Constants.maximumArchiveBytes)
        do {
        let expectedEntries = try ZIPArchivePreflight.validate(fileURL: stagedURL)
        let archive = try Archive(url: stagedURL, accessMode: .read)
        var entries: [String: Entry] = [:]
        var paths: [String] = []
        var remainingPathBytes = maximumBackupZipPathBytes
        for entry in archive {
            try Task.checkCancellation()
            guard paths.count < maximumBackupZipEntries else { throw BackupError.fileTooLarge }
            let path = entry.path
            guard path.utf8.count <= remainingPathBytes else { throw BackupError.fileTooLarge }
            guard entries.updateValue(entry, forKey: path) == nil else { throw BackupError.unrecognizedFormat }
            remainingPathBytes -= path.utf8.count
            paths.append(path)
        }
        guard paths.count == expectedEntries else { throw BackupError.unrecognizedFormat }
        self.archive = archive
        self.stagedURL = stagedURL
        self.entries = entries
        self.paths = paths
        } catch {
            try? FileManager.default.removeItem(at: stagedURL)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: stagedURL) }

    static func isZipFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4), magic.count == 4 else { return false }
        return magic == Data([0x50, 0x4B, 0x03, 0x04]) || magic == Data([0x50, 0x4B, 0x05, 0x06])
    }

    func entryPaths() -> [String] {
        paths
    }

    func entry(at path: String) throws -> Entry? {
        guard let entry = entries[path] else { return nil }
        let limit = min(remainingBytes, path == FugueV2Constants.kdfFileName ? 4096 : remainingBytes)
        guard entry.type == .file, entry.uncompressedSize <= UInt64(limit) else { throw BackupError.fileTooLarge }
        return entry
    }

    func extract(_ entry: Entry, consume: (Data) throws -> Void) throws {
        guard entry.uncompressedSize <= UInt64(remainingBytes) else { throw BackupError.fileTooLarge }
        let byteCount = Int(entry.uncompressedSize)
        var extracted = 0
        let checksum = try archive.extract(entry) { chunk in
            try Task.checkCancellation()
            guard chunk.count <= byteCount - extracted else { throw BackupError.fileTooLarge }
            try consume(chunk)
            extracted += chunk.count
        }
        guard checksum == entry.checksum, extracted == byteCount else { throw BackupError.unrecognizedFormat }
        remainingBytes -= extracted
    }

    func readEntry(path: String) throws -> Data? {
        guard let entry = try entry(at: path) else { return nil }
        var collected = Data()
        collected.reserveCapacity(Int(min(entry.uncompressedSize, 4 * 1024 * 1024)))
        try extract(entry) { collected.append($0) }
        return collected
    }
}
